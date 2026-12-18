// Comprehensive regression, security, concurrency, and lifecycle tests for
// device-daemon components (Ipc, Term, HttpStreamServer, LocalAccess,
// MpegTsRecorder, CameraIngest, MediaLibrary, DestructiveActions).
// Run under -O2, ASan+UBSan, and TSan.

#import <Foundation/Foundation.h>
#include "ipc/Ipc.h"
#include "net/HttpHeaders.h"
#include "net/HttpStreamServer.h"
#include "net/Term.h"
#include "net/MpegTsRecorder.h"
#include "net/CameraIngest.h"
#include "net/CameraProtocol.h"
#include "net/MediaLibrary.h"
#include "net/VirtualMicServer.h"
#include "config/LocalAccess.h"
#include "security/DestructiveActions.h"

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

static std::atomic<int> g_cam_frames{0};
extern "C" void rctl_webrtc_push_camera_au(const uint8_t *data, size_t len, bool keyframe, uint64_t) {
    if (data && len >= 5) {
        if (keyframe && data[4] == 0x65) g_cam_frames++;
        else if (!keyframe && data[4] == 0x41) g_cam_frames++;
    }
}
extern "C" void rctl_webrtc_route_session(const char *, void (*)(void *, const char *), void *) {}
extern "C" void rctl_webrtc_unroute_session(const char *) {}
extern "C" void rctl_webrtc_handle_signal(const char *) {}
extern "C" void rctl_webrtc_handle_local_signal(const char *, const char *) {}
extern "C" void rctl_webrtc_close_owner(void *) {}

#include <arpa/inet.h>
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <signal.h>
#include <sqlite3.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

static int connect_loopback_port(int port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    struct sockaddr_in a = {};
    a.sin_family = AF_INET;
    a.sin_port = htons((uint16_t)port);
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    for (int i = 0; i < 40; i++) {
        if (connect(fd, (struct sockaddr *)&a, sizeof(a)) == 0) return fd;
        usleep(10000);
    }
    close(fd);
    return -1;
}

static bool send_all_sock(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t off = 0;
    while (off < len) {
        ssize_t w = send(fd, p + off, len - off, 0);
        if (w <= 0) {
            if (w < 0 && errno == EINTR) continue;
            return false;
        }
        off += (size_t)w;
    }
    return true;
}

static std::string recv_all_http(int fd) {
    std::string out;
    char buf[8192];
    for (;;) {
        ssize_t r = recv(fd, buf, sizeof(buf), 0);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) break;
        out.append(buf, (size_t)r);
    }
    return out;
}

// ============================================================================
// 1. IPC regression: recv_into reuse, boundaries, overflow guard, FD_CLOEXEC
// ============================================================================
static void test_ipc_regression() {
    char sock_path[128];
    snprintf(sock_path, sizeof(sock_path), "/tmp/rctl-reg-ipc-%d.sock", (int)getpid());
    unlink(sock_path);

    rctl_ipc_server *srv = rctl_ipc_listen(sock_path);
    assert(srv != nullptr);

    std::atomic<bool> ok{true};
    const std::vector<size_t> sizes = {0, 1, 7, 17, 255, 256, 257, 4096, 65535, 65536, 65537, 200000};

    std::thread server_thread([&] {
        rctl_ipc *peer = rctl_ipc_accept(srv);
        if (!peer) { ok = false; return; }
        uint8_t *buf = nullptr;
        uint32_t cap = 0;
        uint8_t type = 0;
        uint32_t len = 0;
        for (size_t idx = 0; idx < sizes.size(); idx++) {
            if (!rctl_ipc_recv_into(peer, &type, &buf, &cap, &len)) { ok = false; break; }
            if (type != (uint8_t)(0x10 + idx) || len != sizes[idx]) { ok = false; break; }
            for (size_t i = 0; i < len; i++) {
                if (buf[i] != (uint8_t)((i * 31 + idx) & 0xFF)) { ok = false; break; }
            }
            if (!ok) break;
        }
        // Also test prefixed message
        if (ok) {
            if (!rctl_ipc_recv_into(peer, &type, &buf, &cap, &len)) ok = false;
            else if (type != RCTL_MSG_VIDEO || len != 1 + 1000) ok = false;
            else {
                if (buf[0] != 0xA5) ok = false;
                for (int i = 0; i < 1000; i++) if (buf[1 + i] != (uint8_t)(i & 0xFF)) ok = false;
            }
        }
        // Verify buffer reuse: sending a small message after 200KB keeps cap >= 200000
        if (ok && cap < 200000) ok = false;
        free(buf);
        rctl_ipc_close(peer);
    });

    rctl_ipc *cli = rctl_ipc_connect(sock_path);
    assert(cli != nullptr);

    // Overflow guard on rctl_ipc_send_prefixed must fail closed without sending
    uint8_t dummy[16] = {};
    assert(!rctl_ipc_send_prefixed(cli, RCTL_MSG_VIDEO, 0x01, dummy, UINT32_MAX));

    for (size_t idx = 0; idx < sizes.size(); idx++) {
        std::vector<uint8_t> payload(sizes[idx]);
        for (size_t i = 0; i < payload.size(); i++) payload[i] = (uint8_t)((i * 31 + idx) & 0xFF);
        assert(rctl_ipc_send(cli, (uint8_t)(0x10 + idx), payload.empty() ? nullptr : payload.data(), (uint32_t)payload.size()));
    }

    std::vector<uint8_t> body(1000);
    for (int i = 0; i < 1000; i++) body[i] = (uint8_t)(i & 0xFF);
    assert(rctl_ipc_send_prefixed(cli, RCTL_MSG_VIDEO, 0xA5, body.data(), (uint32_t)body.size()));

    rctl_ipc_close(cli);
    server_thread.join();
    assert(ok.load());

    rctl_ipc_server_close(srv);
    assert(access(sock_path, F_OK) != 0);
    puts("[PASS] ipc regression");
}

// ============================================================================
// 2. Term.mm regression: rapid open/write/read/close -> 0 stack UAF, 0 zombies
// ============================================================================
static bool send_ws_masked_frame(int fd, uint8_t opcode, const void *data, size_t len) {
    uint8_t hdr[14];
    size_t hl = 0;
    hdr[hl++] = (uint8_t)(0x80 | (opcode & 0x0F));
    if (len < 126) {
        hdr[hl++] = (uint8_t)(0x80 | len);
    } else {
        hdr[hl++] = (uint8_t)(0x80 | 126);
        hdr[hl++] = (uint8_t)((len >> 8) & 0xFF);
        hdr[hl++] = (uint8_t)(len & 0xFF);
    }
    uint8_t mask[4] = {0x37, 0xFA, 0x21, 0x3D};
    memcpy(hdr + hl, mask, 4);
    hl += 4;
    std::vector<uint8_t> pkt(hl + len);
    memcpy(pkt.data(), hdr, hl);
    const uint8_t *src = (const uint8_t *)data;
    for (size_t i = 0; i < len; i++) pkt[hl + i] = src[i] ^ mask[i & 3];
    // Send in two split chunks to exercise buffered ws_reader reassembly
    size_t split = pkt.size() > 3 ? 3 : pkt.size();
    if (!send_all_sock(fd, pkt.data(), split)) return false;
    if (split < pkt.size() && !send_all_sock(fd, pkt.data() + split, pkt.size() - split)) return false;
    return true;
}

static void test_term_regression() {
    const char *ws_req =
        "GET /ws/term HTTP/1.1\r\n"
        "Host: 127.0.0.1:8080\r\n"
        "Upgrade: websocket\r\n"
        "Connection: Upgrade\r\n"
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
        "Sec-WebSocket-Version: 13\r\n\r\n";

    for (int iter = 0; iter < 6; iter++) {
        int fds[2];
        assert(socketpair(AF_UNIX, SOCK_STREAM, 0, fds) == 0);

        std::thread term_thread([fd = fds[0], ws_req] {
            rctl_term_handle_ws(fd, ws_req);
        });

        // Read 101 Switching Protocols handshake
        struct timeval tv = {0, 200000};
        setsockopt(fds[1], SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        std::string captured;
        char buf[4096];
        auto hs_deadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
        while (std::chrono::steady_clock::now() < hs_deadline &&
               captured.find("\r\n\r\n") == std::string::npos) {
            ssize_t r = recv(fds[1], buf, sizeof(buf), 0);
            if (r > 0) captured.append(buf, (size_t)r);
            else if (r == 0) break;
        }
        assert(captured.find("101 Switching Protocols") != std::string::npos);

        // Send binary resize [2][cols_be16][rows_be16] + binary input [1][cmd]
        uint8_t resize[5] = {2, 0, 80, 0, 24};
        assert(send_ws_masked_frame(fds[1], 0x2, resize, sizeof(resize)));
        const char *cmd = "\x01" "echo RCTL_TERM_OK_42\n";
        assert(send_ws_masked_frame(fds[1], 0x2, cmd, strlen(cmd)));
        // Send ping to exercise pong path
        const char *ping = "hi";
        assert(send_ws_masked_frame(fds[1], 0x9, ping, strlen(ping)));

        // Read until we see RCTL_TERM_OK_42 (bounded 3s)
        auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(3);
        while (std::chrono::steady_clock::now() < deadline &&
               captured.find("RCTL_TERM_OK_42") == std::string::npos) {
            ssize_t r = recv(fds[1], buf, sizeof(buf), 0);
            if (r > 0) captured.append(buf, (size_t)r);
            else if (r == 0) break;
        }
        assert(captured.find("RCTL_TERM_OK_42") != std::string::npos);

        // Abruptly close on odd iterations, clean WS close on even iterations
        if (iter % 2 == 0) {
            (void)send_ws_masked_frame(fds[1], 0x8, "", 0);
        }
        shutdown(fds[1], SHUT_RDWR);
        close(fds[1]);
        term_thread.join();
    }

    // Verify no un-reaped zombie children remain from Term.mm
    int st = 0;
    pid_t zombie = waitpid(-1, &st, WNOHANG);
    assert(zombie <= 0);
    puts("[PASS] term regression (0 stack UAF, 0 zombies)");
}

// ============================================================================
// 3. HttpStreamServer regression: concurrency, framing, sendfile, slow sub
// ============================================================================
struct CamSync {
    std::mutex mtx;
    std::condition_variable cv;
    bool uploaded = false;
    int waiting = 0;
};
static CamSync g_cam_sync;

static char *reg_rest_handler(void *, const char *, const char *, const char *path,
                              const char *, const char *, int, int *status,
                              int *, const char **) {
    *status = 200;
    if (!strcmp(path, "/v1/ping")) return strdup("{\"ok\":true}");
    if (!strcmp(path, "/v1/slow_camera")) {
        std::unique_lock<std::mutex> lk(g_cam_sync.mtx);
        g_cam_sync.waiting++;
        g_cam_sync.cv.notify_all();
        bool got = g_cam_sync.cv.wait_for(lk, std::chrono::seconds(3), [] { return g_cam_sync.uploaded; });
        if (!got) { *status = 504; return strdup("{\"error\":\"timeout\"}"); }
        return strdup("{\"camera\":\"captured\"}");
    }
    if (!strcmp(path, "/v1/cam_upload")) {
        std::lock_guard<std::mutex> lk(g_cam_sync.mtx);
        g_cam_sync.uploaded = true;
        g_cam_sync.cv.notify_all();
        return strdup("{\"ok\":true}");
    }
    *status = 404;
    return strdup("{\"error\":\"not_found\"}");
}

static void test_http_server_regression() {
    const int port = 48188;
    rctl_http_server *srv = rctl_http_start(port, true);
    assert(srv != nullptr);
    rctl_http_set_rest(srv, reg_rest_handler, nullptr);
    usleep(30000);

    // 3a. Concurrent blocking /v1/slow_camera (4 simultaneous) + /v1/cam_upload
    {
        {
            std::lock_guard<std::mutex> lk(g_cam_sync.mtx);
            g_cam_sync.uploaded = false;
            g_cam_sync.waiting = 0;
        }
        std::atomic<int> ok_cams{0};
        std::vector<std::thread> cam_threads;
        for (int i = 0; i < 4; i++) {
            cam_threads.emplace_back([&] {
                int fd = connect_loopback_port(port);
                assert(fd >= 0);
                const char *req = "GET /v1/slow_camera HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n";
                assert(send_all_sock(fd, req, strlen(req)));
                std::string resp = recv_all_http(fd);
                close(fd);
                if (resp.find("200 OK") != std::string::npos &&
                    resp.find("captured") != std::string::npos) {
                    ok_cams++;
                }
            });
        }
        {
            std::unique_lock<std::mutex> lk(g_cam_sync.mtx);
            assert(g_cam_sync.cv.wait_for(lk, std::chrono::seconds(2), [] { return g_cam_sync.waiting == 4; }));
        }
        int ufd = connect_loopback_port(port);
        assert(ufd >= 0);
        const char *up = "POST /v1/cam_upload HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 4\r\nConnection: close\r\n\r\nJPEG";
        assert(send_all_sock(ufd, up, strlen(up)));
        std::string uresp = recv_all_http(ufd);
        close(ufd);
        assert(uresp.find("200 OK") != std::string::npos);
        for (auto &t : cam_threads) t.join();
        assert(ok_cams.load() == 4);
    }

    // 3b. Framing & WS Origin security enforcement
    auto send_raw_expect = [&](const char *req, const char *expect_status) {
        int fd = connect_loopback_port(port);
        assert(fd >= 0);
        assert(send_all_sock(fd, req, strlen(req)));
        std::string resp = recv_all_http(fd);
        close(fd);
        if (resp.find(expect_status) == std::string::npos) {
            fprintf(stderr, "Expected '%s', got:\n%s\n", expect_status, resp.c_str());
            assert(false);
        }
    };
    send_raw_expect("POST /v1/ping HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 2\r\nContent-Length: 2\r\n\r\nhi", "400 Bad Request");
    send_raw_expect("POST /v1/ping HTTP/1.1\r\nHost: 127.0.0.1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n", "400 Bad Request");
    send_raw_expect("POST /v1/ping HTTP/1.1\r\nHost: 127.0.0.1\r\nBadHeaderLine\r\nContent-Length: 0\r\n\r\n", "400 Bad Request");
    send_raw_expect("POST /v1/ping HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 99999999\r\n\r\n", "413 Payload Too Large");
    send_raw_expect("GET /ws/term HTTP/1.1\r\nHost: 127.0.0.1:48188\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nOrigin: https://evil.example\r\n\r\n", "403 Forbidden");
    send_raw_expect("GET /v1/pull_stream?path=%00bad HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", "400 Bad Request");
    send_raw_expect("GET /v1/pull_stream?path=/tmp/rctl-definitely-missing-file-xyz HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", "404 Not Found");

    // 3c. Zero-copy sendfile download exact byte integrity (non-page-aligned 3 MiB + 137B & 0B)
    {
        char fpath[] = "/tmp/rctl-reg-dl.XXXXXX";
        int tmpfd = mkstemp(fpath);
        assert(tmpfd >= 0);
        const size_t sz = (3u << 20) + 137;
        std::vector<uint8_t> expected(sz);
        for (size_t i = 0; i < sz; i++) expected[i] = (uint8_t)((i * 131 + 7) & 0xFF);
        assert(write(tmpfd, expected.data(), expected.size()) == (ssize_t)expected.size());
        close(tmpfd);

        int fd = connect_loopback_port(port);
        assert(fd >= 0);
        std::string req = std::string("GET /v1/pull_stream?path=") + fpath +
                          " HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n";
        assert(send_all_sock(fd, req.data(), req.size()));
        std::string resp = recv_all_http(fd);
        close(fd);
        unlink(fpath);

        size_t sep = resp.find("\r\n\r\n");
        assert(sep != std::string::npos);
        assert(resp.find("200 OK") != std::string::npos);
        std::string body = resp.substr(sep + 4);
        assert(body.size() == expected.size());
        assert(memcmp(body.data(), expected.data(), expected.size()) == 0);

        // 0-byte empty file
        char epath[] = "/tmp/rctl-reg-empty.XXXXXX";
        int efd = mkstemp(epath);
        assert(efd >= 0);
        close(efd);
        fd = connect_loopback_port(port);
        assert(fd >= 0);
        req = std::string("GET /v1/pull_stream?path=") + epath +
              " HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n";
        assert(send_all_sock(fd, req.data(), req.size()));
        resp = recv_all_http(fd);
        close(fd);
        unlink(epath);
        sep = resp.find("\r\n\r\n");
        assert(sep != std::string::npos && resp.find("Content-Length: 0\r\n") != std::string::npos);
        assert(resp.size() == sep + 4);
    }

    // 3d. Stalled /stream client never stalls fast /stream client or REST
    {
        const char *sreq = "GET /stream HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";
        int stalled = connect_loopback_port(port);
        int tiny = 4096;
        setsockopt(stalled, SOL_SOCKET, SO_RCVBUF, &tiny, sizeof(tiny));
        assert(send_all_sock(stalled, sreq, strlen(sreq)));

        int fast = connect_loopback_port(port);
        assert(send_all_sock(fast, sreq, strlen(sreq)));
        usleep(40000);

        std::atomic<bool> stop{false};
        std::atomic<uint64_t> fast_rx{0};
        std::thread reader([&] {
            uint8_t buf[32768];
            struct timeval tv = {0, 100000};
            setsockopt(fast, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
            while (!stop.load()) {
                ssize_t r = recv(fast, buf, sizeof(buf), 0);
                if (r > 0) fast_rx.fetch_add((uint64_t)r);
                else if (r == 0) break;
            }
        });

        std::vector<uint8_t> frame(16384, 0x55);
        for (int i = 0; i < 200; i++) {
            rctl_http_push_au(srv, frame.data(), frame.size(), (i % 30 == 0), (uint64_t)i * 16667ULL);
            usleep(200);
        }

        auto t0 = std::chrono::steady_clock::now();
        send_raw_expect("GET /v1/ping HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n", "200 OK");
        auto ping_ms = std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - t0).count();
        assert(ping_ms < 500);

        usleep(50000);
        stop = true;
        shutdown(fast, SHUT_RDWR); close(fast);
        shutdown(stalled, SHUT_RDWR); close(stalled);
        reader.join();
        assert(fast_rx.load() > 1024 * 1024);
    }

    rctl_http_stop(srv);
    puts("[PASS] http server regression (concurrency, framing, sendfile, slow sub, clean stop)");
}

// ============================================================================
// 4. LocalAccess regression: 0600 permissions + concurrent thread safety
// ============================================================================
static void test_local_access_regression() {
    NSString *plistPath = @"/tmp/rctl-reg-local-access.plist";
    unlink(plistPath.fileSystemRepresentation);
    NSDictionary *initial = @{
        @"Enabled": @YES,
        @"RelayURL": @"wss://relay.example",
        @"DeviceSecret": @"0123456789abcdef0123456789abcdef",
        @"LocalAccessEnabled": @YES,
    };
    assert([initial writeToFile:plistPath atomically:YES]);
    chmod(plistPath.fileSystemRepresentation, 0644); // simulate legacy overly broad perms

    char err[128] = {};
    assert(rctl_local_access_set_enabled(false, err, sizeof(err)));
    struct stat st = {};
    assert(stat(plistPath.fileSystemRepresentation, &st) == 0);
    assert((st.st_mode & 0777) == 0600);
    assert(!rctl_local_access_enabled());

    std::atomic<bool> stop{false};
    std::thread reader([&] {
        while (!stop.load()) (void)rctl_local_access_enabled();
    });
    for (int i = 0; i < 30; i++) {
        assert(rctl_local_access_set_enabled((i & 1) == 0, err, sizeof(err)));
        assert(stat(plistPath.fileSystemRepresentation, &st) == 0);
        assert((st.st_mode & 0777) == 0600);
    }
    stop = true;
    reader.join();
    unlink(plistPath.fileSystemRepresentation);
    puts("[PASS] local access regression (0600 atomic write + thread safety)");
}

// ============================================================================
// 5. MpegTsRecorder regression: exact 188B alignment + boundary sizes + 33b PTS
// ============================================================================
static void test_mpegts_regression() {
    char path[] = "/tmp/rctl-reg-ts.XXXXXX";
    int fd = mkstemp(path);
    assert(fd >= 0);
    close(fd);

    rctl_ts_recorder *rec = rctl_ts_recorder_open(path);
    assert(rec != nullptr);
    const std::vector<size_t> sizes = {1, 10, 176, 177, 183, 184, 185, 368, 65536};
    uint64_t base_pts = 95443717600ULL; // near 33-bit 90kHz PTS wraparound!
    for (size_t i = 0; i < sizes.size(); i++) {
        std::vector<uint8_t> au(4 + sizes[i], 0x22);
        au[0] = 0; au[1] = 0; au[2] = 0; au[3] = 1;
        au[4] = (i == 0) ? 0x65 : 0x41;
        assert(rctl_ts_recorder_write(rec, au.data(), au.size(), i == 0, base_pts + i * 33333ULL));
    }
    rctl_ts_recorder_close(rec);

    FILE *f = fopen(path, "rb");
    assert(f != nullptr);
    fseek(f, 0, SEEK_END);
    long sz = ftell(f);
    fseek(f, 0, SEEK_SET);
    assert(sz > 0 && (sz % 188) == 0);
    std::vector<uint8_t> data((size_t)sz);
    assert(fread(data.data(), 1, data.size(), f) == data.size());
    fclose(f);
    unlink(path);

    int pat_cnt = 0, pmt_cnt = 0, vid_cnt = 0;
    for (size_t off = 0; off < data.size(); off += 188) {
        assert(data[off] == 0x47);
        uint16_t pid = (uint16_t)(((data[off + 1] & 0x1F) << 8) | data[off + 2]);
        if (pid == 0x0000) pat_cnt++;
        else if (pid == 0x0100) pmt_cnt++;
        else if (pid == 0x0101) vid_cnt++;
        else assert(false);
    }
    assert(pat_cnt >= 1 && pmt_cnt >= 1 && vid_cnt > 350);
    puts("[PASS] mpegts regression (188B sync, boundary payloads, 33-bit PTS wrap)");
}

// ============================================================================
// 6. CameraIngest loopback HELLO + VIDEO stream regression
// ============================================================================
static uint64_t reg_hton64(uint64_t v) {
    return ((uint64_t)htonl((uint32_t)(v & 0xffffffffULL)) << 32) | htonl((uint32_t)(v >> 32));
}

static void test_camera_ingest_regression() {
    g_cam_frames = 0;
    assert(rctl_camera_ingest_start());
    uint64_t gen = rctl_camera_set_enabled(true, 1, 15, 1500000);

    int fd = connect_loopback_port(RCTL_CAMERA_INGEST_PORT);
    assert(fd >= 0);

    const char *owner = "com.example.camtest";
    rctl_camera_header hello = {};
    hello.magic_be = htonl(RCTL_CAMERA_MAGIC);
    hello.version = RCTL_CAMERA_VERSION;
    hello.type = RCTL_CAMERA_MSG_HELLO;
    hello.flags_be = htons(0);
    hello.length_be = htonl((uint32_t)strlen(owner));
    hello.pts_us_be = reg_hton64(0);
    hello.generation_be = reg_hton64(gen);
    assert(send_all_sock(fd, &hello, sizeof(hello)));
    assert(send_all_sock(fd, owner, strlen(owner)));

    for (int i = 0; i < 2; i++) {
        uint8_t au[64];
        memset(au, 0x33, sizeof(au));
        au[0] = 0; au[1] = 0; au[2] = 0; au[3] = 1;
        au[4] = (i == 0) ? 0x65 : 0x41;
        rctl_camera_header hdr = {};
        hdr.magic_be = htonl(RCTL_CAMERA_MAGIC);
        hdr.version = RCTL_CAMERA_VERSION;
        hdr.type = RCTL_CAMERA_MSG_VIDEO;
        hdr.flags_be = htons((i == 0) ? RCTL_CAMERA_FLAG_KEYFRAME : 0);
        hdr.length_be = htonl((uint32_t)sizeof(au));
        hdr.pts_us_be = reg_hton64((uint64_t)(i + 1) * 33333ULL);
        hdr.generation_be = reg_hton64(gen);
        assert(send_all_sock(fd, &hdr, sizeof(hdr)));
        assert(send_all_sock(fd, au, sizeof(au)));
    }

    auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
    while (g_cam_frames.load() < 2 && std::chrono::steady_clock::now() < deadline) usleep(10000);
    assert(g_cam_frames.load() == 2);

    close(fd);
    (void)rctl_camera_set_enabled(false, 1, 15, 1500000);
    puts("[PASS] camera ingest regression (loopback HELLO + VIDEO + clean disable)");
}

// ============================================================================
// 7. MediaLibrary ASCII & UTF-8 search + pagination regression
// ============================================================================
static void test_media_search_regression() {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *base = @"/tmp/rctl-reg-media";
    [fm removeItemAtPath:base error:nil];
    NSString *dcim = [base stringByAppendingPathComponent:@"root/DCIM/100APPLE"];
    NSString *photoData = [base stringByAppendingPathComponent:@"root/PhotoData"];
    assert([fm createDirectoryAtPath:dcim withIntermediateDirectories:YES attributes:nil error:nil]);
    assert([fm createDirectoryAtPath:photoData withIntermediateDirectories:YES attributes:nil error:nil]);

    const char *names[] = {"IMG_0001.JPG", "Cafe_Alpha.JPG", "Caf\xC3\xA9_Beta.JPG", "CLIP_0009.MOV"};
    for (int i = 0; i < 4; i++) {
        NSString *p = [dcim stringByAppendingPathComponent:[NSString stringWithUTF8String:names[i]]];
        assert([@"fakebytes" writeToFile:p atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    }
    // Create a valid empty Photos.sqlite so MediaLibrary fails closed safely
    // when missing, and exercises the POSIX DCIM fallback scan when present.
    sqlite3 *db = nullptr;
    NSString *dbPath = [photoData stringByAppendingPathComponent:@"Photos.sqlite"];
    assert(sqlite3_open(dbPath.fileSystemRepresentation, &db) == SQLITE_OK);
    const char *schema =
        "CREATE TABLE ZASSET ("
        "ZDIRECTORY TEXT, ZFILENAME TEXT, ZKIND INTEGER, ZDATECREATED REAL, ZADDEDDATE REAL,"
        "ZWIDTH INTEGER, ZHEIGHT INTEGER, ZDURATION REAL, ZTRASHEDSTATE INTEGER,"
        "ZHIDDEN INTEGER, ZVISIBILITYSTATE INTEGER, ZUUID TEXT);";
    assert(sqlite3_exec(db, schema, nullptr, nullptr, nullptr) == SQLITE_OK);
    sqlite3_close(db);

    int st = 200, out_len = 0;
    const char *ctype = nullptr;
    char *all = rctl_media_handle("/v1/media", "limit=10", nullptr, 0, &st, &out_len, &ctype);
    assert(st == 200 && all && strstr(all, "\"total\":4"));
    free(all);

    // ASCII case-insensitive search fast-path
    st = 200;
    char *q1 = rctl_media_handle("/v1/media", "q=cafe_alpha", nullptr, 0, &st, &out_len, &ctype);
    assert(st == 200 && q1 && strstr(q1, "\"total\":1") && strstr(q1, "Cafe_Alpha.JPG"));
    free(q1);

    // Non-ASCII UTF-8 search fallback (percent-encoded "CAFÉ")
    st = 200;
    char *q2 = rctl_media_handle("/v1/media", "q=CAF%C3%89", nullptr, 0, &st, &out_len, &ctype);
    assert(st == 200 && q2 && strstr(q2, "\"total\":1") && strstr(q2, "_Beta.JPG"));
    free(q2);

    // Video type filter
    st = 200;
    char *q3 = rctl_media_handle("/v1/media", "type=video", nullptr, 0, &st, &out_len, &ctype);
    assert(st == 200 && q3 && strstr(q3, "\"total\":1") && strstr(q3, "CLIP_0009.MOV"));
    free(q3);

    rctl_media_guest_invalidate();
    [fm removeItemAtPath:base error:nil];
    puts("[PASS] media library search & DCIM fallback regression (ASCII + UTF-8)");
}

// ============================================================================
// 7. DestructiveActions concurrency regression (for TSan)
// ============================================================================
static void test_destructive_concurrency() {
    std::vector<std::thread> threads;
    for (int t = 0; t < 4; t++) {
        threads.emplace_back([t] {
            for (int i = 0; i < 40; i++) {
                char target[64];
                snprintf(target, sizeof(target), "/tmp/rctl-test-%d-%d.txt", t, i);
                int st = 0;
                char *issued = rctl_destructive_issue("file_delete", target, &st);
                assert(st == 200 && issued != nullptr);
                // Extract token
                const char *tp = strstr(issued, "\"token\":\"");
                assert(tp != nullptr);
                tp += 9;
                const char *te = strchr(tp, '"');
                assert(te != nullptr);
                std::string tok(tp, (size_t)(te - tp));
                free(issued);

                char reason[128] = {};
                assert(rctl_destructive_consume("file_delete", target, tok.c_str(), &st, reason, sizeof(reason)));
                // Replay must fail closed
                assert(!rctl_destructive_consume("file_delete", target, tok.c_str(), &st, reason, sizeof(reason)));
            }
        });
    }
    for (auto &th : threads) th.join();
    puts("[PASS] destructive actions concurrency regression");
}

int main() {
    @autoreleasepool {
        signal(SIGPIPE, SIG_IGN);
        test_ipc_regression();
        test_term_regression();
        test_http_server_regression();
        test_local_access_regression();
        test_mpegts_regression();
        test_camera_ingest_regression();
        test_media_search_regression();
        test_destructive_concurrency();
        puts("ALL DAEMON REGRESSION TESTS PASSED!");
    }
    return 0;
}
