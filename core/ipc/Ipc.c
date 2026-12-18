#include "ipc/Ipc.h"

#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/uio.h>
#include <sys/un.h>
#include <unistd.h>

#define RCTL_IPC_MAX_FRAME (64u << 20)
#define RCTL_IPC_RBUF_CAP  (64u * 1024u)
// Bound kernel IPC buffering to a single 64 KiB frame so realtime video/input
// never accumulates deep stale queues when a peer stalls.
#define RCTL_IPC_SOCK_BUF  (64 * 1024)

struct rctl_ipc {
    int fd;
    uint8_t *rbuf;
    size_t rcap;
    size_t rpos;
    size_t rlen;
};

struct rctl_ipc_server {
    int fd;
    char path[sizeof(((struct sockaddr_un *)0)->sun_path)];
};

static void configure_fd(int fd, bool is_stream) {
    int flags = fcntl(fd, F_GETFD, 0);
    if (flags >= 0) (void)fcntl(fd, F_SETFD, flags | FD_CLOEXEC);
    if (!is_stream) return;
#ifdef SO_NOSIGPIPE
    int one = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
    int buf_sz = RCTL_IPC_SOCK_BUF;
    (void)setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &buf_sz, sizeof(buf_sz));
    (void)setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &buf_sz, sizeof(buf_sz));
}

static bool write_all(int fd, const void *buf, size_t n) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t off = 0;
    while (off < n) {
        ssize_t k = write(fd, p + off, n - off);
        if (k <= 0) {
            if (k < 0 && errno == EINTR) continue;
            return false;
        }
        off += (size_t)k;
    }
    return true;
}

static bool writev_all(int fd, struct iovec *iov, int iovcnt) {
    int idx = 0;
    while (idx < iovcnt) {
        while (idx < iovcnt && iov[idx].iov_len == 0) idx++;
        if (idx >= iovcnt) break;
        ssize_t k = writev(fd, iov + idx, iovcnt - idx);
        if (k <= 0) {
            if (k < 0 && errno == EINTR) continue;
            return false;
        }
        size_t rem = (size_t)k;
        while (idx < iovcnt && rem >= iov[idx].iov_len) {
            rem -= iov[idx].iov_len;
            idx++;
        }
        if (idx < iovcnt && rem > 0) {
            iov[idx].iov_base = (uint8_t *)iov[idx].iov_base + rem;
            iov[idx].iov_len -= rem;
        }
    }
    return true;
}

static bool read_buffered(rctl_ipc *c, void *buf, size_t n) {
    uint8_t *dst = (uint8_t *)buf;
    while (n > 0) {
        size_t avail = c->rlen - c->rpos;
        if (avail > 0) {
            size_t take = avail < n ? avail : n;
            memcpy(dst, c->rbuf + c->rpos, take);
            c->rpos += take;
            if (c->rpos == c->rlen) c->rpos = c->rlen = 0;
            dst += take;
            n -= take;
            continue;
        }
        // Large payload with empty buffer: read directly into destination
        // to avoid copying through rbuf.
        if (!c->rbuf || n >= c->rcap) {
            ssize_t k = read(c->fd, dst, n);
            if (k == 0) return false;
            if (k < 0) {
                if (errno == EINTR) continue;
                return false;
            }
            dst += (size_t)k;
            n -= (size_t)k;
            continue;
        }
        ssize_t k = read(c->fd, c->rbuf, c->rcap);
        if (k == 0) return false;
        if (k < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        c->rpos = 0;
        c->rlen = (size_t)k;
    }
    return true;
}

static void put_hdr(uint8_t hdr[5], uint8_t type, uint32_t len) {
    hdr[0] = type;
    hdr[1] = (uint8_t)(len >> 24);
    hdr[2] = (uint8_t)(len >> 16);
    hdr[3] = (uint8_t)(len >> 8);
    hdr[4] = (uint8_t)(len);
}

bool rctl_ipc_send(rctl_ipc *c, uint8_t type, const void *data, uint32_t len) {
    if (!c || c->fd < 0 || (len > 0 && !data) || len > RCTL_IPC_MAX_FRAME) return false;
    if (len <= 256) {
        uint8_t stack[5 + 256];
        put_hdr(stack, type, len);
        if (len) memcpy(stack + 5, data, len);
        return write_all(c->fd, stack, 5 + (size_t)len);
    }
    uint8_t hdr[5];
    put_hdr(hdr, type, len);
    struct iovec iov[2];
    iov[0].iov_base = hdr;
    iov[0].iov_len = sizeof(hdr);
    iov[1].iov_base = (void *)data;
    iov[1].iov_len = len;
    return writev_all(c->fd, iov, 2);
}

bool rctl_ipc_send_prefixed(rctl_ipc *c, uint8_t type, uint8_t prefix,
                            const void *data, uint32_t len) {
    if (!c || c->fd < 0 || (len > 0 && !data) || len >= RCTL_IPC_MAX_FRAME) return false;
    uint32_t total = len + 1;
    if (len <= 250) {
        uint8_t stack[6 + 250];
        put_hdr(stack, type, total);
        stack[5] = prefix;
        if (len) memcpy(stack + 6, data, len);
        return write_all(c->fd, stack, 6 + (size_t)len);
    }
    uint8_t hdr[6];
    put_hdr(hdr, type, total);
    hdr[5] = prefix;
    struct iovec iov[2];
    iov[0].iov_base = hdr;
    iov[0].iov_len = sizeof(hdr);
    iov[1].iov_base = (void *)data;
    iov[1].iov_len = len;
    return writev_all(c->fd, iov, 2);
}

bool rctl_ipc_recv(rctl_ipc *c, uint8_t *type, uint8_t **out, uint32_t *len) {
    if (!c || c->fd < 0 || !type || !out || !len) return false;
    uint8_t hdr[5];
    if (!read_buffered(c, hdr, sizeof(hdr))) return false;
    uint32_t n = ((uint32_t)hdr[1] << 24) | ((uint32_t)hdr[2] << 16) |
                 ((uint32_t)hdr[3] << 8)  |  (uint32_t)hdr[4];
    if (n > RCTL_IPC_MAX_FRAME) return false;
    uint8_t *buf = NULL;
    if (n) {
        buf = (uint8_t *)malloc(n);
        if (!buf) return false;
        if (!read_buffered(c, buf, n)) {
            free(buf);
            return false;
        }
    }
    *type = hdr[0];
    *out = buf;
    *len = n;
    return true;
}

bool rctl_ipc_recv_into(rctl_ipc *c, uint8_t *type, uint8_t **buf,
                        uint32_t *cap, uint32_t *len) {
    if (!c || c->fd < 0 || !type || !buf || !cap || !len) return false;
    uint8_t hdr[5];
    if (!read_buffered(c, hdr, sizeof(hdr))) return false;
    uint32_t n = ((uint32_t)hdr[1] << 24) | ((uint32_t)hdr[2] << 16) |
                 ((uint32_t)hdr[3] << 8)  |  (uint32_t)hdr[4];
    if (n > RCTL_IPC_MAX_FRAME) return false;
    if (n > *cap) {
        uint32_t next_cap = *cap ? *cap : 4096u;
        while (next_cap < n) {
            if (next_cap > RCTL_IPC_MAX_FRAME / 2u) {
                next_cap = n;
                break;
            }
            next_cap *= 2u;
        }
        uint8_t *grown = (uint8_t *)realloc(*buf, next_cap);
        if (!grown) return false;
        *buf = grown;
        *cap = next_cap;
    }
    if (n && !read_buffered(c, *buf, n)) return false;
    *type = hdr[0];
    *len = n;
    return true;
}

void rctl_ipc_close(rctl_ipc *c) {
    if (!c) return;
    if (c->fd >= 0) close(c->fd);
    free(c->rbuf);
    free(c);
}

void rctl_ipc_server_close(rctl_ipc_server *s) {
    if (!s) return;
    if (s->fd >= 0) close(s->fd);
    if (s->path[0]) unlink(s->path);
    free(s);
}

static bool fill_addr(struct sockaddr_un *a, const char *path) {
    if (!path || !path[0]) return false;
    size_t len = strlen(path);
    if (len >= sizeof(a->sun_path)) return false;
    memset(a, 0, sizeof(*a));
    a->sun_family = AF_UNIX;
    memcpy(a->sun_path, path, len + 1);
    return true;
}

static rctl_ipc *alloc_ipc(int fd) {
    rctl_ipc *c = (rctl_ipc *)calloc(1, sizeof(*c));
    if (!c) {
        close(fd);
        return NULL;
    }
    c->fd = fd;
    c->rbuf = (uint8_t *)malloc(RCTL_IPC_RBUF_CAP);
    if (c->rbuf) c->rcap = RCTL_IPC_RBUF_CAP;
    configure_fd(fd, true);
    return c;
}

rctl_ipc_server *rctl_ipc_listen(const char *path) {
    struct sockaddr_un a;
    if (!fill_addr(&a, path)) return NULL;
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return NULL;
    configure_fd(fd, false);
    unlink(path);
    if (bind(fd, (struct sockaddr *)&a, sizeof(a)) < 0) {
        close(fd);
        return NULL;
    }
    chmod(path, 0777);                 // SpringBoard runs as mobile; let it connect
    if (listen(fd, 4) < 0) {
        close(fd);
        unlink(path);
        return NULL;
    }
    rctl_ipc_server *s = (rctl_ipc_server *)calloc(1, sizeof(*s));
    if (!s) {
        close(fd);
        unlink(path);
        return NULL;
    }
    s->fd = fd;
    memcpy(s->path, a.sun_path, sizeof(s->path));
    return s;
}

rctl_ipc *rctl_ipc_accept(rctl_ipc_server *s) {
    if (!s || s->fd < 0) return NULL;
    int fd;
    for (;;) {
        fd = accept(s->fd, NULL, NULL);
        if (fd < 0 && errno == EINTR) continue;
        break;
    }
    if (fd < 0) return NULL;
    return alloc_ipc(fd);
}

rctl_ipc *rctl_ipc_connect(const char *path) {
    struct sockaddr_un a;
    if (!fill_addr(&a, path)) return NULL;
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return NULL;
    for (;;) {
        if (connect(fd, (struct sockaddr *)&a, sizeof(a)) == 0) break;
        if (errno == EINTR) continue;
        close(fd);
        return NULL;
    }
    // SpringBoard reconnects to rctld through this path; a failed allocation
    // must close the socket and return so the existing retry loop reconnects,
    // not crash the tweak.
    return alloc_ipc(fd);
}
