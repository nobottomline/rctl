// HttpStreamServer.mm — minimal HTTP server that streams H.264 access units to
// browsers, where WebCodecs decodes them. Application framing inside the HTTP
// (chunked) body:
//   [1 byte type][4 byte BE length][type-specific payload].
// Type 0/1 video payload: [8 byte BE pts_us][Annex-B data].
// Type 4 PCM payload: [8 byte BE pts_us][4 byte BE rate][channels][bytes/sample]
//                     [2 byte BE frames][interleaved s16le data].

#import "net/HttpStreamServer.h"
#import "net/HttpHeaders.h"
#import "platform/Paths.h"
#import "net/Term.h"
#import <pthread.h>
#import <sys/socket.h>
#import <sys/uio.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <fcntl.h>
#import <errno.h>
#import <signal.h>
#import <string.h>
#import <stdlib.h>
#import <stdio.h>
#import <math.h>
#import <sys/stat.h>
#import <time.h>

#define RCTL_MAX_CLIENTS 8
#define RCTL_MAX_CONNS 32        // concurrent remote connections (each worker ~0.5-1 MB stack)
#define RCTL_MAX_CONNS_TOTAL 64  // including loopback, so Relay-only mode stays bounded too
#define RCTL_SUB_QUEUE_MAX 24    // per-subscriber queued frames before drop-to-latest
#define RCTL_AUDIO_TEST_RATE 48000
#define RCTL_AUDIO_TEST_FRAMES 960
#define RCTL_AUDIO_MAX_CHANNELS 2
#define RCTL_AUDIO_MAX_FRAMES 4096
#define RCTL_WORKER_IDLE_SECS 5

// Reference-counted HTTP-chunk-framed buffer shared across all /stream
// subscribers without per-subscriber malloc/memcpy.
typedef struct {
    int refs;        // atomic refcount
    size_t len;
    uint8_t data[];
} rctl_chunk;

static inline rctl_chunk *chunk_retain(rctl_chunk *c) {
    if (c) __atomic_add_fetch(&c->refs, 1, __ATOMIC_RELAXED);
    return c;
}

static inline void chunk_release(rctl_chunk *c) {
    if (c && __atomic_sub_fetch(&c->refs, 1, __ATOMIC_ACQ_REL) == 0) free(c);
}

// One queued, already-framed message for a subscriber.
typedef struct {
    rctl_chunk *chunk;   // shared refcounted chunk bytes ready to send
    bool        is_video;
    bool        is_key;
} rctl_frame;

// A /stream subscriber. Each slot has its own lock so flushing one subscriber
// never holds the global server mutex or stalls fast subscribers / REST handlers.
typedef struct {
    pthread_mutex_t lock;
    int fd;                          // -1 = empty slot
    int has_fd;                      // atomic fast-path check (0 or 1)
    uint64_t gen;                    // monotonic generation per registration (guarded by lock)
    rctl_frame q[RCTL_SUB_QUEUE_MAX];
    int head, count;
    size_t cur_off;                  // bytes of q[head] already sent
    bool needs_keyframe;             // dropped video; skip deltas until a keyframe
    bool lagging;                    // overflowed at least once (adaptation hint)
} rctl_sub;

typedef struct {
    int fd;
    bool loopback;
} rctl_work_item;

struct rctl_http_server {
    int listen_fd;
    int port;
    pthread_t thread;
    pthread_mutex_t mtx;             // protects callbacks, keyframe, orientation, slot claims, audio_test
    pthread_mutex_t session_cb_mtx;  // serializes 0<->1 session_cb notifications off s->mtx
    pthread_cond_t audio_cond;       // wakes audio_test_loop only when enabled or stopping
    rctl_sub subs[RCTL_MAX_CLIENTS];
    bool sub_claimed[RCTL_MAX_CLIENTS]; // guarded by s->mtx
    int active_subs;                 // atomic live /stream subscriber count
    uint8_t *keyframe;
    size_t keyframe_len;
    size_t keyframe_cap;
    uint64_t keyframe_pts_us;
    int orientation;                 // written under s->mtx with release store; read atomically
    rctl_reconfigure_cb recfg;
    void *recfg_ctx;
    rctl_input_cb input_cb;
    void *input_ctx;
    rctl_key_cb key_cb;
    void *key_ctx;
    rctl_rest_cb rest_cb;
    void *rest_ctx;
    rctl_session_cb session_cb;
    void *session_ctx;
    pthread_t audio_thread;
    bool audio_thread_started;
    bool audio_test_on;
    int audio_test_hz;
    uint64_t audio_test_pts_us;
    double audio_test_phase;
    bool was_active;                 // last-notified state (a /stream client present)
    time_t control_client_log_at;    // rate-limit missing-package diagnostics
    int running;                     // atomic bool (0 or 1)
    int live_conns;                  // concurrent active connections, total (atomic)
    int live_remote;                 // non-loopback active connections (atomic)
    int live_loopback;               // loopback active connections (atomic)
    bool loopback_only;              // Relay-only binding: loopback owns the whole budget

    // Demand-driven bounded worker pool: reuses warm threads & their 16KB
    // header buffers on burst traffic, scales up to RCTL_MAX_CONNS_TOTAL for
    // concurrent blocking requests (/v1/camera + /v1/cam_upload, WS, downloads),
    // and reaps idle workers after RCTL_WORKER_IDLE_SECS so idle = 0 threads.
    pthread_mutex_t pool_mtx;
    pthread_cond_t pool_cond;
    pthread_cond_t pool_drain_cond;
    rctl_work_item work_q[RCTL_MAX_CONNS_TOTAL];
    int work_head;
    int work_count;
    int total_workers;               // guarded by pool_mtx
    int idle_workers;                // guarded by pool_mtx
    int busy_workers;                // guarded by pool_mtx
    bool pool_stopping;              // guarded by pool_mtx
};

// Monotonic seconds for phase deadlines: wall-clock jumps (NTP, manual) must
// not extend or truncate request timeouts.
static double monotonic_seconds(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static void set_cloexec(int fd) {
    int fl = fcntl(fd, F_GETFD, 0);
    if (fl >= 0) (void)fcntl(fd, F_SETFD, fl | FD_CLOEXEC);
}

static char *read_file(const char *path, size_t *outLen) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return NULL;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size <= 0) {
        close(fd);
        return NULL;
    }
    size_t n = (size_t)st.st_size;
    char *b = (char *)malloc(n + 1);
    if (!b) { close(fd); return NULL; }
    size_t off = 0;
    while (off < n) {
        ssize_t k = read(fd, b + off, n - off);
        if (k < 0 && errno == EINTR) continue;
        if (k <= 0) break;
        off += (size_t)k;
    }
    close(fd);
    if (off == 0) { free(b); return NULL; }
    b[off] = 0;
    if (outLen) *outLen = off;
    return b;
}

static void send_data(int fd, const char *status, const char *ctype,
                      const void *body, size_t len);
static void send_text(int fd, const char *status, const char *ctype, const char *body);
static bool send_full(int fd, const void *buf, size_t len);

static bool writev_full(int fd, struct iovec *iov, int iovcnt) {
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

// Bounded-memory file streaming with HTTP response headers coalesced into the
// first writev() syscall. Do NOT use Darwin sendfile(): on iOS XNU, SYS_sendfile
// (#337) is unimplemented and terminates the process with SIGSYS.
static bool stream_file_with_header(int sock_fd, int file_fd, off_t file_size,
                                    const char *header, size_t header_len) {
    if (file_size <= 0) return send_full(sock_fd, header, header_len);
    static constexpr size_t kStreamChunkBytes = 256 * 1024;
    size_t buf_cap = (off_t)kStreamChunkBytes < file_size ? kStreamChunkBytes : (size_t)file_size;
    uint8_t *buffer = (uint8_t *)malloc(buf_cap);
    if (!buffer) return false;

    off_t rem = file_size;
    bool hdr_sent = false;
    bool ok = true;
    while (rem > 0) {
        size_t to_read = (off_t)buf_cap < rem ? buf_cap : (size_t)rem;
        ssize_t count = read(file_fd, buffer, to_read);
        if (count == 0) break; // file truncated before EOF
        if (count < 0) {
            if (errno == EINTR) continue;
            ok = false;
            break;
        }
        if (!hdr_sent) {
            struct iovec iov[2] = {
                { (void *)header, header_len },
                { buffer, (size_t)count },
            };
            if (!writev_full(sock_fd, iov, 2)) { ok = false; break; }
            hdr_sent = true;
        } else {
            if (!send_full(sock_fd, buffer, (size_t)count)) { ok = false; break; }
        }
        rem -= count;
    }
    if (ok && !hdr_sent) {
        // File shrank to 0 bytes between fstat() and the first read().
        ok = send_full(sock_fd, header, header_len);
    }
    free(buffer);
    return ok;
}

static const char kSecurityHeadersFmt[] =
    "HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %zu\r\n"
    "X-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\n"
    "Content-Security-Policy: default-src 'self'; script-src 'self' 'unsafe-inline' 'wasm-unsafe-eval'; "
    "style-src 'self' 'unsafe-inline'; font-src 'self' data:; connect-src 'self' ws: wss: stun: turn: turns:; "
    "img-src 'self' data: blob: https:; media-src 'self' blob:; frame-ancestors 'none'; "
    "base-uri 'none'; form-action 'self'\r\n"
    "Connection: close\r\n\r\n";

static int hex_nibble(unsigned char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static bool decode_query_value(const char *source, size_t source_len, char *out, size_t out_cap) {
    if (!out_cap) return false;
    size_t oi = 0;
    for (size_t i = 0; i < source_len; i++) {
        unsigned char value = (unsigned char)source[i];
        if (value == '%') {
            if (i + 2 >= source_len) return false;
            int hi = hex_nibble((unsigned char)source[i + 1]);
            int lo = hex_nibble((unsigned char)source[i + 2]);
            if (hi < 0 || lo < 0) return false;
            int decoded = (hi << 4) | lo;
            if (decoded <= 0 || decoded > 255) return false;
            value = (unsigned char)decoded;
            i += 2;
        }
        if (oi + 1 >= out_cap) return false;
        out[oi++] = (char)value;
    }
    out[oi] = 0;
    return oi > 0;
}

enum class PullPathStatus {
    Ok,
    Missing,
    Invalid,
};

static PullPathStatus extract_pull_path(const char *request, const char *route_prefix,
                                        size_t route_prefix_len, char *out, size_t out_cap) {
    if (strncmp(request, route_prefix, route_prefix_len) != 0) return PullPathStatus::Missing;
    const char sep = request[route_prefix_len];
    if (sep == ' ') return PullPathStatus::Missing;
    if (sep != '?') return PullPathStatus::Missing;
    const char *query = request + route_prefix_len + 1;
    const char *target_end = strchr(query, ' ');
    if (!target_end) return PullPathStatus::Invalid;
    while (query < target_end) {
        const char *pair_end = (const char *)memchr(query, '&', (size_t)(target_end - query));
        if (!pair_end) pair_end = target_end;
        static const char key[] = "path=";
        if ((size_t)(pair_end - query) >= sizeof(key) - 1 &&
            memcmp(query, key, sizeof(key) - 1) == 0) {
            return decode_query_value(query + sizeof(key) - 1,
                                      (size_t)(pair_end - query - (sizeof(key) - 1)),
                                      out, out_cap)
                ? PullPathStatus::Ok
                : PullPathStatus::Invalid;
        }
        query = pair_end + (pair_end < target_end ? 1 : 0);
    }
    return PullPathStatus::Missing;
}

static void download_name(const char *path, char *out, size_t out_cap) {
    const char *base = strrchr(path, '/');
    base = base ? base + 1 : path;
    size_t oi = 0;
    for (; *base && oi + 1 < out_cap; base++) {
        unsigned char c = (unsigned char)*base;
        out[oi++] = ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                     (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-') ? (char)c : '_';
    }
    if (!oi && out_cap >= 9) { memcpy(out, "download", 8); oi = 8; }
    out[oi] = 0;
}

static constexpr off_t kLegacyPullMaxBytes = (off_t)(64 << 20);

static void stream_file_download(int fd, const char *request, bool legacy_pull) {
    char path[1024];
    const char *prefix = legacy_pull ? "GET /v1/pull" : "GET /v1/pull_stream";
    const size_t prefix_len = legacy_pull ? 12 : 19;
    const PullPathStatus ps = extract_pull_path(request, prefix, prefix_len, path, sizeof(path));
    if (ps != PullPathStatus::Ok) {
        const char *err = (legacy_pull && ps == PullPathStatus::Missing)
            ? "{\"error\":\"path required\"}"
            : "{\"error\":\"invalid path\"}";
        send_text(fd, "400 Bad Request", "application/json", err);
        return;
    }

    int file_fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    if (file_fd < 0) {
        if (legacy_pull) {
            const int err = errno;
            struct stat st = {};
            if (err == EACCES && stat(path, &st) == 0 && S_ISDIR(st.st_mode)) {
                send_text(fd, "400 Bad Request", "application/json", "{\"error\":\"is a directory\"}");
            } else if (err == ENOENT || err == ENOTDIR || err == ELOOP || err == ENAMETOOLONG) {
                send_text(fd, "404 Not Found", "application/json", "{\"error\":\"not found\"}");
            } else {
                send_text(fd, "500 Internal Server Error", "application/json", "{\"error\":\"cannot open\"}");
            }
        } else {
            send_text(fd, errno == ENOENT ? "404 Not Found" : "403 Forbidden",
                      "application/json", "{\"error\":\"cannot open\"}");
        }
        return;
    }
    struct stat st;
    if (fstat(file_fd, &st) != 0) {
        close(file_fd);
        if (legacy_pull) {
            send_text(fd, "500 Internal Server Error", "application/json", "{\"error\":\"cannot open\"}");
        } else {
            send_text(fd, "400 Bad Request", "application/json", "{\"error\":\"not a regular file\"}");
        }
        return;
    }
    if (legacy_pull && S_ISDIR(st.st_mode)) {
        close(file_fd);
        send_text(fd, "400 Bad Request", "application/json", "{\"error\":\"is a directory\"}");
        return;
    }
    if (!S_ISREG(st.st_mode) || st.st_size < 0) {
        close(file_fd);
        send_text(fd, "400 Bad Request", "application/json", "{\"error\":\"not a regular file\"}");
        return;
    }
    if (legacy_pull && st.st_size > kLegacyPullMaxBytes) {
        close(file_fd);
        send_text(fd, "400 Bad Request", "application/json", "{\"error\":\"too large (>64MB)\"}");
        return;
    }

    struct timeval timeout = { 30, 0 };
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));

    char header[896];
    int header_len = 0;
    if (legacy_pull) {
        header_len = snprintf(header, sizeof(header), kSecurityHeadersFmt,
                              "200 OK", "application/octet-stream", (size_t)st.st_size);
    } else {
        char name[192];
        download_name(path, name, sizeof(name));
        header_len = snprintf(header, sizeof(header),
            "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\n"
            "Content-Disposition: attachment; filename=\"%s\"\r\n"
            "Content-Length: %lld\r\nCache-Control: no-store\r\n"
            "X-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\n"
            "Connection: close\r\n\r\n", name, (long long)st.st_size);
    }
    if (header_len > 0 && header_len < (int)sizeof(header)) {
        (void)stream_file_with_header(fd, file_fd, st.st_size, header, (size_t)header_len);
    }
    close(file_fd);
}

static const char *ctype_for_path(const char *path) {
    const char *dot = strrchr(path, '.');
    if (!dot) return "application/octet-stream";
    if (!strcmp(dot, ".js")) return "application/javascript; charset=utf-8";
    if (!strcmp(dot, ".css")) return "text/css; charset=utf-8";
    if (!strcmp(dot, ".html")) return "text/html; charset=utf-8";
    return "application/octet-stream";
}

// Send one access unit as a single HTTP chunk: "<hex>\r\n" + appframe + "\r\n".
static void put_be64(uint8_t *p, uint64_t v) {
    p[0] = (v >> 56) & 0xff; p[1] = (v >> 48) & 0xff;
    p[2] = (v >> 40) & 0xff; p[3] = (v >> 32) & 0xff;
    p[4] = (v >> 24) & 0xff; p[5] = (v >> 16) & 0xff;
    p[6] = (v >> 8) & 0xff;  p[7] = v & 0xff;
}

static void put_be32(uint8_t *p, uint32_t v) {
    p[0] = (v >> 24) & 0xff; p[1] = (v >> 16) & 0xff;
    p[2] = (v >> 8) & 0xff;  p[3] = v & 0xff;
}

static int format_chunk_hex(char hdr[32], size_t val) {
    static const char kHex[] = "0123456789abcdef";
    char rev[20];
    int n = 0;
    do {
        rev[n++] = kHex[val & 0xf];
        val >>= 4;
    } while (val);
    for (int i = 0; i < n; i++) hdr[i] = rev[n - 1 - i];
    hdr[n++] = '\r';
    hdr[n++] = '\n';
    return n;
}

// Build one HTTP chunk ("<hex>\r\n" + appframe + "\r\n") into a refcounted buffer.
static rctl_chunk *build_frame_chunk(uint8_t type, const uint8_t *data, size_t len) {
    if (len > UINT32_MAX || len > SIZE_MAX - 64) return NULL;
    char hdr[32];
    size_t af_len = 5 + len;
    int hl = format_chunk_hex(hdr, af_len);
    size_t total = (size_t)hl + af_len + 2;
    rctl_chunk *c = (rctl_chunk *)malloc(sizeof(rctl_chunk) + total);
    if (!c) return NULL;
    c->refs = 1;
    c->len = total;
    uint8_t *b = c->data;
    memcpy(b, hdr, (size_t)hl);
    uint8_t *af = b + hl;
    af[0] = type;
    af[1] = (len >> 24) & 0xff; af[2] = (len >> 16) & 0xff;
    af[3] = (len >> 8) & 0xff;  af[4] = len & 0xff;
    if (len) memcpy(af + 5, data, len);
    b[total - 2] = '\r'; b[total - 1] = '\n';
    return c;
}

static rctl_chunk *build_video_chunk(uint8_t type, uint64_t pts_us, const uint8_t *data, size_t len) {
    if (len > UINT32_MAX - 8 || len > SIZE_MAX - 64) return NULL;
    char hdr[32];
    size_t af_len = 5 + 8 + len;
    int hl = format_chunk_hex(hdr, af_len);
    size_t total = (size_t)hl + af_len + 2;
    rctl_chunk *c = (rctl_chunk *)malloc(sizeof(rctl_chunk) + total);
    if (!c) return NULL;
    c->refs = 1;
    c->len = total;
    uint8_t *b = c->data;
    memcpy(b, hdr, (size_t)hl);
    uint8_t *af = b + hl;
    af[0] = type;
    size_t payload_len = 8 + len;
    af[1] = (payload_len >> 24) & 0xff; af[2] = (payload_len >> 16) & 0xff;
    af[3] = (payload_len >> 8) & 0xff;  af[4] = payload_len & 0xff;
    put_be64(af + 5, pts_us);
    if (len) memcpy(af + 13, data, len);
    b[total - 2] = '\r'; b[total - 1] = '\n';
    return c;
}

static rctl_chunk *build_pcm_chunk(const int16_t *samples, uint16_t frames,
                                   uint8_t channels, uint32_t sample_rate, uint64_t pts_us) {
    size_t sample_count = (size_t)frames * (size_t)channels;
    size_t pcm_len = sample_count * 2;
    size_t payload_len = 16 + pcm_len;
    char hdr[32];
    size_t af_len = 5 + payload_len;
    int hl = format_chunk_hex(hdr, af_len);
    size_t total = (size_t)hl + af_len + 2;
    rctl_chunk *c = (rctl_chunk *)malloc(sizeof(rctl_chunk) + total);
    if (!c) return NULL;
    c->refs = 1;
    c->len = total;
    uint8_t *b = c->data;
    memcpy(b, hdr, (size_t)hl);
    uint8_t *af = b + hl;
    af[0] = 4;
    af[1] = (payload_len >> 24) & 0xff; af[2] = (payload_len >> 16) & 0xff;
    af[3] = (payload_len >> 8) & 0xff;  af[4] = payload_len & 0xff;
    uint8_t *p = af + 5;
    put_be64(p, pts_us);
    put_be32(p + 8, sample_rate);
    p[12] = channels;
    p[13] = 2;
    p[14] = (frames >> 8) & 0xff;
    p[15] = frames & 0xff;
#if __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
    memcpy(p + 16, samples, pcm_len);
#else
    for (size_t i = 0; i < sample_count; i++) {
        uint16_t u = (uint16_t)samples[i];
        p[16 + i * 2] = (uint8_t)(u & 0xff);
        p[16 + i * 2 + 1] = (uint8_t)(u >> 8);
    }
#endif
    b[total - 2] = '\r'; b[total - 1] = '\n';
    return c;
}

static void sub_set_nonblock(int fd) {
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0) fcntl(fd, F_SETFL, fl | O_NONBLOCK);
}

// Free every queued frame and reset the queue (caller holds sub->lock).
static void sub_clear_locked(rctl_sub *sub) {
    for (int i = 0; i < sub->count; i++) {
        chunk_release(sub->q[(sub->head + i) % RCTL_SUB_QUEUE_MAX].chunk);
    }
    sub->head = sub->count = 0;
    sub->cur_off = 0;
}

// Drop queued video frames after backpressure, keeping control/audio so the
// stream resyncs cleanly at the next keyframe instead of showing a gap.
static void sub_drop_video_locked(rctl_sub *sub) {
    rctl_frame keep[RCTL_SUB_QUEUE_MAX];
    int kn = 0;
    bool head_kept = false;
    for (int i = 0; i < sub->count; i++) {
        rctl_frame f = sub->q[(sub->head + i) % RCTL_SUB_QUEUE_MAX];
        if (f.is_video) { chunk_release(f.chunk); continue; }
        if (i == 0) head_kept = true;     // the partially-sent head survived
        keep[kn++] = f;
    }
    if (!head_kept) sub->cur_off = 0;     // head dropped; restart at next frame
    for (int i = 0; i < kn; i++) sub->q[i] = keep[i];
    sub->head = 0;
    sub->count = kn;
}

// Enqueue a refcounted chunk (transfers one reference from caller), applying
// drop-to-latest on overflow. Caller holds sub->lock.
static void sub_enqueue_locked(rctl_sub *sub, rctl_chunk *chunk, bool is_video, bool is_key) {
    if (!chunk) return;
    if (is_video && !is_key && sub->needs_keyframe) { chunk_release(chunk); return; }
    if (sub->count >= RCTL_SUB_QUEUE_MAX) {
        sub_drop_video_locked(sub);
        sub->needs_keyframe = true;
        sub->lagging = true;
        if (is_video && !is_key) { chunk_release(chunk); return; }
        if (sub->count >= RCTL_SUB_QUEUE_MAX) { // still full (control only): drop oldest
            chunk_release(sub->q[sub->head].chunk);
            sub->head = (sub->head + 1) % RCTL_SUB_QUEUE_MAX;
            sub->count--;
            sub->cur_off = 0;
        }
    }
    rctl_frame *slot = &sub->q[(sub->head + sub->count) % RCTL_SUB_QUEUE_MAX];
    slot->chunk = chunk; slot->is_video = is_video; slot->is_key = is_key;
    sub->count++;
    if (is_video && is_key) sub->needs_keyframe = false;
}

// Flush as much of the queue as the non-blocking socket accepts using writev().
// Returns false if the socket errored (subscriber is dead). Caller holds sub->lock.
static bool sub_flush_locked(rctl_sub *sub) {
    while (sub->count > 0) {
        struct iovec iov[RCTL_SUB_QUEUE_MAX];
        int iovcnt = sub->count;
        for (int i = 0; i < iovcnt; i++) {
            rctl_frame *f = &sub->q[(sub->head + i) % RCTL_SUB_QUEUE_MAX];
            size_t off = (i == 0) ? sub->cur_off : 0;
            iov[i].iov_base = f->chunk->data + off;
            iov[i].iov_len = f->chunk->len - off;
        }
        ssize_t w = writev(sub->fd, iov, iovcnt);
        if (w > 0) {
            size_t rem = (size_t)w;
            while (sub->count > 0 && rem > 0) {
                rctl_frame *f = &sub->q[sub->head];
                size_t avail = f->chunk->len - sub->cur_off;
                if (rem >= avail) {
                    rem -= avail;
                    chunk_release(f->chunk);
                    sub->head = (sub->head + 1) % RCTL_SUB_QUEUE_MAX;
                    sub->count--;
                    sub->cur_off = 0;
                } else {
                    sub->cur_off += rem;
                    rem = 0;
                }
            }
            continue;
        }
        if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return true;
        if (w < 0 && errno == EINTR) continue;
        return false; // EPIPE / ECONNRESET / etc — dead
    }
    return true;
}

// Close and reset a subscriber slot (caller holds sub->lock).
static void sub_close_locked(rctl_sub *sub) {
    if (sub->fd >= 0) close(sub->fd);
    sub_clear_locked(sub);
    sub->fd = -1;
    __atomic_store_n(&sub->has_fd, 0, __ATOMIC_RELEASE);
    sub->needs_keyframe = false;
    sub->lagging = false;
}

static void sync_session_state(rctl_http_server *s) {
    pthread_mutex_lock(&s->session_cb_mtx);
    bool fire = false, active = false;
    rctl_session_cb scb = NULL;
    void *sctx = NULL;
    pthread_mutex_lock(&s->mtx);
    bool now_active = (__atomic_load_n(&s->active_subs, __ATOMIC_ACQUIRE) > 0);
    if (now_active != s->was_active) {
        s->was_active = now_active;
        active = now_active;
        scb = s->session_cb;
        sctx = s->session_ctx;
        fire = (scb != NULL);
    }
    pthread_mutex_unlock(&s->mtx);
    if (fire) scb(sctx, active);
    pthread_mutex_unlock(&s->session_cb_mtx);
}

// Phase 1 of fanout (in-memory only, ZERO syscalls/blocking I/O): caller holds
// s->mtx; strict lock order is s->mtx -> sub->lock. Serializing enqueue with
// GET /stream registration guarantees a new viewer never misses deltas,
// orientation changes, or resets after its initial keyframe snapshot.
static uint32_t broadcast_enqueue_locked(rctl_http_server *s, rctl_chunk *chunk,
                                         bool is_video, bool is_key) {
    if (!chunk) return 0;
    uint32_t mask = 0;
    for (int i = 0; i < RCTL_MAX_CLIENTS; i++) {
        if (!s->sub_claimed[i]) continue;
        rctl_sub *sub = &s->subs[i];
        if (!__atomic_load_n(&sub->has_fd, __ATOMIC_ACQUIRE)) continue;
        pthread_mutex_lock(&sub->lock);
        if (sub->fd >= 0) {
            sub_enqueue_locked(sub, chunk_retain(chunk), is_video, is_key);
            mask |= (1u << i);
        }
        pthread_mutex_unlock(&sub->lock);
    }
    return mask;
}

// Phase 2 of fanout (outside s->mtx): non-blocking per-subscriber writev flush
// so a slow subscriber never stalls fast subscribers or REST handlers.
// Consumes the caller's ref on `chunk`.
static void broadcast_flush_and_release(rctl_http_server *s, rctl_chunk *chunk, uint32_t mask) {
    chunk_release(chunk);
    if (!mask) return;
    uint32_t closed_mask = 0;
    for (int i = 0; i < RCTL_MAX_CLIENTS; i++) {
        if (!(mask & (1u << i))) continue;
        rctl_sub *sub = &s->subs[i];
        pthread_mutex_lock(&sub->lock);
        if (sub->fd >= 0 && !sub_flush_locked(sub)) {
            sub_close_locked(sub);
            __atomic_sub_fetch(&s->active_subs, 1, __ATOMIC_RELEASE);
            closed_mask |= (1u << i);
        }
        pthread_mutex_unlock(&sub->lock);
    }
    if (closed_mask) {
        pthread_mutex_lock(&s->mtx);
        for (int i = 0; i < RCTL_MAX_CLIENTS; i++) {
            if (closed_mask & (1u << i)) s->sub_claimed[i] = false;
        }
        pthread_mutex_unlock(&s->mtx);
        sync_session_state(s);
    }
}

static void broadcast_chunk(rctl_http_server *s, rctl_chunk *chunk, bool is_video, bool is_key) {
    if (!chunk) return;
    pthread_mutex_lock(&s->mtx);
    uint32_t mask = broadcast_enqueue_locked(s, chunk, is_video, is_key);
    pthread_mutex_unlock(&s->mtx);
    broadcast_flush_and_release(s, chunk, mask);
}

static void *audio_test_loop(void *arg) {
    rctl_http_server *s = (rctl_http_server *)arg;
    int16_t samples[RCTL_AUDIO_TEST_FRAMES];
    while (__atomic_load_n(&s->running, __ATOMIC_ACQUIRE)) {
        bool on = false;
        int hz = 440;
        uint64_t pts_us = 0;
        double phase = 0;
        pthread_mutex_lock(&s->mtx);
        while (__atomic_load_n(&s->running, __ATOMIC_ACQUIRE) && !s->audio_test_on) {
            pthread_cond_wait(&s->audio_cond, &s->mtx);
        }
        if (__atomic_load_n(&s->running, __ATOMIC_ACQUIRE) &&
            s->audio_test_on && __atomic_load_n(&s->active_subs, __ATOMIC_ACQUIRE) > 0) {
            on = true;
            hz = s->audio_test_hz;
            pts_us = s->audio_test_pts_us;
            phase = s->audio_test_phase;
        }
        pthread_mutex_unlock(&s->mtx);

        if (!__atomic_load_n(&s->running, __ATOMIC_ACQUIRE)) break;
        if (on) {
            double inc = (double)hz / (double)RCTL_AUDIO_TEST_RATE;
            for (int i = 0; i < RCTL_AUDIO_TEST_FRAMES; i++) {
                samples[i] = (int16_t)(sin(phase * 2.0 * M_PI) * 4200.0);
                phase += inc;
                if (phase >= 1.0) phase -= 1.0;
            }
            pthread_mutex_lock(&s->mtx);
            if (s->audio_test_on) {
                s->audio_test_phase = phase;
                s->audio_test_pts_us = pts_us + 20000;
            }
            pthread_mutex_unlock(&s->mtx);
            rctl_http_push_pcm_s16le(s, samples, RCTL_AUDIO_TEST_FRAMES, 1,
                                     RCTL_AUDIO_TEST_RATE, pts_us);
        }
        usleep(20000);
    }
    return NULL;
}

static void send_data(int fd, const char *status, const char *ctype,
                      const void *body, size_t len) {
    // Ship the same security headers the relay sets on the control page, so the
    // device-served (LAN) page isn't a weaker origin. Use writev to send header
    // and body in a single syscall.
    char hdr[640];
    int n = snprintf(hdr, sizeof(hdr), kSecurityHeadersFmt, status, ctype, len);
    if (n < 0 || n >= (int)sizeof(hdr)) return;
    if (len == 0) {
        (void)send_full(fd, hdr, (size_t)n);
        return;
    }
    struct iovec iov[2] = {
        { hdr, (size_t)n },
        { (void *)body, len },
    };
    (void)writev_full(fd, iov, 2);
}

static void send_text(int fd, const char *status, const char *ctype, const char *body) {
    send_data(fd, status, ctype, body, strlen(body));
}

static void log_control_client_unavailable(rctl_http_server *s) {
    time_t now = time(NULL);
    bool should_log = false;
    pthread_mutex_lock(&s->mtx);
    if (s->control_client_log_at == 0 || now < s->control_client_log_at ||
        now - s->control_client_log_at >= 60) {
        s->control_client_log_at = now;
        should_log = true;
    }
    pthread_mutex_unlock(&s->mtx);
    if (should_log) {
        fprintf(stderr, "[http] control client unavailable: required file "
                        "%s is missing, empty, or unreadable\n", RCTL_WEB_CLIENT);
    }
}

static void route_request(rctl_http_server *s, int fd, char *req, ssize_t n, char *hdr_end);

// Total buffered POST body bytes across all connection threads. rctld runs
// under a 128 MB jetsam limit (kRctldMemoryLimitMB); /v1/pull and
// /v1/pull_stream stream in bounded 256 KiB chunks, while buffered uploads
// share 32 MiB so WebRTC and media workers keep headroom.
static long g_body_buffered;
#define RCTL_MAX_BODY_BUFFERED (32 << 20)
#define RCTL_MAX_HEADER_BYTES (16 * 1024)

static void handle_client(rctl_http_server *s, int fd, char *req) {
    struct timeval tv = { 1, 0 };
    if (setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv)) != 0) {
        close(fd);
        return;
    }
    const double deadline = monotonic_seconds() + 10;
    ssize_t n = 0;
    char *hdr_end = NULL;
    bool complete = false;
    while (n < (ssize_t)RCTL_MAX_HEADER_BYTES) {
        if (monotonic_seconds() > deadline) break;
        ssize_t k = recv(fd, req + n, RCTL_MAX_HEADER_BYTES - (size_t)n, 0);
        if (k < 0 && errno == EINTR) continue;
        if (k < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            if (monotonic_seconds() > deadline) break;
            continue;
        }
        if (k <= 0) break;
        ssize_t prev_n = n;
        n += k;
        req[n] = 0;
        // Incremental scan with memmem so embedded NUL bytes cannot hide headers
        // across recv() chunks, then reject any NUL inside the header block.
        ssize_t scan_from = prev_n >= 3 ? prev_n - 3 : 0;
        hdr_end = (char *)memmem(req + scan_from, (size_t)(n - scan_from), "\r\n\r\n", 4);
        if (hdr_end) {
            if (memchr(req, '\0', (size_t)(hdr_end - req)) != NULL) {
                send_text(fd, "400 Bad Request", "text/plain", "invalid request");
                close(fd);
                return;
            }
            complete = true;
            break;
        }
        if (memchr(req + prev_n, '\0', (size_t)k) != NULL) {
            send_text(fd, "400 Bad Request", "text/plain", "invalid request");
            close(fd);
            return;
        }
    }
    if (!complete || monotonic_seconds() > deadline) {
        if (!complete && n >= (ssize_t)RCTL_MAX_HEADER_BYTES)
            send_text(fd, "431 Request Header Fields Too Large", "text/plain", "headers too large");
        close(fd);
        return;
    }
    hdr_end[2] = 0;
    hdr_end[3] = 0;
    // Clear the 1s header receive timeout only for long-lived upgraded sessions
    // (/ws/term, /ws/signal); short-lived HTTP handlers keep it (which also
    // saves an extra setsockopt syscall on every request and on POST body reads).
    if (strncmp(req, "GET /ws/term", 12) == 0 || strncmp(req, "GET /ws/signal", 14) == 0) {
        memset(&tv, 0, sizeof(tv));
        if (setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv)) != 0) {
            close(fd);
            return;
        }
    }
    route_request(s, fd, req, n, hdr_end);
}

static void route_request(rctl_http_server *s, int fd, char *req, ssize_t n, char *hdr_end) {
    if (strncmp(req, "GET /v1/pull_stream?", 20) == 0) {
        stream_file_download(fd, req, false);
        close(fd);
    } else if (strncmp(req, "GET /v1/pull?", 13) == 0 || strncmp(req, "GET /v1/pull ", 13) == 0) {
        stream_file_download(fd, req, true);
        close(fd);
    } else if ((strncmp(req, "GET /ws/term", 12) == 0 || strncmp(req, "GET /ws/signal", 14) == 0) &&
               !rctl_http_ws_origin_allowed(req, hdr_end)) {
        send_text(fd, "403 Forbidden", "text/plain", "origin rejected");
        close(fd);
    } else if (strncmp(req, "GET /ws/term", 12) == 0) {
        rctl_term_handle_ws(fd, req);
    } else if (strncmp(req, "GET /ws/signal", 14) == 0) {
        rctl_signal_handle_ws(fd, req);
    } else if (strncmp(req, "GET /stream", 11) == 0) {
        // No CORS header: the control page reads /stream from its own origin,
        // and other sites must not read the screen through a visitor's browser.
        static const char h[] =
            "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\n"
            "Transfer-Encoding: chunked\r\nCache-Control: no-cache\r\n"
            "Connection: close\r\n\r\n";
        if (!send_full(fd, h, sizeof(h) - 1)) { close(fd); return; }
        sub_set_nonblock(fd);

        int slot = -1;
        uint64_t my_gen = 0;
        pthread_mutex_lock(&s->mtx);
        for (int i = 0; i < RCTL_MAX_CLIENTS; i++) {
            if (!s->sub_claimed[i]) {
                s->sub_claimed[i] = true;
                slot = i;
                break;
            }
        }
        if (slot >= 0) {
            rctl_chunk *kf_chunk = (s->keyframe && s->keyframe_len > 0)
                ? build_video_chunk(1, s->keyframe_pts_us, s->keyframe, s->keyframe_len)
                : NULL;
            uint8_t orient_byte = (uint8_t)s->orientation;
            rctl_chunk *orient_chunk = build_frame_chunk(2, &orient_byte, 1);

            // Register and seed initial state atomically under s->mtx -> sub->lock
            // (no socket I/O under locks) so subsequent deltas/orientation/resets
            // are strictly ordered after the initial snapshot.
            rctl_sub *sub = &s->subs[slot];
            pthread_mutex_lock(&sub->lock);
            sub->fd = fd;
            my_gen = ++sub->gen;
            sub->head = sub->count = 0;
            sub->cur_off = 0;
            sub->needs_keyframe = false;
            sub->lagging = false;
            if (kf_chunk) sub_enqueue_locked(sub, kf_chunk, true, true);
            if (orient_chunk) sub_enqueue_locked(sub, orient_chunk, false, false);
            __atomic_store_n(&sub->has_fd, 1, __ATOMIC_RELEASE);
            __atomic_add_fetch(&s->active_subs, 1, __ATOMIC_RELEASE);
            pthread_mutex_unlock(&sub->lock);
        }
        pthread_mutex_unlock(&s->mtx);

        if (slot < 0) {
            close(fd);
            return;
        }

        // Non-blocking flush of initial chunks outside s->mtx.
        bool dead = false;
        rctl_sub *sub = &s->subs[slot];
        pthread_mutex_lock(&sub->lock);
        if (sub->fd == fd && sub->gen == my_gen && !sub_flush_locked(sub)) {
            sub_close_locked(sub);
            __atomic_sub_fetch(&s->active_subs, 1, __ATOMIC_RELEASE);
            dead = true;
        }
        pthread_mutex_unlock(&sub->lock);
        if (dead) {
            pthread_mutex_lock(&s->mtx);
            s->sub_claimed[slot] = false;
            pthread_mutex_unlock(&s->mtx);
        }
        sync_session_state(s);
        // keep fd open for streaming (pushed from rctl_http_push_au)
    } else if (strncmp(req, "GET /input", 10) == 0) {
        int phase = 0, id = 0; double x = 0, y = 0;
        char *p;
        if ((p = strstr(req, "phase="))) phase = atoi(p + 6);
        if ((p = strstr(req, "id=")))    id    = atoi(p + 3);
        if ((p = strstr(req, "x=")))     x     = atof(p + 2);
        if ((p = strstr(req, "y=")))     y     = atof(p + 2);
        pthread_mutex_lock(&s->mtx);
        rctl_input_cb cb = s->input_cb; void *cx = s->input_ctx;
        pthread_mutex_unlock(&s->mtx);
        if (cb) cb(cx, phase, id, x, y);
        send_text(fd, "200 OK", "text/plain", "ok");
        close(fd);
    } else if (strncmp(req, "GET /key", 8) == 0) {
        int page = 0x07, usage = 0, down = 0;
        char *p;
        if ((p = strstr(req, "p="))) page  = atoi(p + 2);
        if ((p = strstr(req, "u="))) usage = atoi(p + 2);
        if ((p = strstr(req, "d="))) down  = atoi(p + 2);
        pthread_mutex_lock(&s->mtx);
        rctl_key_cb cb = s->key_cb; void *cx = s->key_ctx;
        pthread_mutex_unlock(&s->mtx);
        if (cb) cb(cx, page, usage, down);
        send_text(fd, "200 OK", "text/plain", "ok");
        close(fd);
    } else if (strncmp(req, "GET /config", 11) == 0) {
        int fps = 30, br = 20000000; double sc = 1.0;
        char *p;
        if ((p = strstr(req, "fps=")))     fps = atoi(p + 4);
        if ((p = strstr(req, "scale=")))   sc  = atof(p + 6);
        if ((p = strstr(req, "bitrate="))) br  = atoi(p + 8);
        pthread_mutex_lock(&s->mtx);
        rctl_reconfigure_cb cb = s->recfg; void *cx = s->recfg_ctx;
        pthread_mutex_unlock(&s->mtx);
        fprintf(stderr, "[http] /config fps=%d scale=%.2f bitrate=%d\n", fps, sc, br);
        if (cb) cb(cx, fps, sc, br);
        send_text(fd, "200 OK", "text/plain", "ok");
        close(fd);
    } else if (strncmp(req, "GET /audio_test", 15) == 0) {
        bool on = strstr(req, "on=1") != NULL;
        int hz = 440;
        char *p;
        if ((p = strstr(req, "hz="))) hz = atoi(p + 3);
        if (hz < 80) hz = 80;
        if (hz > 2000) hz = 2000;
        pthread_mutex_lock(&s->mtx);
        s->audio_test_on = on;
        s->audio_test_hz = hz;
        if (on) {
            s->audio_test_pts_us = 0;
            s->audio_test_phase = 0;
            if (!s->audio_thread_started && __atomic_load_n(&s->running, __ATOMIC_ACQUIRE)) {
                s->audio_thread_started = pthread_create(&s->audio_thread, NULL, audio_test_loop, s) == 0;
            }
            pthread_cond_signal(&s->audio_cond);
        }
        pthread_mutex_unlock(&s->mtx);
        send_text(fd, "200 OK", "text/plain", on ? "on" : "off");
        close(fd);
    } else if (strncmp(req, "GET /orient", 11) == 0) {
        char body[16];
        int orient = __atomic_load_n(&s->orientation, __ATOMIC_ACQUIRE);
        snprintf(body, sizeof(body), "%d", orient);
        send_text(fd, "200 OK", "text/plain", body);
        close(fd);
    } else if (strncmp(req, "GET /v1/", 8) == 0 || strncmp(req, "POST /v1/", 9) == 0) {
        bool isPost = (req[0] == 'P');
        const char *method = isPost ? "POST" : "GET";
        const char *target = req + (isPost ? 5 : 4);
        char tbuf[1024]; size_t ti = 0;
        while (target[ti] && target[ti] != ' ' && ti < sizeof(tbuf) - 1) { tbuf[ti] = target[ti]; ti++; }
        tbuf[ti] = 0;
        char *path = tbuf, *query = strchr(tbuf, '?');
        if (query) { *query = 0; query++; } else query = (char *)"";

        char *bodybuf = NULL; const char *body = ""; int body_len = 0;
        long body_charge = 0;
        char content_type[96] = {0};

        if (isPost && hdr_end) {
            // Single-pass RFC 9112 field syntax validation + framing header extraction.
            rctl_http_post_headers ph;
            if (!rctl_http_parse_post_headers(req, hdr_end, &ph)) {
                send_text(fd, "400 Bad Request", "text/plain", "malformed header field");
                close(fd);
                return;
            }
            if (ph.content_type) {
                size_t ci = 0;
                while (ci < ph.content_type_len && ph.content_type[ci] != ';' && ci < sizeof(content_type) - 1) {
                    content_type[ci] = ph.content_type[ci];
                    ci++;
                }
                content_type[ci] = 0;
            }
            if (ph.transfer_encoding_count > 0) {
                send_text(fd, "400 Bad Request", "text/plain", "transfer-encoding unsupported");
                close(fd);
                return;
            }
            if (ph.content_length_count > 1) {
                send_text(fd, "400 Bad Request", "text/plain", "duplicate content-length");
                close(fd);
                return;
            }
            long clen_l = 0;
            if (ph.content_length_count == 1) {
                const char *cl = ph.content_length;
                char *endp = NULL;
                errno = 0;
                if (!cl || cl[0] < '0' || cl[0] > '9') {
                    send_text(fd, "400 Bad Request", "text/plain", "invalid content-length");
                    close(fd);
                    return;
                }
                clen_l = strtol(cl, &endp, 10);
                if (errno == ERANGE || endp == cl || clen_l < 0) {
                    send_text(fd, "400 Bad Request", "text/plain", "invalid content-length");
                    close(fd);
                    return;
                }
                while (*endp == ' ' || *endp == '\t') endp++;
                if (endp[0] != '\r' || endp[1] != '\n') {
                    send_text(fd, "400 Bad Request", "text/plain", "invalid content-length");
                    close(fd);
                    return;
                }
                if (clen_l > RCTL_MAX_BODY_BUFFERED) {
                    send_text(fd, "413 Payload Too Large", "text/plain", "body too large");
                    close(fd);
                    return;
                }
            }
            int clen = (int)clen_l;
            if (clen > 0) {
                long buffered = __atomic_add_fetch(&g_body_buffered, clen, __ATOMIC_RELAXED);
                if (buffered > RCTL_MAX_BODY_BUFFERED) {
                    __atomic_sub_fetch(&g_body_buffered, clen, __ATOMIC_RELAXED);
                    send_text(fd, "503 Service Unavailable", "text/plain", "upload budget busy");
                    close(fd);
                    return;
                }
                char *bstart = hdr_end + 4;
                int have = (int)(n - (bstart - req)), got = have > clen ? clen : have;
                bodybuf = (char *)malloc((size_t)clen + 1);
                if (!bodybuf) {
                    __atomic_sub_fetch(&g_body_buffered, clen, __ATOMIC_RELAXED);
                    send_text(fd, "500 Internal Server Error", "text/plain", "out of memory");
                    close(fd);
                    return;
                }
                if (have > 0) memcpy(bodybuf, bstart, (size_t)got);
                if (got < clen) {
                    struct timeval btv = { 1, 0 };
                    if (setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &btv, sizeof(btv)) != 0) {
                        __atomic_sub_fetch(&g_body_buffered, clen, __ATOMIC_RELAXED);
                        free(bodybuf);
                        send_text(fd, "500 Internal Server Error", "text/plain", "unbounded receive");
                        close(fd);
                        return;
                    }
                    const double body_deadline = monotonic_seconds() + 60;
                    while (got < clen) {
                        if (monotonic_seconds() > body_deadline) break;
                        ssize_t k = recv(fd, bodybuf + got, (size_t)(clen - got), 0);
                        if (k < 0 && errno == EINTR) continue;
                        if (k < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
                            if (monotonic_seconds() > body_deadline) break;
                            continue;
                        }
                        if (k <= 0) break;
                        got += (int)k;
                    }
                    memset(&btv, 0, sizeof(btv));
                    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &btv, sizeof(btv));
                    if (got < clen || monotonic_seconds() > body_deadline) {
                        free(bodybuf);
                        __atomic_sub_fetch(&g_body_buffered, clen, __ATOMIC_RELAXED);
                        send_text(fd, "400 Bad Request", "text/plain", "incomplete body");
                        close(fd);
                        return;
                    }
                }
                bodybuf[got] = 0; body = bodybuf; body_len = got;
                body_charge = clen;
            }
        } else {
            const char *ct = rctl_http_header(req, hdr_end, "Content-Type");
            if (ct) {
                size_t ci = 0;
                while (ct[ci] && ct[ci] != '\r' && ct[ci] != ';' && ci < sizeof(content_type) - 1) {
                    content_type[ci] = ct[ci];
                    ci++;
                }
                content_type[ci] = 0;
            }
        }

        pthread_mutex_lock(&s->mtx);
        rctl_rest_cb cb = s->rest_cb; void *cx = s->rest_ctx;
        pthread_mutex_unlock(&s->mtx);
        int status = 200, out_len = 0; const char *out_ctype = NULL;
        char *resp = cb ? cb(cx, method, content_type, path, query, body, body_len,
                             &status, &out_len, &out_ctype) : NULL;
        free(bodybuf);
        if (body_charge) __atomic_sub_fetch(&g_body_buffered, body_charge, __ATOMIC_RELAXED);
        struct timeval stv = { 10, 0 };
        if (setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &stv, sizeof(stv)) != 0) {
            free(resp);
            close(fd);
            return;
        }
        const char *line = status == 202 ? "202 Accepted" :
                           status == 400 ? "400 Bad Request" :
                           status == 403 ? "403 Forbidden" :
                           status == 404 ? "404 Not Found" :
                           status == 405 ? "405 Method Not Allowed" :
                           status == 409 ? "409 Conflict" :
                           status == 415 ? "415 Unsupported Media Type" :
                           status == 502 ? "502 Bad Gateway" :
                           status == 503 ? "503 Service Unavailable" :
                           status == 504 ? "504 Gateway Timeout" :
                           status == 500 ? "500 Internal Server Error" : "200 OK";
        if (out_ctype)
            send_data(fd, line, out_ctype, resp ? resp : "", (size_t)(out_len > 0 ? out_len : 0));
        else
            send_data(fd, line, "application/json", resp ? resp : "{}", resp ? strlen(resp) : 2);
        free(resp);
        memset(&stv, 0, sizeof(stv));
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &stv, sizeof(stv));
        close(fd);
    } else if (strncmp(req, "GET /vendor/", 12) == 0) {
        const char *target = req + 4;
        char rel[256]; size_t ri = 0;
        while (target[ri] && target[ri] != ' ' && ri < sizeof(rel) - 1) { rel[ri] = target[ri]; ri++; }
        rel[ri] = 0;
        if (strstr(rel, "..")) {
            send_text(fd, "400 Bad Request", "text/plain", "bad path");
        } else {
            char path[384];
            snprintf(path, sizeof(path), "/var/mobile/rctl%s", rel);
            size_t len = 0;
            char *body = read_file(path, &len);
            if (body) send_data(fd, "200 OK", ctype_for_path(path), body, len);
            else send_text(fd, "404 Not Found", "text/plain", "not found");
            free(body);
        }
        close(fd);
    } else if (strncmp(req, "GET / ", 6) == 0 || strncmp(req, "GET /index", 10) == 0) {
        int file_fd = open(RCTL_WEB_CLIENT, O_RDONLY | O_CLOEXEC);
        struct stat st = {};
        if (file_fd >= 0 && fstat(file_fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_size > 0) {
            // Stream the single-file control app in bounded 256 KiB chunks so large
            // inlined bundles never spike rctld's 128 MiB jetsam heap.
            char hdr[640];
            int hn = snprintf(hdr, sizeof(hdr), kSecurityHeadersFmt,
                              "200 OK", "text/html; charset=utf-8", (size_t)st.st_size);
            if (hn > 0 && hn < (int)sizeof(hdr)) {
                struct timeval stv = { 30, 0 };
                setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &stv, sizeof(stv));
                (void)stream_file_with_header(fd, file_fd, st.st_size, hdr, (size_t)hn);
            }
            close(file_fd);
        } else {
            if (file_fd >= 0) close(file_fd);
            log_control_client_unavailable(s);
            send_text(fd, "503 Service Unavailable", "text/plain; charset=utf-8",
                      "Control client unavailable\n");
        }
        close(fd);
    } else {
        send_text(fd, "404 Not Found", "text/plain", "not found");
        close(fd);
    }
}

static void release_conn_slot(rctl_http_server *s, bool loopback) {
    if (loopback) __atomic_sub_fetch(&s->live_loopback, 1, __ATOMIC_RELAXED);
    else __atomic_sub_fetch(&s->live_remote, 1, __ATOMIC_RELAXED);
    __atomic_sub_fetch(&s->live_conns, 1, __ATOMIC_RELEASE);
}

static void *worker_main(void *arg) {
    rctl_http_server *s = (rctl_http_server *)arg;
    char *req_buf = (char *)malloc(RCTL_MAX_HEADER_BYTES + 1);
    bool was_busy = false;
    for (;;) {
        rctl_work_item item = { -1, false };
        bool have_item = false;
        pthread_mutex_lock(&s->pool_mtx);
        if (was_busy) {
            s->busy_workers--;
            was_busy = false;
        }
        while (s->work_count == 0 && !s->pool_stopping) {
            s->idle_workers++;
            struct timespec rel = { RCTL_WORKER_IDLE_SECS, 0 };
            int rc = pthread_cond_timedwait_relative_np(&s->pool_cond, &s->pool_mtx, &rel);
            s->idle_workers--;
            if (rc == ETIMEDOUT && s->work_count == 0) break;
        }
        if (s->work_count > 0) {
            item = s->work_q[s->work_head];
            s->work_head = (s->work_head + 1) % RCTL_MAX_CONNS_TOTAL;
            s->work_count--;
            s->busy_workers++;
            was_busy = true;
            have_item = true;
        }
        if (!have_item) {
            s->total_workers--;
            if (s->total_workers == 0) pthread_cond_broadcast(&s->pool_drain_cond);
            pthread_mutex_unlock(&s->pool_mtx);
            break;
        }
        pthread_mutex_unlock(&s->pool_mtx);

        @autoreleasepool {
            if (req_buf) {
                handle_client(s, item.fd, req_buf);
            } else {
                close(item.fd);
            }
        }
        release_conn_slot(s, item.loopback);
    }
    free(req_buf);
    return NULL;
}

static bool dispatch_to_pool(rctl_http_server *s, int fd, bool loopback) {
    pthread_mutex_lock(&s->pool_mtx);
    if (s->pool_stopping || s->work_count >= RCTL_MAX_CONNS_TOTAL) {
        pthread_mutex_unlock(&s->pool_mtx);
        return false;
    }
    int tail = (s->work_head + s->work_count) % RCTL_MAX_CONNS_TOTAL;
    s->work_q[tail].fd = fd;
    s->work_q[tail].loopback = loopback;
    s->work_count++;

    bool need_spawn = (s->total_workers < s->busy_workers + s->work_count) &&
                      (s->total_workers < RCTL_MAX_CONNS_TOTAL);
    if (s->idle_workers > 0) {
        pthread_cond_signal(&s->pool_cond);
    }
    if (need_spawn) {
        s->total_workers++;
        pthread_mutex_unlock(&s->pool_mtx);
        pthread_t t;
        if (pthread_create(&t, NULL, worker_main, s) == 0) {
            pthread_detach(t);
            return true;
        }
        // Thread creation failed: undo worker count and remove the queued item if
        // still unconsumed so it is never stranded behind busy long-lived workers.
        pthread_mutex_lock(&s->pool_mtx);
        s->total_workers--;
        if (s->total_workers == 0) pthread_cond_broadcast(&s->pool_drain_cond);
        bool popped = false;
        if (s->work_count > 0) {
            int last = (s->work_head + s->work_count - 1) % RCTL_MAX_CONNS_TOTAL;
            if (s->work_q[last].fd == fd) {
                s->work_count--;
                popped = true;
            }
        }
        pthread_mutex_unlock(&s->pool_mtx);
        return !popped;
    }
    pthread_mutex_unlock(&s->pool_mtx);
    return true;
}

static void *accept_loop(void *arg) {
    rctl_http_server *s = (rctl_http_server *)arg;
    while (__atomic_load_n(&s->running, __ATOMIC_ACQUIRE)) {
        struct sockaddr_in ca; socklen_t cl = sizeof(ca);
        int fd = accept(s->listen_fd, (struct sockaddr *)&ca, &cl);
        if (fd < 0) {
            if (!__atomic_load_n(&s->running, __ATOMIC_ACQUIRE)) break;
            if (errno == EINTR) continue;
            if (errno == EMFILE || errno == ENFILE) usleep(10000);
            continue;
        }
        set_cloexec(fd);
        int one = 1;
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
#ifdef SO_NOSIGPIPE
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
        const bool loopback = ca.sin_addr.s_addr == htonl(INADDR_LOOPBACK);
        const int live = __atomic_add_fetch(&s->live_conns, 1, __ATOMIC_RELAXED);
        const int peer = loopback
            ? __atomic_add_fetch(&s->live_loopback, 1, __ATOMIC_RELAXED)
            : __atomic_add_fetch(&s->live_remote, 1, __ATOMIC_RELAXED);
        const int peer_cap = s->loopback_only ? RCTL_MAX_CONNS_TOTAL
                                              : RCTL_MAX_CONNS_TOTAL - RCTL_MAX_CONNS;
        if (live > RCTL_MAX_CONNS_TOTAL || peer > (loopback ? peer_cap : RCTL_MAX_CONNS)) {
            release_conn_slot(s, loopback);
            send_text(fd, "503 Service Unavailable", "text/plain", "too many connections");
            close(fd);
            continue;
        }
        if (!dispatch_to_pool(s, fd, loopback)) {
            send_text(fd, "503 Service Unavailable", "text/plain", "thread unavailable");
            release_conn_slot(s, loopback);
            close(fd);
        }
    }
    return NULL;
}

rctl_http_server *rctl_http_start(int port, bool loopback_only) {
    signal(SIGPIPE, SIG_IGN);
    int lfd = socket(AF_INET, SOCK_STREAM, 0);
    if (lfd < 0) { fprintf(stderr, "[http] socket failed\n"); return NULL; }
    set_cloexec(lfd);
    int one = 1;
    setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    struct sockaddr_in addr; memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(loopback_only ? INADDR_LOOPBACK : INADDR_ANY);
    addr.sin_port = htons((uint16_t)port);
    if (bind(lfd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        fprintf(stderr, "[http] bind %d failed: %s\n", port, strerror(errno));
        close(lfd); return NULL;
    }
    if (listen(lfd, 64) < 0) { fprintf(stderr, "[http] listen failed\n"); close(lfd); return NULL; }

    rctl_http_server *s = (rctl_http_server *)calloc(1, sizeof(rctl_http_server));
    if (!s) { close(lfd); return NULL; }
    s->listen_fd = lfd;
    s->port = port;
    __atomic_store_n(&s->running, 1, __ATOMIC_RELEASE);
    __atomic_store_n(&s->orientation, 1, __ATOMIC_RELEASE);
    s->loopback_only = loopback_only;
    s->audio_test_hz = 440;
    pthread_mutex_init(&s->mtx, NULL);
    pthread_mutex_init(&s->session_cb_mtx, NULL);
    pthread_cond_init(&s->audio_cond, NULL);
    pthread_mutex_init(&s->pool_mtx, NULL);
    pthread_cond_init(&s->pool_cond, NULL);
    pthread_cond_init(&s->pool_drain_cond, NULL);
    for (int i = 0; i < RCTL_MAX_CLIENTS; i++) {
        pthread_mutex_init(&s->subs[i].lock, NULL);
        s->subs[i].fd = -1;
    }
    if (pthread_create(&s->thread, NULL, accept_loop, s) != 0) {
        close(lfd);
        for (int i = 0; i < RCTL_MAX_CLIENTS; i++) pthread_mutex_destroy(&s->subs[i].lock);
        pthread_cond_destroy(&s->pool_drain_cond);
        pthread_cond_destroy(&s->pool_cond);
        pthread_mutex_destroy(&s->pool_mtx);
        pthread_cond_destroy(&s->audio_cond);
        pthread_mutex_destroy(&s->session_cb_mtx);
        pthread_mutex_destroy(&s->mtx);
        free(s);
        return NULL;
    }
    fprintf(stderr, "[http] serving on %s:%d\n", loopback_only ? "127.0.0.1" : "0.0.0.0", port);
    return s;
}

void rctl_http_push_au(rctl_http_server *s, const uint8_t *data, size_t len,
                       bool keyframe, uint64_t pts_us) {
    if (!s || !data || len == 0) return;
    if (!keyframe && __atomic_load_n(&s->active_subs, __ATOMIC_ACQUIRE) == 0) return;

    if (keyframe) {
        rctl_chunk *chunk = NULL;
        uint32_t mask = 0;
        pthread_mutex_lock(&s->mtx);
        if (len > s->keyframe_cap) {
            uint8_t *k = (uint8_t *)malloc(len);
            if (k) {
                free(s->keyframe);
                s->keyframe = k;
                s->keyframe_cap = len;
            }
        }
        if (s->keyframe && len <= s->keyframe_cap) {
            memcpy(s->keyframe, data, len);
            s->keyframe_len = len;
            s->keyframe_pts_us = pts_us;
        }
        if (__atomic_load_n(&s->active_subs, __ATOMIC_ACQUIRE) > 0) {
            chunk = build_video_chunk(1, pts_us, data, len);
            if (chunk) mask = broadcast_enqueue_locked(s, chunk, true, true);
        }
        pthread_mutex_unlock(&s->mtx);
        if (chunk) broadcast_flush_and_release(s, chunk, mask);
        return;
    }

    rctl_chunk *chunk = build_video_chunk(0, pts_us, data, len);
    broadcast_chunk(s, chunk, true, false);
}

void rctl_http_push_pcm_s16le(rctl_http_server *s, const int16_t *samples,
                              uint16_t frames, uint8_t channels,
                              uint32_t sample_rate, uint64_t pts_us) {
    if (!s || !samples || frames == 0 || channels == 0 ||
        channels > RCTL_AUDIO_MAX_CHANNELS || frames > RCTL_AUDIO_MAX_FRAMES ||
        sample_rate == 0) return;
    if (__atomic_load_n(&s->active_subs, __ATOMIC_ACQUIRE) == 0) return;

    rctl_chunk *chunk = build_pcm_chunk(samples, frames, channels, sample_rate, pts_us);
    broadcast_chunk(s, chunk, false, false);
}

void rctl_http_set_orientation(rctl_http_server *s, int orientation) {
    if (!s) return;
    uint8_t b = (uint8_t)orientation;
    rctl_chunk *chunk = NULL;
    uint32_t mask = 0;
    pthread_mutex_lock(&s->mtx);
    if (orientation != s->orientation) {
        __atomic_store_n(&s->orientation, orientation, __ATOMIC_RELEASE);
        if (__atomic_load_n(&s->active_subs, __ATOMIC_ACQUIRE) > 0) {
            chunk = build_frame_chunk(2, &b, 1);
            if (chunk) mask = broadcast_enqueue_locked(s, chunk, false, false);
        }
    }
    pthread_mutex_unlock(&s->mtx);
    if (chunk) broadcast_flush_and_release(s, chunk, mask);
}

void rctl_http_signal_reset(rctl_http_server *s) {
    if (!s) return;
    rctl_chunk *chunk = NULL;
    uint32_t mask = 0;
    pthread_mutex_lock(&s->mtx);
    free(s->keyframe);
    s->keyframe = NULL;
    s->keyframe_len = 0;
    s->keyframe_cap = 0;
    if (__atomic_load_n(&s->active_subs, __ATOMIC_ACQUIRE) > 0) {
        chunk = build_frame_chunk(3, NULL, 0);
        if (chunk) mask = broadcast_enqueue_locked(s, chunk, false, false);
    }
    pthread_mutex_unlock(&s->mtx);
    if (chunk) broadcast_flush_and_release(s, chunk, mask);
}

void rctl_http_set_reconfigure(rctl_http_server *s, rctl_reconfigure_cb cb, void *ctx) {
    if (!s) return;
    pthread_mutex_lock(&s->mtx);
    s->recfg = cb; s->recfg_ctx = ctx;
    pthread_mutex_unlock(&s->mtx);
}

void rctl_http_set_input(rctl_http_server *s, rctl_input_cb cb, void *ctx) {
    if (!s) return;
    pthread_mutex_lock(&s->mtx);
    s->input_cb = cb; s->input_ctx = ctx;
    pthread_mutex_unlock(&s->mtx);
}

void rctl_http_set_key(rctl_http_server *s, rctl_key_cb cb, void *ctx) {
    if (!s) return;
    pthread_mutex_lock(&s->mtx);
    s->key_cb = cb; s->key_ctx = ctx;
    pthread_mutex_unlock(&s->mtx);
}

void rctl_http_set_rest(rctl_http_server *s, rctl_rest_cb cb, void *ctx) {
    if (!s) return;
    pthread_mutex_lock(&s->mtx);
    s->rest_cb = cb; s->rest_ctx = ctx;
    pthread_mutex_unlock(&s->mtx);
}

void rctl_http_set_session(rctl_http_server *s, rctl_session_cb cb, void *ctx) {
    if (!s) return;
    pthread_mutex_lock(&s->mtx);
    s->session_cb = cb; s->session_ctx = ctx;
    pthread_mutex_unlock(&s->mtx);
}

bool rctl_http_has_clients(rctl_http_server *s) {
    if (!s) return false;
    return __atomic_load_n(&s->active_subs, __ATOMIC_ACQUIRE) > 0;
}

void rctl_http_egress_sample(rctl_http_server *s, int *out_max_queue, int *out_lagged) {
    int maxq = 0, lagged = 0;
    if (s) {
        for (int i = 0; i < RCTL_MAX_CLIENTS; i++) {
            rctl_sub *sub = &s->subs[i];
            if (!__atomic_load_n(&sub->has_fd, __ATOMIC_ACQUIRE)) continue;
            pthread_mutex_lock(&sub->lock);
            if (sub->fd >= 0) {
                if (sub->count > maxq) maxq = sub->count;
                if (sub->lagging) { lagged++; sub->lagging = false; }
            }
            pthread_mutex_unlock(&sub->lock);
        }
    }
    if (out_max_queue) *out_max_queue = maxq;
    if (out_lagged) *out_lagged = lagged;
}

void rctl_http_stop(rctl_http_server *s) {
    if (!s) return;
    __atomic_store_n(&s->running, 0, __ATOMIC_RELEASE);
    // close() alone does not reliably wake a thread blocked in accept() on
    // Darwin; shutdown() does, so the pthread_join below cannot hang.
    shutdown(s->listen_fd, SHUT_RDWR);
    close(s->listen_fd);

    // Join accept_loop first so no further connections can be accepted or
    // audio_thread lazily started after this point.
    pthread_join(s->thread, NULL);

    // Stop the worker pool and wait for all workers (and in-flight handlers) to exit.
    pthread_mutex_lock(&s->pool_mtx);
    s->pool_stopping = true;
    pthread_cond_broadcast(&s->pool_cond);
    const double give_up = monotonic_seconds() + 10.0;
    while (s->total_workers > 0) {
        double rem = give_up - monotonic_seconds();
        if (rem <= 0) {
            pthread_mutex_unlock(&s->pool_mtx);
            return; // leak instead of use-after-free
        }
        time_t sec = (time_t)rem;
        long nsec = (long)((rem - (double)sec) * 1e9);
        if (nsec < 0) nsec = 0;
        if (nsec >= 1000000000L) { sec++; nsec -= 1000000000L; }
        struct timespec rel = { sec, nsec };
        pthread_cond_timedwait_relative_np(&s->pool_drain_cond, &s->pool_mtx, &rel);
    }
    // Close any queued unconsumed work items (should be empty after drain).
    while (s->work_count > 0) {
        rctl_work_item item = s->work_q[s->work_head];
        s->work_head = (s->work_head + 1) % RCTL_MAX_CONNS_TOTAL;
        s->work_count--;
        close(item.fd);
        release_conn_slot(s, item.loopback);
    }
    pthread_mutex_unlock(&s->pool_mtx);

    // Wake and join audio_test_loop if it was lazily started.
    pthread_mutex_lock(&s->mtx);
    bool join_audio = s->audio_thread_started;
    pthread_cond_broadcast(&s->audio_cond);
    pthread_mutex_unlock(&s->mtx);
    if (join_audio) pthread_join(s->audio_thread, NULL);

    for (int i = 0; i < RCTL_MAX_CLIENTS; i++) {
        pthread_mutex_lock(&s->subs[i].lock);
        if (s->subs[i].fd >= 0) sub_close_locked(&s->subs[i]);
        pthread_mutex_unlock(&s->subs[i].lock);
        pthread_mutex_destroy(&s->subs[i].lock);
    }
    free(s->keyframe);
    pthread_cond_destroy(&s->pool_drain_cond);
    pthread_cond_destroy(&s->pool_cond);
    pthread_mutex_destroy(&s->pool_mtx);
    pthread_cond_destroy(&s->audio_cond);
    pthread_mutex_destroy(&s->session_cb_mtx);
    pthread_mutex_destroy(&s->mtx);
    free(s);
}
