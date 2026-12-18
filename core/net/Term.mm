// Term.mm — WebSocket-backed root PTY terminal & local WebRTC signaling WS.
//
// Browser -> daemon binary frames:
//   [1][UTF-8 input bytes]                     write to PTY
//   [2][2B BE cols][2B BE rows]                resize PTY
// Daemon -> browser binary frames:
//   raw PTY bytes, including ANSI colors and cursor-control sequences.

#import "net/Term.h"
#import "platform/Paths.h"
#import "net/WebRTCBridge.h"
#import <CommonCrypto/CommonDigest.h>
#import <errno.h>
#import <fcntl.h>
#import <poll.h>
#import <pthread.h>
#import <signal.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <sys/ioctl.h>
#import <sys/socket.h>
#import <sys/uio.h>
#import <sys/wait.h>
#import <termios.h>
#import <unistd.h>
#import <util.h>

struct term_session {
    int ws_fd;
    int pty_fd;
    int wake_pipe[2];
    pid_t child;
    int running; // atomic bool (0 or 1)
    pthread_mutex_t send_mtx;
};

static void set_fd_cloexec(int fd) {
    if (fd < 0) return;
    int fl = fcntl(fd, F_GETFD, 0);
    if (fl >= 0) (void)fcntl(fd, F_SETFD, fl | FD_CLOEXEC);
}

static void set_fd_nonblock(int fd) {
    if (fd < 0) return;
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0) (void)fcntl(fd, F_SETFL, fl | O_NONBLOCK);
}

static bool send_full(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t off = 0;
    while (off < len) {
        ssize_t w = send(fd, p + off, len - off, MSG_NOSIGNAL);
        if (w <= 0) { if (w < 0 && errno == EINTR) continue; return false; }
        off += (size_t)w;
    }
    return true;
}

static bool writev_full_sock(int fd, struct iovec *iov, int iovcnt) {
    int idx = 0;
    while (idx < iovcnt) {
        while (idx < iovcnt && iov[idx].iov_len == 0) idx++;
        if (idx >= iovcnt) break;
        ssize_t w = writev(fd, iov + idx, iovcnt - idx);
        if (w <= 0) {
            if (w < 0 && errno == EINTR) continue;
            return false;
        }
        size_t rem = (size_t)w;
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

static bool write_pty_full(int fd, const uint8_t *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t w = write(fd, buf + off, len - off);
        if (w > 0) {
            off += (size_t)w;
            continue;
        }
        if (w < 0 && errno == EINTR) continue;
        if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            struct pollfd pfd = { fd, POLLOUT, 0 };
            int prc = poll(&pfd, 1, 2000);
            if (prc <= 0) return false;
            continue;
        }
        return false;
    }
    return true;
}

// Buffered WebSocket reader: eliminates 3-4 tiny recv() syscalls per WS frame
// and reuses its frame payload buffer across messages.
struct ws_reader {
    int fd;
    uint8_t rbuf[16384];
    size_t rpos;
    size_t rlen;
    uint8_t *payload;
    size_t payload_cap;
};

static void ws_reader_init(struct ws_reader *r, int fd) {
    r->fd = fd;
    r->rpos = 0;
    r->rlen = 0;
    r->payload = NULL;
    r->payload_cap = 0;
}

static void ws_reader_destroy(struct ws_reader *r) {
    free(r->payload);
    r->payload = NULL;
    r->payload_cap = 0;
}

static bool ws_read_exact(struct ws_reader *r, void *dst, size_t n) {
    uint8_t *out = (uint8_t *)dst;
    while (n > 0) {
        size_t avail = r->rlen - r->rpos;
        if (avail > 0) {
            size_t take = avail < n ? avail : n;
            memcpy(out, r->rbuf + r->rpos, take);
            r->rpos += take;
            if (r->rpos == r->rlen) r->rpos = r->rlen = 0;
            out += take;
            n -= take;
            continue;
        }
        if (n >= sizeof(r->rbuf)) {
            ssize_t k = recv(r->fd, out, n, 0);
            if (k < 0 && errno == EINTR) continue;
            if (k <= 0) return false;
            out += (size_t)k;
            n -= (size_t)k;
            continue;
        }
        ssize_t k = recv(r->fd, r->rbuf, sizeof(r->rbuf), 0);
        if (k < 0 && errno == EINTR) continue;
        if (k <= 0) return false;
        r->rpos = 0;
        r->rlen = (size_t)k;
    }
    return true;
}

static void ws_unmask(uint8_t *p, size_t len, const uint8_t mask[4]) {
    uint32_t m32;
    memcpy(&m32, mask, 4);
    uint64_t m64 = ((uint64_t)m32 << 32) | (uint64_t)m32;
    size_t i = 0;
    while (i + 8 <= len) {
        uint64_t v;
        memcpy(&v, p + i, 8);
        v ^= m64;
        memcpy(p + i, &v, 8);
        i += 8;
    }
    while (i < len) {
        p[i] ^= mask[i & 3];
        i++;
    }
}

static bool ws_recv_frame(struct ws_reader *r, uint8_t *opcode, uint8_t **payload, size_t *payload_len) {
    uint8_t h[2];
    if (!ws_read_exact(r, h, 2)) return false;
    *opcode = h[0] & 0x0f;
    bool masked = (h[1] & 0x80) != 0;
    uint64_t len = h[1] & 0x7f;
    if (len == 126) {
        uint8_t x[2];
        if (!ws_read_exact(r, x, 2)) return false;
        len = ((uint64_t)x[0] << 8) | x[1];
    } else if (len == 127) {
        uint8_t x[8];
        if (!ws_read_exact(r, x, 8)) return false;
        len = 0;
        for (int i = 0; i < 8; i++) len = (len << 8) | x[i];
    }
    if (len > (1u << 20)) return false;
    uint8_t mask[4] = {0, 0, 0, 0};
    if (masked && !ws_read_exact(r, mask, 4)) return false;
    size_t need = (size_t)len + 1;
    if (need > r->payload_cap) {
        size_t next_cap = r->payload_cap ? r->payload_cap : 4096;
        while (next_cap < need) next_cap *= 2;
        uint8_t *grown = (uint8_t *)realloc(r->payload, next_cap);
        if (!grown) return false;
        r->payload = grown;
        r->payload_cap = next_cap;
    }
    if (len && !ws_read_exact(r, r->payload, (size_t)len)) return false;
    if (masked && len) ws_unmask(r->payload, (size_t)len, mask);
    r->payload[len] = 0;
    *payload = r->payload;
    *payload_len = (size_t)len;
    return true;
}

static bool header_value(const char *req, const char *name, char *out, size_t out_len) {
    size_t name_len = strlen(name);
    const char *p = req;
    while ((p = strstr(p, "\r\n")) != NULL) {
        p += 2;
        if (*p == '\r' || *p == '\n' || !*p) break;
        if (strncasecmp(p, name, name_len) == 0 && p[name_len] == ':') {
            p += name_len + 1;
            while (*p == ' ' || *p == '\t') p++;
            size_t n = 0;
            while (p[n] && !(p[n] == '\r' && p[n + 1] == '\n') && n + 1 < out_len) {
                out[n] = p[n];
                n++;
            }
            out[n] = 0;
            return true;
        }
    }
    if (out_len) out[0] = 0;
    return false;
}

static char *base64_encode(const uint8_t *data, size_t len) {
    static const char tbl[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    size_t out_len = ((len + 2) / 3) * 4;
    char *out = (char *)malloc(out_len + 1);
    if (!out) return NULL;
    size_t i = 0, j = 0;
    while (i < len) {
        uint32_t a = i < len ? data[i++] : 0;
        uint32_t b = i < len ? data[i++] : 0;
        uint32_t c = i < len ? data[i++] : 0;
        uint32_t v = (a << 16) | (b << 8) | c;
        out[j++] = tbl[(v >> 18) & 63];
        out[j++] = tbl[(v >> 12) & 63];
        out[j++] = tbl[(v >> 6) & 63];
        out[j++] = tbl[v & 63];
    }
    size_t rem = len % 3;
    if (rem) {
        out[out_len - 1] = '=';
        if (rem == 1) out[out_len - 2] = '=';
    }
    out[out_len] = 0;
    return out;
}

static char *ws_accept_key(const char *client_key) {
    char buf[256];
    snprintf(buf, sizeof(buf), "%s258EAFA5-E914-47DA-95CA-C5AB0DC85B11", client_key);
    uint8_t digest[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(buf, (CC_LONG)strlen(buf), digest);
    return base64_encode(digest, sizeof(digest));
}

static bool ws_send_frame(int fd, uint8_t opcode, const void *data, size_t len) {
    uint8_t hdr[10];
    size_t hn = 0;
    hdr[hn++] = 0x80 | (opcode & 0x0f);
    if (len < 126) {
        hdr[hn++] = (uint8_t)len;
    } else if (len <= 65535) {
        hdr[hn++] = 126;
        hdr[hn++] = (uint8_t)(len >> 8);
        hdr[hn++] = (uint8_t)len;
    } else {
        hdr[hn++] = 127;
        for (int i = 7; i >= 0; i--) hdr[hn++] = (uint8_t)((uint64_t)len >> (i * 8));
    }
    if (len == 0) return send_full(fd, hdr, hn);
    struct iovec iov[2] = {
        { hdr, hn },
        { (void *)data, len },
    };
    return writev_full_sock(fd, iov, 2);
}

static bool term_send(struct term_session *t, const void *data, size_t len) {
    pthread_mutex_lock(&t->send_mtx);
    bool ok = ws_send_frame(t->ws_fd, 2, data, len);
    pthread_mutex_unlock(&t->send_mtx);
    return ok;
}

static void term_resize(struct term_session *t, uint16_t cols, uint16_t rows) {
    if (cols < 20) cols = 20;
    if (rows < 5) rows = 5;
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_col = cols;
    ws.ws_row = rows;
    ioctl(t->pty_fd, TIOCSWINSZ, &ws);
}

static void *term_pty_loop(void *arg) {
    struct term_session *t = (struct term_session *)arg;
    uint8_t buf[16384];
    while (__atomic_load_n(&t->running, __ATOMIC_ACQUIRE)) {
        struct pollfd pfds[2] = {
            { t->pty_fd, POLLIN, 0 },
            { t->wake_pipe[0], POLLIN, 0 },
        };
        int prc = poll(pfds, 2, -1);
        if (prc < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if ((pfds[1].revents & (POLLIN | POLLHUP | POLLERR)) ||
            !__atomic_load_n(&t->running, __ATOMIC_ACQUIRE)) {
            break;
        }
        if (!(pfds[0].revents & (POLLIN | POLLHUP | POLLERR))) continue;

        // Batch immediately available PTY bytes up to 16 KiB per WS frame.
        size_t total = 0;
        bool eof = false;
        while (total < sizeof(buf)) {
            ssize_t n = read(t->pty_fd, buf + total, sizeof(buf) - total);
            if (n > 0) {
                total += (size_t)n;
                continue;
            }
            if (n < 0 && errno == EINTR) continue;
            if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) break;
            eof = true;
            break;
        }
        if (total > 0 && !term_send(t, buf, total)) break;
        if (eof) break;
    }
    __atomic_store_n(&t->running, 0, __ATOMIC_RELEASE);
    shutdown(t->ws_fd, SHUT_RDWR);
    return NULL;
}

static bool spawn_term(struct term_session *t, uint16_t cols, uint16_t rows) {
    // Resolve jailbreak paths, and build the child's environment and argv in
    // the parent, before forking the threaded daemon: after fork only
    // async-signal-safe calls may run here (a malloc in the child can deadlock
    // on the heap lock held by another daemon thread and leave a forked daemon
    // twin behind), so the child only closes fds, chdirs, and execve's.
    const char *shell = RCTL_ROOT_PATH("/bin/sh");
    if (!shell || access(shell, X_OK) != 0) return false;
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_col = cols ? cols : 100;
    ws.ws_row = rows ? rows : 30;
    const char *bins[] = {
        RCTL_ROOT_PATH("/usr/local/bin"), RCTL_ROOT_PATH("/usr/bin"),
        RCTL_ROOT_PATH("/bin"), RCTL_ROOT_PATH("/usr/sbin"), RCTL_ROOT_PATH("/sbin"),
        "/usr/bin", "/bin", "/usr/sbin", "/sbin",
    };
    size_t path_len = sizeof("PATH=");
    for (size_t i = 0; i < sizeof(bins) / sizeof(bins[0]); i++) {
        path_len += strlen(bins[i]) + 1;
    }
    char *path_kv = (char *)malloc(path_len);
    size_t shell_kv_len = strlen(shell) + sizeof("SHELL=");
    char *shell_kv = (char *)malloc(shell_kv_len);
    if (!path_kv || !shell_kv) {
        free(path_kv);
        free(shell_kv);
        return false;
    }
    snprintf(path_kv, path_len, "PATH=");
    size_t off = strlen(path_kv);
    for (size_t i = 0; i < sizeof(bins) / sizeof(bins[0]); i++) {
        off += (size_t)snprintf(path_kv + off, path_len - off, "%s%s", i ? ":" : "", bins[i]);
    }
    snprintf(shell_kv, shell_kv_len, "SHELL=%s", shell);
    const char *env_kv[] = {
        "TERM=xterm-256color", "HOME=/var/root", "USER=root", "LOGNAME=root",
        shell_kv, path_kv, "PS1=${PWD} # ", NULL,
    };
    char *argv[] = { (char *)"sh", (char *)"-i", NULL };
    // getdtablesize in the parent keeps the child strictly async-signal-safe.
    int maxFD = getdtablesize();
    pid_t pid = forkpty(&t->pty_fd, NULL, NULL, &ws);
    if (pid < 0) {
        free(path_kv);
        free(shell_kv);
        return false;
    }
    if (pid == 0) {
        // Only async-signal-safe calls after fork in this multithreaded daemon.
        for (int i = 3; i < maxFD; i++) close(i);
        (void)chdir("/var/root");
        execve(shell, argv, (char *const *)env_kv);
        _exit(127);
    }
    free(path_kv);
    free(shell_kv);
    set_fd_cloexec(t->pty_fd);
    set_fd_nonblock(t->pty_fd);
    t->child = pid;
    return true;
}

static void reap_term_child(pid_t child) {
    if (child <= 0) return;
    // The PTY child started its own session via forkpty/login_tty; signal its
    // process group and direct PID, then reliably reap so no zombie lingers.
    kill(-child, SIGHUP);
    kill(child, SIGHUP);
    int st = 0;
    for (int i = 0; i < 15; i++) {
        pid_t rc = waitpid(child, &st, WNOHANG);
        if (rc == child || (rc < 0 && errno == ECHILD)) return;
        usleep(10000);
    }
    kill(-child, SIGKILL);
    kill(child, SIGKILL);
    while (waitpid(child, &st, 0) < 0 && errno == EINTR) {}
}

void rctl_term_handle_ws(int fd, const char *req) {
#ifdef SO_NOSIGPIPE
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
    char key[160];
    if (!header_value(req, "Sec-WebSocket-Key", key, sizeof(key))) {
        const char *body = "missing websocket key";
        char h[160];
        int n = snprintf(h, sizeof(h),
            "HTTP/1.1 400 Bad Request\r\nContent-Length: %zu\r\nConnection: close\r\n\r\n",
            strlen(body));
        struct iovec iov[2] = { { h, (size_t)n }, { (void *)body, strlen(body) } };
        writev_full_sock(fd, iov, 2);
        close(fd);
        return;
    }

    char *accept = ws_accept_key(key);
    if (!accept) { close(fd); return; }
    char resp[512];
    int rn = snprintf(resp, sizeof(resp),
        "HTTP/1.1 101 Switching Protocols\r\n"
        "Upgrade: websocket\r\n"
        "Connection: Upgrade\r\n"
        "Sec-WebSocket-Accept: %s\r\n"
        "Cache-Control: no-cache\r\n\r\n", accept);
    free(accept);
    if (rn <= 0 || !send_full(fd, resp, (size_t)rn)) { close(fd); return; }

    uint16_t cols = 100, rows = 30;
    const char *p;
    if ((p = strstr(req, "cols="))) cols = (uint16_t)atoi(p + 5);
    if ((p = strstr(req, "rows="))) rows = (uint16_t)atoi(p + 5);

    struct term_session t;
    memset(&t, 0, sizeof(t));
    t.ws_fd = fd;
    t.pty_fd = -1;
    t.wake_pipe[0] = -1;
    t.wake_pipe[1] = -1;
    t.child = -1;
    __atomic_store_n(&t.running, 1, __ATOMIC_RELEASE);
    pthread_mutex_init(&t.send_mtx, NULL);

    if (pipe(t.wake_pipe) != 0) {
        close(fd);
        pthread_mutex_destroy(&t.send_mtx);
        return;
    }
    set_fd_cloexec(t.wake_pipe[0]);
    set_fd_cloexec(t.wake_pipe[1]);
    set_fd_nonblock(t.wake_pipe[0]);
    set_fd_nonblock(t.wake_pipe[1]);

    if (!spawn_term(&t, cols, rows)) {
        const char *msg = "failed to start shell\r\n";
        ws_send_frame(fd, 2, msg, strlen(msg));
        close(t.wake_pipe[0]);
        close(t.wake_pipe[1]);
        close(fd);
        pthread_mutex_destroy(&t.send_mtx);
        return;
    }

    const char *hello = "\033[32mrctl root terminal\033[0m\r\n";
    term_send(&t, hello, strlen(hello));

    pthread_t out_thread;
    bool out_started = (pthread_create(&out_thread, NULL, term_pty_loop, &t) == 0);
    if (!out_started) __atomic_store_n(&t.running, 0, __ATOMIC_RELEASE);

    struct ws_reader reader;
    ws_reader_init(&reader, fd);
    while (__atomic_load_n(&t.running, __ATOMIC_ACQUIRE)) {
        uint8_t op = 0;
        uint8_t *payload = NULL;
        size_t len = 0;
        if (!ws_recv_frame(&reader, &op, &payload, &len)) break;
        if (op == 0x8) break;
        if (op == 0x9) {
            pthread_mutex_lock(&t.send_mtx);
            ws_send_frame(fd, 0xA, payload, len);
            pthread_mutex_unlock(&t.send_mtx);
            continue;
        }
        if ((op == 0x2 || op == 0x1) && len > 0) {
            if (payload[0] == 1 && len > 1) {
                (void)write_pty_full(t.pty_fd, payload + 1, len - 1);
            } else if (payload[0] == 2 && len >= 5) {
                uint16_t c = (uint16_t)((payload[1] << 8) | payload[2]);
                uint16_t r = (uint16_t)((payload[3] << 8) | payload[4]);
                term_resize(&t, c, r);
            }
        }
    }
    ws_reader_destroy(&reader);

    // Signal out_thread to stop and join it BEFORE closing fds or destroying
    // stack-allocated term_session/send_mtx (fixes use-after-free on teardown).
    __atomic_store_n(&t.running, 0, __ATOMIC_RELEASE);
    {
        uint8_t b = 1;
        (void)write(t.wake_pipe[1], &b, 1);
    }
    shutdown(fd, SHUT_RDWR);
    if (out_started) pthread_join(out_thread, NULL);

    if (t.pty_fd >= 0) close(t.pty_fd);
    reap_term_child(t.child);
    close(t.wake_pipe[0]);
    close(t.wake_pipe[1]);
    close(fd);
    pthread_mutex_destroy(&t.send_mtx);
}

// ---- WebRTC local signaling over WebSocket (/ws/signal) --------------------
struct signal_session {
    int ws_fd;
    pthread_mutex_t send_mtx;
};

static void signal_ws_send(void *ctx, const char *json) {
    struct signal_session *s = (struct signal_session *)ctx;
    if (!s || !json) return;
    pthread_mutex_lock(&s->send_mtx);
    ws_send_frame(s->ws_fd, 0x1, json, strlen(json));
    pthread_mutex_unlock(&s->send_mtx);
}

void rctl_signal_handle_ws(int fd, const char *req) {
#ifdef SO_NOSIGPIPE
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
    char key[160];
    if (!header_value(req, "Sec-WebSocket-Key", key, sizeof(key))) {
        const char *body = "missing websocket key";
        char h[160];
        int n = snprintf(h, sizeof(h),
            "HTTP/1.1 400 Bad Request\r\nContent-Length: %zu\r\nConnection: close\r\n\r\n",
            strlen(body));
        struct iovec iov[2] = { { h, (size_t)n }, { (void *)body, strlen(body) } };
        writev_full_sock(fd, iov, 2);
        close(fd);
        return;
    }
    char *accept = ws_accept_key(key);
    if (!accept) { close(fd); return; }
    char resp[512];
    int rn = snprintf(resp, sizeof(resp),
        "HTTP/1.1 101 Switching Protocols\r\n"
        "Upgrade: websocket\r\n"
        "Connection: Upgrade\r\n"
        "Sec-WebSocket-Accept: %s\r\n"
        "Cache-Control: no-cache\r\n\r\n", accept);
    free(accept);
    if (rn <= 0 || !send_full(fd, resp, (size_t)rn)) { close(fd); return; }

    static unsigned long s_counter = 0;
    unsigned long seq = __atomic_add_fetch(&s_counter, 1, __ATOMIC_RELAXED);
    bool camera = strstr(req, "GET /ws/signal?media=camera ") != NULL;
    char id[48];
    snprintf(id, sizeof(id), camera ? "lcam_%d_%lu" : "lws_%d_%lu", fd, seq);

    struct signal_session s;
    s.ws_fd = fd;
    pthread_mutex_init(&s.send_mtx, NULL);

    rctl_webrtc_route_session(id, signal_ws_send, &s);
    char openmsg[192];
    snprintf(openmsg, sizeof(openmsg),
             "{\"type\":\"webrtc_signal\",\"id\":\"%s\",\"kind\":\"open\",\"payload\":{\"role\":\"%s\",\"ice\":[]}}",
             id, camera ? "camera" : "screen");
    rctl_webrtc_handle_signal(openmsg);

    struct ws_reader reader;
    ws_reader_init(&reader, fd);
    for (;;) {
        uint8_t op = 0;
        uint8_t *payload = NULL;
        size_t len = 0;
        if (!ws_recv_frame(&reader, &op, &payload, &len)) break;
        if (op == 0x8) break;
        if (op == 0x9) {
            pthread_mutex_lock(&s.send_mtx);
            ws_send_frame(fd, 0xA, payload, len);
            pthread_mutex_unlock(&s.send_mtx);
            continue;
        }
        if ((op == 0x1 || op == 0x2) && len > 0) {
            rctl_webrtc_handle_local_signal(id, (const char *)payload);
        }
    }
    ws_reader_destroy(&reader);

    char closemsg[128];
    snprintf(closemsg, sizeof(closemsg),
             "{\"type\":\"webrtc_signal\",\"id\":\"%s\",\"kind\":\"close\"}", id);
    rctl_webrtc_handle_signal(closemsg);
    rctl_webrtc_unroute_session(id);
    close(fd);
    pthread_mutex_destroy(&s.send_mtx);
}
