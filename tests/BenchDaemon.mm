// BenchDaemon.mm — Reproducible host benchmark suite for rctl device-daemon hot paths.
// Measures real wall time, throughput, p50/p99 latency, and heap allocations via
// Darwin malloc_logger (on a separate non-timed pass so instrumentation never skews timing).

#import <Foundation/Foundation.h>
#include "ipc/Ipc.h"
#include "net/HttpHeaders.h"
#include "net/HttpStreamServer.h"
#include "net/MpegTsRecorder.h"
#include "net/VirtualMicServer.h"
#include "net/MediaLibrary.h"
#include "net/WebRTCPermissions.h"
#include "net/Term.h"
#include "security/DestructiveActions.h"

#include <arpa/inet.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sqlite3.h>
#include <unistd.h>
#include <pthread.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <thread>
#include <vector>

// Stub WebRTC symbols needed to link Term.mm cleanly on host without libdatachannel.
extern "C" {
void rctl_webrtc_route_session(const char *, void (*)(void *, const char *), void *) {}
void rctl_webrtc_unroute_session(const char *) {}
void rctl_webrtc_close_owner(void *) {}
void rctl_webrtc_handle_signal(const char *) {}
void rctl_webrtc_handle_local_signal(const char *, const char *) {}
}

// Darwin libmalloc instrumentation hook for exact allocation counts (C, C++, ObjC).
extern "C" void (*malloc_logger)(uint32_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uint32_t);
static std::atomic<uint64_t> g_alloc_count{0};
static std::atomic<uint64_t> g_alloc_bytes{0};

static void bench_malloc_logger(uint32_t type, uintptr_t, uintptr_t arg2, uintptr_t arg3,
                                uintptr_t result, uint32_t) {
    if ((type & 2u) && result) {
        g_alloc_count.fetch_add(1, std::memory_order_relaxed);
        g_alloc_bytes.fetch_add((type & 4u) ? arg3 : arg2, std::memory_order_relaxed);
    }
}

struct AllocStats {
    uint64_t allocs = 0;
    uint64_t bytes = 0;
};

template <typename Fn>
static AllocStats measure_allocs(Fn &&fn) {
    g_alloc_count.store(0, std::memory_order_relaxed);
    g_alloc_bytes.store(0, std::memory_order_relaxed);
    malloc_logger = bench_malloc_logger;
    fn();
    malloc_logger = nullptr;
    return {g_alloc_count.load(std::memory_order_relaxed),
            g_alloc_bytes.load(std::memory_order_relaxed)};
}

static uint64_t now_ns() {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

static double percentile_us(std::vector<uint64_t> &samples_ns, double p) {
    if (samples_ns.empty()) return 0.0;
    std::sort(samples_ns.begin(), samples_ns.end());
    size_t idx = (size_t)std::min<double>((double)(samples_ns.size() - 1),
                                          std::floor(p * (double)samples_ns.size()));
    return (double)samples_ns[idx] / 1000.0;
}

static volatile uint64_t g_sink = 0;

static bool read_n(int fd, void *buf, size_t n) {
    uint8_t *p = (uint8_t *)buf;
    size_t off = 0;
    while (off < n) {
        ssize_t k = recv(fd, p + off, n - off, 0);
        if (k < 0 && errno == EINTR) continue;
        if (k <= 0) return false;
        off += (size_t)k;
    }
    return true;
}

static bool send_n(int fd, const void *buf, size_t n) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t off = 0;
    while (off < n) {
        ssize_t k = send(fd, p + off, n - off, 0);
        if (k < 0 && errno == EINTR) continue;
        if (k <= 0) return false;
        off += (size_t)k;
    }
    return true;
}

static int connect_loopback(int port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    sockaddr_in addr = {};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = htons((uint16_t)port);
    if (connect(fd, (sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

// ---------- 1. IPC Benchmarks ----------
static void bench_ipc() {
    char dir[] = "/tmp/rctl-bench-ipc.XXXXXX";
    if (!mkdtemp(dir)) abort();
    std::string sock = std::string(dir) + "/ipc.sock";
    rctl_ipc_server *srv = rctl_ipc_listen(sock.c_str());
    if (!srv) { fprintf(stderr, "ipc listen failed\n"); abort(); }

    // 1a: 50,000 small 24-byte control messages
    {
        constexpr int N = 50000;
        rctl_ipc *server_peer = nullptr;
        std::thread accept_t([&] { server_peer = rctl_ipc_accept(srv); });
        rctl_ipc *client = rctl_ipc_connect(sock.c_str());
        accept_t.join();
        if (!client || !server_peer) abort();

        uint64_t checksum = 0;
        uint64_t t0 = now_ns();
        std::thread recv_t([&] {
            for (int i = 0; i < N; i++) {
                uint8_t type = 0; uint8_t *buf = nullptr; uint32_t len = 0;
                if (!rctl_ipc_recv(server_peer, &type, &buf, &len)) abort();
                checksum += type + len + (buf ? buf[0] : 0);
                free(buf);
            }
        });
        rctl_ipc_input msg = {1, 0, 0.5, 0.5};
        for (int i = 0; i < N; i++) {
            msg.finger = i & 7;
            if (!rctl_ipc_send(client, RCTL_MSG_INPUT, &msg, sizeof(msg))) abort();
        }
        recv_t.join();
        uint64_t dt = now_ns() - t0;
        g_sink ^= checksum;
        double sec = (double)dt / 1e9;
        printf("[BENCH] ipc_small_24B       : %8.0f msg/s | %6.2f us/msg  (N=%d, %.1f ms)\n",
               N / sec, (double)dt / N / 1000.0, N, sec * 1000.0);

        // 1b: 2,000 ping-pong RTT latencies
        constexpr int PINGS = 2000;
        std::vector<uint64_t> rtts;
        rtts.reserve(PINGS);
        std::thread echo_t([&] {
            for (int i = 0; i < PINGS; i++) {
                uint8_t type = 0; uint8_t *buf = nullptr; uint32_t len = 0;
                if (!rctl_ipc_recv(server_peer, &type, &buf, &len)) abort();
                if (!rctl_ipc_send(server_peer, RCTL_MSG_REPLY, buf, len)) abort();
                free(buf);
            }
        });
        for (int i = 0; i < PINGS; i++) {
            uint64_t s = now_ns();
            if (!rctl_ipc_send(client, RCTL_MSG_INPUT, &msg, sizeof(msg))) abort();
            uint8_t type = 0; uint8_t *buf = nullptr; uint32_t len = 0;
            if (!rctl_ipc_recv(client, &type, &buf, &len)) abort();
            rtts.push_back(now_ns() - s);
            g_sink ^= len;
            free(buf);
        }
        echo_t.join();
        printf("[BENCH] ipc_ping_pong_rtt   : p50=%6.2f us | p99=%6.2f us (N=%d)\n",
               percentile_us(rtts, 0.50), percentile_us(rtts, 0.99), PINGS);

        // 1c: 2,000 x 64KB video frames via rctl_ipc_send_prefixed
        constexpr int VFRAMES = 2000;
        constexpr size_t VSIZE = 65536;
        std::vector<uint8_t> frame(VSIZE, 0xAB);
        uint64_t vbytes = 0;
        uint64_t vt0 = now_ns();
        std::thread vrecv([&] {
            for (int i = 0; i < VFRAMES; i++) {
                uint8_t type = 0; uint8_t *buf = nullptr; uint32_t len = 0;
                if (!rctl_ipc_recv(server_peer, &type, &buf, &len)) abort();
                vbytes += len;
                g_sink ^= buf[0] ^ buf[len - 1];
                free(buf);
            }
        });
        for (int i = 0; i < VFRAMES; i++) {
            frame[0] = (uint8_t)i;
            if (!rctl_ipc_send_prefixed(client, RCTL_MSG_VIDEO, (i % 30 == 0) ? 1 : 0,
                                        frame.data(), (uint32_t)frame.size())) abort();
        }
        vrecv.join();
        uint64_t vdt = now_ns() - vt0;
        double vsec = (double)vdt / 1e9;
        printf("[BENCH] ipc_video_64KB      : %8.1f MB/s | %7.0f fps | %6.2f us/frame\n",
               ((double)vbytes / (1024.0 * 1024.0)) / vsec, VFRAMES / vsec,
               (double)vdt / VFRAMES / 1000.0);

        rctl_ipc_close(client);
        rctl_ipc_close(server_peer);
    }
    unlink(sock.c_str());
    rmdir(dir);
}

// ---------- 2. HTTP Header Parsing Benchmarks ----------
static void bench_http_headers() {
    const char *post_req =
        "POST /v1/push?path=/var/mobile/test.bin HTTP/1.1\r\n"
        "Host: 192.168.1.42:8080\r\n"
        "User-Agent: Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)\r\n"
        "Accept: application/json, text/plain, */*\r\n"
        "Accept-Language: en-US,en;q=0.9\r\n"
        "Accept-Encoding: gzip, deflate\r\n"
        "Origin: http://192.168.1.42:8080\r\n"
        "Referer: http://192.168.1.42:8080/\r\n"
        "Connection: keep-alive\r\n"
        "X-Request-Id: 7f8a9b0c1d2e3f4a\r\n"
        "Content-Type: application/json; charset=utf-8\r\n"
        "Content-Length: 4096\r\n"
        "\r\n{\"hello\":\"world\"}";
    const char *end = strstr(post_req, "\r\n\r\n");

    constexpr int N = 500000;
    uint64_t acc = 0;
    uint64_t t0 = now_ns();
    for (int i = 0; i < N; i++) {
        int valid = rctl_http_fields_valid(post_req, end);
        const char *ct = rctl_http_header(post_req, end, "Content-Type");
        const char *cl = rctl_http_header(post_req, end, "Content-Length");
        int clc = rctl_http_header_count(post_req, end, "Content-Length");
        int tec = rctl_http_header_count(post_req, end, "Transfer-Encoding");
        acc += (uint64_t)valid + (ct ? (uint8_t)ct[0] : 0) + (cl ? (uint8_t)cl[0] : 0) + clc + tec;
    }
    uint64_t dt = now_ns() - t0;
    g_sink ^= acc;
    printf("[BENCH] http_headers_post   : %8.0f op/s | %6.1f ns/op  (N=%d)\n",
           N / ((double)dt / 1e9), (double)dt / N, N);

    const char *ws_req =
        "GET /ws/signal HTTP/1.1\r\n"
        "Host: 192.168.1.42:8080\r\n"
        "Connection: Upgrade\r\n"
        "Upgrade: websocket\r\n"
        "Sec-WebSocket-Version: 13\r\n"
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
        "User-Agent: Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)\r\n"
        "Origin: http://192.168.1.42:8080\r\n"
        "\r\n";
    const char *ws_end = strstr(ws_req, "\r\n\r\n");
    acc = 0;
    t0 = now_ns();
    for (int i = 0; i < N; i++) {
        acc += rctl_http_ws_origin_allowed(ws_req, ws_end) ? 1 : 0;
    }
    dt = now_ns() - t0;
    g_sink ^= acc;
    printf("[BENCH] http_ws_origin      : %8.0f op/s | %6.1f ns/op  (N=%d)\n",
           N / ((double)dt / 1e9), (double)dt / N, N);
}

// ---------- 3. HttpStreamServer Benchmarks ----------
static char *bench_rest_cb(void *, const char *, const char *, const char *path, const char *,
                           const char *, int, int *status, int *, const char **) {
    *status = 200;
    if (!strcmp(path, "/v1/ping")) return strdup("{\"ok\":true,\"pong\":1}");
    return strdup("{\"ok\":true}");
}

static void bench_input_cb(void *, int phase, int finger, double x, double y) {
    g_sink ^= (uint64_t)(phase + finger + (int)(x * 1000) + (int)(y * 1000));
}

static void bench_http_server() {
    const int port = 48180;
    rctl_http_server *srv = rctl_http_start(port, true);
    if (!srv) { fprintf(stderr, "http start failed on %d\n", port); abort(); }
    rctl_http_set_rest(srv, bench_rest_cb, nullptr);
    rctl_http_set_input(srv, bench_input_cb, nullptr);
    usleep(30000);

    // 3a: Idle push fast-path (0 /stream subscribers)
    {
        constexpr int N = 20000;
        std::vector<uint8_t> au(32768, 0x41);
        au[0] = 0; au[1] = 0; au[2] = 0; au[3] = 1; au[4] = 0x41;
        uint64_t t0 = now_ns();
        for (int i = 0; i < N; i++) {
            rctl_http_push_au(srv, au.data(), au.size(), (i % 60 == 0), (uint64_t)i * 16667ULL);
        }
        uint64_t dt = now_ns() - t0;
        AllocStats as = measure_allocs([&] {
            for (int i = 0; i < 1000; i++)
                rctl_http_push_au(srv, au.data(), au.size(), (i % 60 == 0), (uint64_t)i * 16667ULL);
        });
        printf("[BENCH] http_push_au_0sub   : %8.0f op/s | %6.1f ns/op | %.2f allocs/op (%.0f B/op)\n",
               N / ((double)dt / 1e9), (double)dt / N,
               (double)as.allocs / 1000.0, (double)as.bytes / 1000.0);

        int16_t pcm[960];
        for (int i = 0; i < 960; i++) pcm[i] = (int16_t)(i * 17);
        t0 = now_ns();
        for (int i = 0; i < N; i++) {
            rctl_http_push_pcm_s16le(srv, pcm, 960, 1, 48000, (uint64_t)i * 20000ULL);
        }
        dt = now_ns() - t0;
        as = measure_allocs([&] {
            for (int i = 0; i < 1000; i++)
                rctl_http_push_pcm_s16le(srv, pcm, 960, 1, 48000, (uint64_t)i * 20000ULL);
        });
        printf("[BENCH] http_push_pcm_0sub  : %8.0f op/s | %6.1f ns/op | %.2f allocs/op (%.0f B/op)\n",
               N / ((double)dt / 1e9), (double)dt / N,
               (double)as.allocs / 1000.0, (double)as.bytes / 1000.0);
    }

    // 3b: Concurrent loopback HTTP requests (8 threads x 200 = 1,600 requests)
    {
        constexpr int THREADS = 8;
        constexpr int PER_THREAD = 200;
        const char *req = "GET /input?phase=1&id=0&x=0.500&y=0.500 HTTP/1.1\r\nHost: 127.0.0.1:48180\r\nConnection: close\r\n\r\n";
        size_t rlen = strlen(req);
        std::vector<std::vector<uint64_t>> thread_lats(THREADS);
        uint64_t t0 = now_ns();
        std::vector<std::thread> workers;
        for (int th = 0; th < THREADS; th++) {
            workers.emplace_back([&, th] {
                thread_lats[th].reserve(PER_THREAD);
                char buf[1024];
                for (int i = 0; i < PER_THREAD; i++) {
                    uint64_t s = now_ns();
                    int fd = connect_loopback(port);
                    if (fd < 0) abort();
                    if (!send_n(fd, req, rlen)) abort();
                    ssize_t tot = 0, k;
                    while ((k = recv(fd, buf, sizeof(buf), 0)) > 0) tot += k;
                    close(fd);
                    if (tot < 16) abort();
                    thread_lats[th].push_back(now_ns() - s);
                }
            });
        }
        for (auto &w : workers) w.join();
        uint64_t dt = now_ns() - t0;
        std::vector<uint64_t> all_lats;
        for (auto &v : thread_lats) all_lats.insert(all_lats.end(), v.begin(), v.end());
        double sec = (double)dt / 1e9;
        printf("[BENCH] http_req_8x200      : %8.0f req/s | p50=%6.1f us | p99=%6.1f us (%.1f ms)\n",
               (THREADS * PER_THREAD) / sec, percentile_us(all_lats, 0.50),
               percentile_us(all_lats, 0.99), sec * 1000.0);
    }

    // 3c: /stream fanout with 4 fast subscribers + 1 stalled subscriber
    {
        constexpr int FAST = 4;
        constexpr int FRAMES = 400;
        constexpr size_t FSIZE = 32768;
        int fast_fds[FAST];
        const char *stream_req = "GET /stream HTTP/1.1\r\nHost: 127.0.0.1:48180\r\n\r\n";
        for (int i = 0; i < FAST; i++) {
            fast_fds[i] = connect_loopback(port);
            if (fast_fds[i] < 0 || !send_n(fast_fds[i], stream_req, strlen(stream_req))) abort();
        }
        int stalled_fd = connect_loopback(port);
        int tiny_rcv = 4096;
        setsockopt(stalled_fd, SOL_SOCKET, SO_RCVBUF, &tiny_rcv, sizeof(tiny_rcv));
        if (stalled_fd < 0 || !send_n(stalled_fd, stream_req, strlen(stream_req))) abort();
        usleep(50000); // let server register all 5 subscribers

        std::atomic<bool> stop_readers{false};
        std::atomic<uint64_t> total_read{0};
        std::vector<std::thread> readers;
        for (int i = 0; i < FAST; i++) {
            readers.emplace_back([&, i] {
                uint8_t buf[65536];
                struct timeval tv = {0, 100000};
                setsockopt(fast_fds[i], SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
                while (!stop_readers.load(std::memory_order_relaxed)) {
                    ssize_t k = recv(fast_fds[i], buf, sizeof(buf), 0);
                    if (k > 0) total_read.fetch_add((uint64_t)k, std::memory_order_relaxed);
                    else if (k == 0) break;
                }
            });
        }

        std::vector<uint8_t> au(FSIZE, 0x5A);
        std::vector<uint64_t> push_lats;
        push_lats.reserve(FRAMES);
        uint64_t t0 = now_ns();
        for (int i = 0; i < FRAMES; i++) {
            au[0] = (uint8_t)i;
            uint64_t s = now_ns();
            rctl_http_push_au(srv, au.data(), au.size(), (i % 30 == 0), (uint64_t)i * 16667ULL);
            push_lats.push_back(now_ns() - s);
        }
        uint64_t dt = now_ns() - t0;
        AllocStats as = measure_allocs([&] {
            for (int i = 0; i < 100; i++)
                rctl_http_push_au(srv, au.data(), au.size(), (i % 30 == 0), (uint64_t)(FRAMES + i) * 16667ULL);
        });
        usleep(100000);
        stop_readers.store(true);
        for (int i = 0; i < FAST; i++) { shutdown(fast_fds[i], SHUT_RDWR); close(fast_fds[i]); }
        close(stalled_fd);
        for (auto &r : readers) r.join();
        // Flush dead subscribers
        rctl_http_push_au(srv, au.data(), 64, true, 99999999ULL);

        printf("[BENCH] http_stream_4f+1s   : p50=%6.1f us | p99=%6.1f us | %.1f allocs/f (%.0f B/f) | rx=%.1f MB\n",
               percentile_us(push_lats, 0.50), percentile_us(push_lats, 0.99),
               (double)as.allocs / 100.0, (double)as.bytes / 100.0,
               (double)total_read.load() / (1024.0 * 1024.0));
        (void)dt;
    }

    // 3d: /v1/pull_stream 32 MiB file download x 4
    {
        char fpath[] = "/tmp/rctl-bench-dl.XXXXXX";
        int tmpfd = mkstemp(fpath);
        if (tmpfd < 0) abort();
        constexpr size_t FILE_SIZE = 32 * 1024 * 1024;
        std::vector<uint8_t> chunk(1024 * 1024, 0x3C);
        for (size_t off = 0; off < FILE_SIZE; off += chunk.size()) {
            if (write(tmpfd, chunk.data(), chunk.size()) != (ssize_t)chunk.size()) abort();
        }
        close(tmpfd);

        std::string dl_req = std::string("GET /v1/pull_stream?path=") + fpath +
                             " HTTP/1.1\r\nHost: 127.0.0.1:48180\r\nConnection: close\r\n\r\n";
        constexpr int ITERS = 4;
        std::vector<uint8_t> rxbuf(256 * 1024);
        uint64_t total_rx = 0;
        uint64_t t0 = now_ns();
        for (int i = 0; i < ITERS; i++) {
            int fd = connect_loopback(port);
            if (fd < 0 || !send_n(fd, dl_req.data(), dl_req.size())) abort();
            ssize_t k;
            while ((k = recv(fd, rxbuf.data(), rxbuf.size(), 0)) > 0) total_rx += (uint64_t)k;
            close(fd);
        }
        uint64_t dt = now_ns() - t0;
        double sec = (double)dt / 1e9;
        printf("[BENCH] http_pull_32MB_x4   : %8.1f MB/s  (%.1f ms, rx=%.1f MB)\n",
               ((double)total_rx / (1024.0 * 1024.0)) / sec, sec * 1000.0,
               (double)total_rx / (1024.0 * 1024.0));
        unlink(fpath);
    }

    rctl_http_stop(srv);
}

// ---------- 4. MPEG-TS Recorder Benchmark ----------
static void bench_mpegts() {
    constexpr int FRAMES = 1000;
    std::vector<uint8_t> idr(65536, 0x65);
    idr[0] = 0; idr[1] = 0; idr[2] = 0; idr[3] = 1; idr[4] = 0x65;
    std::vector<uint8_t> delta(16384, 0x41);
    delta[0] = 0; delta[1] = 0; delta[2] = 0; delta[3] = 1; delta[4] = 0x41;

    char path[] = "/tmp/rctl-bench-ts.XXXXXX";
    int fd = mkstemp(path);
    if (fd < 0) abort();
    close(fd);

    uint64_t t0 = now_ns();
    rctl_ts_recorder *rec = rctl_ts_recorder_open(path);
    if (!rec) abort();
    for (int i = 0; i < FRAMES; i++) {
        bool key = (i % 30 == 0);
        const auto &f = key ? idr : delta;
        if (!rctl_ts_recorder_write(rec, f.data(), f.size(), key, 1000000ULL + (uint64_t)i * 33333ULL)) abort();
    }
    uint64_t out_bytes = rctl_ts_recorder_bytes(rec);
    rctl_ts_recorder_close(rec);
    uint64_t dt = now_ns() - t0;

    AllocStats as = measure_allocs([&] {
        rctl_ts_recorder *r = rctl_ts_recorder_open(path);
        for (int i = 0; i < 100; i++) {
            bool key = (i % 30 == 0);
            const auto &f = key ? idr : delta;
            rctl_ts_recorder_write(r, f.data(), f.size(), key, 1000000ULL + (uint64_t)i * 33333ULL);
        }
        rctl_ts_recorder_close(r);
    });
    unlink(path);

    double sec = (double)dt / 1e9;
    printf("[BENCH] mpegts_mux_1000f    : %8.1f MB/s | %6.1f us/f | %.2f allocs/f (%.0f B/f)\n",
           ((double)out_bytes / (1024.0 * 1024.0)) / sec, (double)dt / FRAMES / 1000.0,
           (double)as.allocs / 100.0, (double)as.bytes / 100.0);
}

// ---------- 5. VirtualMicServer Benchmark ----------
static void bench_vmic() {
    if (rctl_vmic_server_start() != 1) abort();
    rctl_vmic_set_route(RCTL_TALK_VIRTUAL_MIC);

    int c1 = connect_loopback(RCTL_VIRTUAL_MIC_PORT);
    int c2 = connect_loopback(RCTL_VIRTUAL_MIC_PORT);
    if (c1 < 0 || c2 < 0) abort();
    usleep(50000);

    constexpr int FRAMES = 2000;
    constexpr int SAMPLES = 960;
    int16_t pcm[SAMPLES];
    for (int i = 0; i < SAMPLES; i++) pcm[i] = (int16_t)(i * 13);

    std::atomic<uint64_t> rx1{0}, rx2{0};
    auto reader = [](int fd, std::atomic<uint64_t> &rx) {
        uint8_t buf[SAMPLES * 2 + 4];
        while (read_n(fd, buf, 4)) {
            uint32_t blen = 0;
            memcpy(&blen, buf, 4);
            blen = ntohl(blen);
            if (blen > SAMPLES * 2 || !read_n(fd, buf + 4, blen)) break;
            rx.fetch_add(1, std::memory_order_relaxed);
        }
    };
    std::thread t1(reader, c1, std::ref(rx1));
    std::thread t2(reader, c2, std::ref(rx2));

    uint64_t t0 = now_ns();
    for (int i = 0; i < FRAMES; i++) {
        rctl_vmic_push(pcm, SAMPLES);
        // Pace lightly only when queue would overflow (8 slots) so we test full delivery
        if ((i & 3) == 3) usleep(100);
    }
    // Wait briefly for drain
    for (int w = 0; w < 200 && (rx1.load() < FRAMES / 2 || rx2.load() < FRAMES / 2); w++) usleep(1000);
    uint64_t dt = now_ns() - t0;

    AllocStats as = measure_allocs([&] {
        for (int i = 0; i < 200; i++) rctl_vmic_push(pcm, SAMPLES);
    });
    usleep(20000);
    rctl_vmic_clear();
    shutdown(c1, SHUT_RDWR); close(c1);
    shutdown(c2, SHUT_RDWR); close(c2);
    t1.join(); t2.join();
    rctl_vmic_set_route(RCTL_TALK_SPEAKER);

    printf("[BENCH] vmic_push_2clients  : %8.0f f/s  | rx=(%llu,%llu) | %.2f allocs/f (%.0f B/f)\n",
           FRAMES / ((double)dt / 1e9),
           (unsigned long long)rx1.load(), (unsigned long long)rx2.load(),
           (double)as.allocs / 200.0, (double)as.bytes / 200.0);
}

// ---------- 6. MediaLibrary Benchmark ----------
static void bench_media_library() {
    @autoreleasepool {
        NSString *work = @"/tmp/rctl-bench-media";
        NSString *root = @"/tmp/rctl-bench-media/root";
        NSFileManager *fm = NSFileManager.defaultManager;
        [fm removeItemAtPath:work error:nil];
        [fm createDirectoryAtPath:[root stringByAppendingPathComponent:@"PhotoData"]
            withIntermediateDirectories:YES attributes:nil error:nil];

        constexpr int NUM_DIRS = 10;
        constexpr int PER_DIR = 200; // 2,000 visible photos
        for (int d = 0; d < NUM_DIRS; d++) {
            NSString *dir = [root stringByAppendingFormat:@"/DCIM/%dAPPLE", 100 + d];
            [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
            for (int i = 0; i < PER_DIR; i++) {
                int idx = d * PER_DIR + i;
                char p[512];
                snprintf(p, sizeof(p), "%s/IMG_%04d.JPG", dir.fileSystemRepresentation, idx);
                int fd = open(p, O_WRONLY | O_CREAT | O_TRUNC, 0644);
                if (fd >= 0) { write(fd, "jpg", 3); close(fd); }
                if (idx % 40 == 0) {
                    snprintf(p, sizeof(p), "%s/IMG_%04d.MOV", dir.fileSystemRepresentation, idx);
                    int mfd = open(p, O_WRONLY | O_CREAT | O_TRUNC, 0644);
                    if (mfd >= 0) { write(mfd, "mov", 3); close(mfd); }
                }
            }
        }

        NSString *dbPath = [root stringByAppendingPathComponent:@"PhotoData/Photos.sqlite"];
        sqlite3 *db = nullptr;
        if (sqlite3_open(dbPath.fileSystemRepresentation, &db) != SQLITE_OK) abort();
        sqlite3_exec(db,
            "BEGIN;"
            "CREATE TABLE ZASSET (ZDIRECTORY TEXT,ZFILENAME TEXT,ZKIND INTEGER,ZDATECREATED REAL,"
            "ZADDEDDATE REAL,ZWIDTH INTEGER,ZHEIGHT INTEGER,ZDURATION REAL,ZTRASHEDSTATE INTEGER,"
            "ZHIDDEN INTEGER,ZVISIBILITYSTATE INTEGER,ZUUID TEXT);",
            nullptr, nullptr, nullptr);
        sqlite3_stmt *ins = nullptr;
        sqlite3_prepare_v2(db, "INSERT INTO ZASSET VALUES(?,?,0,?,?,4032,3024,0,?,?,0,?)", -1, &ins, nullptr);
        for (int d = 0; d < NUM_DIRS; d++) {
            char dirbuf[32];
            snprintf(dirbuf, sizeof(dirbuf), "DCIM/%dAPPLE", 100 + d);
            for (int i = 0; i < PER_DIR; i++) {
                int idx = d * PER_DIR + i;
                char fbuf[32], ubuf[64];
                snprintf(fbuf, sizeof(fbuf), "IMG_%04d.JPG", idx);
                snprintf(ubuf, sizeof(ubuf), "UUID-%04d", idx);
                sqlite3_reset(ins);
                sqlite3_bind_text(ins, 1, dirbuf, -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(ins, 2, fbuf, -1, SQLITE_TRANSIENT);
                sqlite3_bind_double(ins, 3, 1000.0 + idx);
                sqlite3_bind_double(ins, 4, 1000.0 + idx);
                sqlite3_bind_int(ins, 5, (idx >= 1950) ? 1 : 0); // 50 trashed
                sqlite3_bind_int(ins, 6, (idx >= 1900 && idx < 1950) ? 1 : 0); // 50 hidden
                sqlite3_bind_text(ins, 7, ubuf, -1, SQLITE_TRANSIENT);
                sqlite3_step(ins);
            }
        }
        sqlite3_finalize(ins);
        sqlite3_exec(db, "COMMIT;", nullptr, nullptr, nullptr);
        sqlite3_close(db);

        // Rebuild benchmark (3 iterations)
        int status = 200, out_len = 0; const char *ctype = nullptr;
        uint64_t t0 = now_ns();
        for (int r = 0; r < 3; r++) {
            char *res = rctl_media_handle("/v1/media", "type=all&limit=60&refresh=1", "", 0, &status, &out_len, &ctype);
            if (!res || status != 200) abort();
            g_sink ^= strlen(res);
            free(res);
        }
        uint64_t dt = now_ns() - t0;
        AllocStats as = measure_allocs([&] {
            char *res = rctl_media_handle("/v1/media", "type=all&limit=60&refresh=1", "", 0, &status, &out_len, &ctype);
            free(res);
        });
        printf("[BENCH] media_index_2000    : %7.2f ms/rebuild | %llu allocs\n",
               (double)dt / 3.0 / 1e6, (unsigned long long)as.allocs);

        // Browse page benchmark (200 iterations)
        t0 = now_ns();
        for (int r = 0; r < 200; r++) {
            char *res = rctl_media_handle("/v1/media", "type=all&cursor=60&limit=60", "", 0, &status, &out_len, &ctype);
            if (!res || status != 200) abort();
            g_sink ^= strlen(res);
            free(res);
        }
        dt = now_ns() - t0;
        printf("[BENCH] media_browse_page   : %7.1f us/req  (N=200)\n", (double)dt / 200.0 / 1000.0);

        // Search benchmark (200 iterations)
        t0 = now_ns();
        for (int r = 0; r < 200; r++) {
            char *res = rctl_media_handle("/v1/media", "q=IMG_15&limit=60", "", 0, &status, &out_len, &ctype);
            if (!res || status != 200) abort();
            g_sink ^= strlen(res);
            free(res);
        }
        dt = now_ns() - t0;
        printf("[BENCH] media_search_2000   : %7.1f us/req  (N=200)\n", (double)dt / 200.0 / 1000.0);

        [fm removeItemAtPath:work error:nil];
    }
}

// ---------- 7. Permissions & DestructiveActions Benchmarks ----------
static void bench_security_and_perms() {
    // 7a: WebRTCPermissions
    {
        std::vector<std::string> rights = {
            "screen.view", "input.touch", "input.keyboard", "input.button.home",
            "audio.playback.listen", "talk.speaker", "camera.live"
        };
        constexpr int N = 200000;
        uint64_t acc = 0;
        uint64_t t0 = now_ns();
        for (int i = 0; i < N; i++) {
            rctl::WebRTCPermissions p;
            bool ok = rctl::guestWebRTCPermissions(rights, p);
            acc += ok + p.buttonMask + p.camera + p.microphoneTalk;
        }
        uint64_t dt = now_ns() - t0;
        g_sink ^= acc;
        printf("[BENCH] webrtc_guest_perms  : %8.0f op/s | %6.1f ns/op  (N=%d)\n",
               N / ((double)dt / 1e9), (double)dt / N, N);
    }

    // 7b: DestructiveActions dpkg status scan (300 packages) + path check
    @autoreleasepool {
        char spath[] = "/tmp/rctl-bench-dpkg.XXXXXX";
        int fd = mkstemp(spath);
        if (fd < 0) abort();
        FILE *f = fdopen(fd, "wb");
        for (int i = 0; i < 300; i++) {
            fprintf(f,
                "Package: com.example.pkg%03d\n"
                "Status: install ok installed\n"
                "Priority: optional\n"
                "Section: Tweaks\n"
                "Installed-Size: 128\n"
                "Maintainer: Test <test@example.com>\n"
                "Architecture: iphoneos-arm\n"
                "Version: 1.0.%d\n"
                "Description: Sample package number %d for benchmark\n"
                " Long description line 1\n"
                " Long description line 2\n\n", i, i, i);
        }
        fclose(f);

        char reason[96];
        constexpr int N = 1000;
        uint64_t acc = 0;
        uint64_t t0 = now_ns();
        for (int i = 0; i < N; i++) {
            acc += rctl_destructive_package_allowed("com.example.pkg250", spath, reason, sizeof(reason)) ? 1 : 0;
        }
        uint64_t dt = now_ns() - t0;
        AllocStats as = measure_allocs([&] {
            for (int i = 0; i < 50; i++)
                rctl_destructive_package_allowed("com.example.pkg250", spath, reason, sizeof(reason));
        });
        g_sink ^= acc;
        printf("[BENCH] destructive_dpkg300 : %7.1f us/op | %.1f allocs/op (%.0f B/op)\n",
               (double)dt / N / 1000.0, (double)as.allocs / 50.0, (double)as.bytes / 50.0);
        unlink(spath);

        constexpr int PN = 100000;
        acc = 0;
        t0 = now_ns();
        for (int i = 0; i < PN; i++) {
            acc += rctl_destructive_path_allowed("/var/mobile/Media/DCIM/100APPLE/IMG_0001.JPG", reason, sizeof(reason)) ? 1 : 0;
        }
        dt = now_ns() - t0;
        as = measure_allocs([&] {
            for (int i = 0; i < 1000; i++)
                rctl_destructive_path_allowed("/var/mobile/Media/DCIM/100APPLE/IMG_0001.JPG", reason, sizeof(reason));
        });
        g_sink ^= acc;
        printf("[BENCH] destructive_path    : %8.0f op/s | %6.1f ns/op | %.2f allocs/op\n",
               PN / ((double)dt / 1e9), (double)dt / PN, (double)as.allocs / 1000.0);
    }
}

int main() {
    printf("=== rctl device-daemon host benchmark ===\n");
    bench_ipc();
    bench_http_headers();
    bench_http_server();
    bench_mpegts();
    bench_vmic();
    bench_media_library();
    bench_security_and_perms();
    printf("=== done (sink=%llx) ===\n", (unsigned long long)g_sink);
    return 0;
}
