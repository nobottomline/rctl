// Comprehensive regression, security, concurrency, and lifecycle tests for
// device-daemon components (Ipc, Term, HttpStreamServer, LocalAccess,
// MpegTsRecorder, CameraIngest, MediaLibrary, DestructiveActions).
// Run under -O2, ASan+UBSan, and TSan.

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#include "ipc/Ipc.h"
#include "net/HttpHeaders.h"
#include "net/HttpStreamServer.h"
#include "net/AtomicFileWrite.h"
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
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <sys/time.h>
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

#define CHECK(cond)                                                              \
    do {                                                                         \
        if (!(cond)) {                                                           \
            fprintf(stderr, "CHECK failed (%s:%d): %s\n", __FILE__, __LINE__,    \
                    #cond);                                                      \
            abort();                                                             \
        }                                                                        \
    } while (0)

#ifndef RCTL_RELAY_CONFIG_PLIST
#define RCTL_RELAY_CONFIG_PLIST @"/tmp/rctl-reg-local-access.plist"
#endif
#ifndef RCTL_MEDIA_ROOT
#define RCTL_MEDIA_ROOT "/tmp/rctl-reg-media/root"
#endif

static std::string g_tmp_dir;

static std::string make_tmp_path(const char *leaf) {
    return g_tmp_dir + "/" + leaf;
}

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
    std::string sock_path_str = make_tmp_path("ipc.sock");
    const char *sock_path = sock_path_str.c_str();
    unlink(sock_path);

    rctl_ipc_server *srv = rctl_ipc_listen(sock_path);
    CHECK(srv != nullptr);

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
    CHECK(cli != nullptr);

    // Overflow guard on rctl_ipc_send_prefixed must fail closed without sending
    uint8_t dummy[16] = {};
    CHECK(!rctl_ipc_send_prefixed(cli, RCTL_MSG_VIDEO, 0x01, dummy, UINT32_MAX));

    for (size_t idx = 0; idx < sizes.size(); idx++) {
        std::vector<uint8_t> payload(sizes[idx]);
        for (size_t i = 0; i < payload.size(); i++) payload[i] = (uint8_t)((i * 31 + idx) & 0xFF);
        CHECK(rctl_ipc_send(cli, (uint8_t)(0x10 + idx), payload.empty() ? nullptr : payload.data(), (uint32_t)payload.size()));
    }

    std::vector<uint8_t> body(1000);
    for (int i = 0; i < 1000; i++) body[i] = (uint8_t)(i & 0xFF);
    CHECK(rctl_ipc_send_prefixed(cli, RCTL_MSG_VIDEO, 0xA5, body.data(), (uint32_t)body.size()));

    rctl_ipc_close(cli);
    server_thread.join();
    CHECK(ok.load());

    rctl_ipc_server_close(srv);
    CHECK(access(sock_path, F_OK) != 0);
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
        CHECK(socketpair(AF_UNIX, SOCK_STREAM, 0, fds) == 0);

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
        CHECK(captured.find("101 Switching Protocols") != std::string::npos);

        // Send binary resize [2][cols_be16][rows_be16] + binary input [1][cmd]
        uint8_t resize[5] = {2, 0, 80, 0, 24};
        CHECK(send_ws_masked_frame(fds[1], 0x2, resize, sizeof(resize)));
        const char *cmd = "\x01" "echo RCTL_TERM_OK_42\n";
        CHECK(send_ws_masked_frame(fds[1], 0x2, cmd, strlen(cmd)));
        // Send ping to exercise pong path
        const char *ping = "hi";
        CHECK(send_ws_masked_frame(fds[1], 0x9, ping, strlen(ping)));

        // Read until we see RCTL_TERM_OK_42 (bounded 3s)
        auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(3);
        while (std::chrono::steady_clock::now() < deadline &&
               captured.find("RCTL_TERM_OK_42") == std::string::npos) {
            ssize_t r = recv(fds[1], buf, sizeof(buf), 0);
            if (r > 0) captured.append(buf, (size_t)r);
            else if (r == 0) break;
        }
        CHECK(captured.find("RCTL_TERM_OK_42") != std::string::npos);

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
    CHECK(zombie <= 0);
    puts("[PASS] term regression (0 stack UAF, 0 zombies)");
}

// ============================================================================
// 3. HttpStreamServer regression: concurrency, framing, file streaming, slow sub
// ============================================================================
struct CamSync {
    std::mutex mtx;
    std::condition_variable cv;
    bool uploaded = false;
    int waiting = 0;
};
static CamSync g_cam_sync;

static char *reg_rest_handler(void *, const char *, const char *, const char *path,
                              const char *query, const char *body, int body_len, int *status,
                              int *, const char **) {
    *status = 200;
    if (!strcmp(path, "/v1/ping")) return strdup("{\"ok\":true}");
    if (!strcmp(path, "/v1/push")) {
        const char *p = query ? strstr(query, "path=") : nullptr;
        if (!p || (p != query && p[-1] != '&')) {
            *status = 400;
            return strdup("{\"error\":\"path required\"}");
        }
        const char *val = p + 5;
        const char *end = strchr(val, '&');
        std::string target = end ? std::string(val, (size_t)(end - val)) : std::string(val);
        const auto rc = rctl::fs::atomicWriteFile(target.c_str(), body, body_len > 0 ? (size_t)body_len : 0);
        if (rc == rctl::fs::AtomicWriteStatus::CannotOpen) { *status = 500; return strdup("{\"error\":\"cannot write\"}"); }
        if (rc != rctl::fs::AtomicWriteStatus::Ok) { *status = 500; return strdup("{\"error\":\"write failed\"}"); }
        char out[96];
        snprintf(out, sizeof(out), "{\"ok\":true,\"bytes\":%d}", body_len);
        return strdup(out);
    }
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
    CHECK(srv != nullptr);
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
                CHECK(fd >= 0);
                const char *req = "GET /v1/slow_camera HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n";
                CHECK(send_all_sock(fd, req, strlen(req)));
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
            CHECK(g_cam_sync.cv.wait_for(lk, std::chrono::seconds(2), [] { return g_cam_sync.waiting == 4; }));
        }
        int ufd = connect_loopback_port(port);
        CHECK(ufd >= 0);
        const char *up = "POST /v1/cam_upload HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 4\r\nConnection: close\r\n\r\nJPEG";
        CHECK(send_all_sock(ufd, up, strlen(up)));
        std::string uresp = recv_all_http(ufd);
        close(ufd);
        CHECK(uresp.find("200 OK") != std::string::npos);
        for (auto &t : cam_threads) t.join();
        CHECK(ok_cams.load() == 4);
    }

    // 3b. Framing & WS Origin security enforcement
    auto send_raw_expect = [&](const char *req, const char *expect_status) {
        int fd = connect_loopback_port(port);
        CHECK(fd >= 0);
        CHECK(send_all_sock(fd, req, strlen(req)));
        std::string resp = recv_all_http(fd);
        close(fd);
        if (resp.find(expect_status) == std::string::npos) {
            fprintf(stderr, "Expected '%s', got:\n%s\n", expect_status, resp.c_str());
            CHECK(false);
        }
    };
    send_raw_expect("POST /v1/ping HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 2\r\nContent-Length: 2\r\n\r\nhi", "400 Bad Request");
    send_raw_expect("POST /v1/ping HTTP/1.1\r\nHost: 127.0.0.1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n", "400 Bad Request");
    send_raw_expect("POST /v1/ping HTTP/1.1\r\nHost: 127.0.0.1\r\nBadHeaderLine\r\nContent-Length: 0\r\n\r\n", "400 Bad Request");
    send_raw_expect("POST /v1/ping HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 99999999\r\n\r\n", "413 Payload Too Large");
    send_raw_expect("GET /ws/term HTTP/1.1\r\nHost: 127.0.0.1:48188\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nOrigin: https://evil.example\r\n\r\n", "403 Forbidden");
    send_raw_expect("GET /v1/pull_stream?path=%00bad HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", "400 Bad Request");
    send_raw_expect("GET /v1/pull_stream?path=/tmp/rctl-definitely-missing-file-xyz HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", "404 Not Found");

    // 3b2. Embedded NUL byte smuggling (both single-recv and split-recv) must fail closed,
    // while binary POST bodies containing NUL bytes AFTER \r\n\r\n remain valid.
    {
        // Split-recv NUL inside Content-Type header
        int fd = connect_loopback_port(port);
        CHECK(fd >= 0);
        const char part1[] = "POST /v1/ping HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\0AAAA";
        const char part2[] = "\r\nContent-Length: 2\r\n\r\n{}";
        CHECK(send_all_sock(fd, part1, sizeof(part1) - 1));
        usleep(10000);
        (void)send_all_sock(fd, part2, sizeof(part2) - 1);
        std::string resp = recv_all_http(fd);
        close(fd);
        CHECK(resp.find("400 Bad Request") != std::string::npos);

        // Single-recv NUL inside header block
        fd = connect_loopback_port(port);
        CHECK(fd >= 0);
        const char single_nul[] = "POST /v1/ping HTTP/1.1\r\nHost: 127.0.0.1\r\nX-A: b\0c\r\nContent-Length: 2\r\n\r\n{}";
        CHECK(send_all_sock(fd, single_nul, sizeof(single_nul) - 1));
        resp = recv_all_http(fd);
        close(fd);
        CHECK(resp.find("400 Bad Request") != std::string::npos);

        // Binary POST body with NUL bytes after \r\n\r\n must succeed
        fd = connect_loopback_port(port);
        CHECK(fd >= 0);
        const char bin_post[] = "POST /v1/ping HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 4\r\n\r\n\xFF\x00\xD8\x00";
        CHECK(send_all_sock(fd, bin_post, sizeof(bin_post) - 1));
        resp = recv_all_http(fd);
        close(fd);
        CHECK(resp.find("200 OK") != std::string::npos);

        // Direct header API NUL rejection
        const char hdr_nul[] = "POST /v1/ping HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: a\0b\r\n\r\n";
        const char *hend = hdr_nul + sizeof(hdr_nul) - 5;
        CHECK(!rctl_http_fields_valid(hdr_nul, hend));
        rctl_http_post_headers ph;
        CHECK(!rctl_http_parse_post_headers(hdr_nul, hend, &ph));
    }

    // 3b3. Worker pool stranding regression: burst 2 concurrent blocking/unblocking
    // connections against a fresh 1-warm-worker server across 20 trials.
    {
        const int burst_port = port + 1;
        rctl_http_server *bsrv = rctl_http_start(burst_port, true);
        CHECK(bsrv != nullptr);
        rctl_http_set_rest(bsrv, reg_rest_handler, nullptr);
        usleep(20000);
        // Warm exactly 1 worker
        {
            int wfd = connect_loopback_port(burst_port);
            CHECK(wfd >= 0);
            const char *ping = "GET /v1/ping HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n";
            CHECK(send_all_sock(wfd, ping, strlen(ping)));
            CHECK(recv_all_http(wfd).find("200 OK") != std::string::npos);
            close(wfd);
        }
        usleep(20000);
        for (int trial = 0; trial < 20; trial++) {
            {
                std::lock_guard<std::mutex> lk(g_cam_sync.mtx);
                g_cam_sync.uploaded = false;
                g_cam_sync.waiting = 0;
            }
            int f1 = connect_loopback_port(burst_port);
            int f2 = connect_loopback_port(burst_port);
            CHECK(f1 >= 0 && f2 >= 0);
            struct timeval tv = {1, 0};
            setsockopt(f1, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
            setsockopt(f2, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
            const char *req1 = "GET /v1/slow_camera HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n";
            const char *req2 = "POST /v1/cam_upload HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 4\r\nConnection: close\r\n\r\nJPEG";
            CHECK(send_all_sock(f1, req1, strlen(req1)));
            CHECK(send_all_sock(f2, req2, strlen(req2)));
            std::string r2 = recv_all_http(f2);
            std::string r1 = recv_all_http(f1);
            close(f1);
            close(f2);
            CHECK(r2.find("200 OK") != std::string::npos);
            CHECK(r1.find("captured") != std::string::npos);
        }
        rctl_http_stop(bsrv);
    }

    // 3c. Bounded file streaming download exact byte integrity (non-page-aligned 3 MiB + 137B & 0B)
    {
        std::string fpath_str = make_tmp_path("dl.bin");
        const char *fpath = fpath_str.c_str();
        int tmpfd = open(fpath, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
        CHECK(tmpfd >= 0);
        const size_t sz = (3u << 20) + 137;
        std::vector<uint8_t> expected(sz);
        for (size_t i = 0; i < sz; i++) expected[i] = (uint8_t)((i * 131 + 7) & 0xFF);
        CHECK(write(tmpfd, expected.data(), expected.size()) == (ssize_t)expected.size());
        close(tmpfd);

        int fd = connect_loopback_port(port);
        CHECK(fd >= 0);
        std::string req = std::string("GET /v1/pull_stream?path=") + fpath +
                          " HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n";
        CHECK(send_all_sock(fd, req.data(), req.size()));
        std::string resp = recv_all_http(fd);
        close(fd);
        unlink(fpath);

        size_t sep = resp.find("\r\n\r\n");
        CHECK(sep != std::string::npos);
        CHECK(resp.find("200 OK") != std::string::npos);
        std::string body = resp.substr(sep + 4);
        CHECK(body.size() == expected.size());
        CHECK(memcmp(body.data(), expected.data(), expected.size()) == 0);

        // 0-byte empty file
        std::string epath_str = make_tmp_path("empty.bin");
        const char *epath = epath_str.c_str();
        int efd = open(epath, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
        CHECK(efd >= 0);
        close(efd);
        fd = connect_loopback_port(port);
        CHECK(fd >= 0);
        req = std::string("GET /v1/pull_stream?path=") + epath +
              " HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n";
        CHECK(send_all_sock(fd, req.data(), req.size()));
        resp = recv_all_http(fd);
        close(fd);
        unlink(epath);
        sep = resp.find("\r\n\r\n");
        CHECK(sep != std::string::npos && resp.find("Content-Length: 0\r\n") != std::string::npos);
        CHECK(resp.size() == sep + 4);
    }

    // 3c2. Legacy /v1/pull streams through bounded writev/read while preserving
    // its 64 MiB limit, status codes, JSON error bodies, and response headers.
    {
        auto pull_expect = [&](const std::string &target, const char *expect_status, const char *expect_body) {
            int fd = connect_loopback_port(port);
            CHECK(fd >= 0);
            std::string req = "GET " + target + " HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n";
            CHECK(send_all_sock(fd, req.data(), req.size()));
            std::string resp = recv_all_http(fd);
            close(fd);
            size_t sep = resp.find("\r\n\r\n");
            CHECK(sep != std::string::npos);
            CHECK(resp.find(expect_status) != std::string::npos);
            CHECK(resp.substr(0, sep).find("Content-Type: application/json\r\n") != std::string::npos);
            CHECK(resp.substr(sep + 4) == expect_body);
        };

        pull_expect("/v1/pull", "400 Bad Request", "{\"error\":\"path required\"}");
        pull_expect("/v1/pull?other=1", "400 Bad Request", "{\"error\":\"path required\"}");
        pull_expect("/v1/pull?path=%00bad", "400 Bad Request", "{\"error\":\"invalid path\"}");
        pull_expect("/v1/pull?path=%2", "400 Bad Request", "{\"error\":\"invalid path\"}");
        pull_expect("/v1/pull?path=/tmp/rctl-definitely-missing-file-xyz", "404 Not Found", "{\"error\":\"not found\"}");
        pull_expect("/v1/pull?path=" + g_tmp_dir, "400 Bad Request", "{\"error\":\"is a directory\"}");

        // Unreadable regular file -> 500 cannot open (when running non-root)
        if (geteuid() != 0) {
            std::string noaccess = make_tmp_path("pull-noaccess.bin");
            int nfd = open(noaccess.c_str(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0000);
            CHECK(nfd >= 0);
            close(nfd);
            pull_expect("/v1/pull?path=" + noaccess, "500 Internal Server Error", "{\"error\":\"cannot open\"}");
            chmod(noaccess.c_str(), 0600);
            unlink(noaccess.c_str());
        }

        // Non-regular FIFO must fail fast without blocking on open()
        std::string fifo_path = make_tmp_path("pull.fifo");
        CHECK(mkfifo(fifo_path.c_str(), 0600) == 0);
        pull_expect("/v1/pull?path=" + fifo_path, "400 Bad Request", "{\"error\":\"not a regular file\"}");
        pull_expect("/v1/pull_stream?path=" + fifo_path, "400 Bad Request", "{\"error\":\"not a regular file\"}");
        unlink(fifo_path.c_str());

        // > 64 MiB rejected with exact status and error body before reading
        std::string big_path = make_tmp_path("pull-over64m.bin");
        int bfd = open(big_path.c_str(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
        CHECK(bfd >= 0);
        CHECK(ftruncate(bfd, (off_t)(64 << 20) + 1) == 0);
        close(bfd);
        pull_expect("/v1/pull?path=" + big_path, "400 Bad Request", "{\"error\":\"too large (>64MB)\"}");
        unlink(big_path.c_str());

        // Multi-chunk binary file (3 MiB + 137 B): exact bytes, octet-stream, no Content-Disposition
        std::string fpath_str = make_tmp_path("pull-dl.bin");
        int tmpfd = open(fpath_str.c_str(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
        CHECK(tmpfd >= 0);
        const size_t sz = (3u << 20) + 137;
        std::vector<uint8_t> expected(sz);
        for (size_t i = 0; i < sz; i++) expected[i] = (uint8_t)((i * 97 + 13) & 0xFF);
        CHECK(write(tmpfd, expected.data(), expected.size()) == (ssize_t)expected.size());
        close(tmpfd);

        int fd = connect_loopback_port(port);
        CHECK(fd >= 0);
        std::string req = "GET /v1/pull?path=" + fpath_str + " HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n";
        CHECK(send_all_sock(fd, req.data(), req.size()));
        std::string resp = recv_all_http(fd);
        close(fd);
        unlink(fpath_str.c_str());

        size_t sep = resp.find("\r\n\r\n");
        CHECK(sep != std::string::npos);
        std::string hdrs = resp.substr(0, sep);
        CHECK(hdrs.find("HTTP/1.1 200 OK\r\n") == 0);
        CHECK(hdrs.find("Content-Type: application/octet-stream\r\n") != std::string::npos);
        CHECK(hdrs.find("Content-Length: " + std::to_string(sz) + "\r\n") != std::string::npos);
        CHECK(hdrs.find("Content-Disposition:") == std::string::npos);
        std::string body = resp.substr(sep + 4);
        CHECK(body.size() == expected.size());
        CHECK(memcmp(body.data(), expected.data(), expected.size()) == 0);

        // 0-byte empty file on /v1/pull
        std::string epath = make_tmp_path("pull-empty.bin");
        int efd = open(epath.c_str(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
        CHECK(efd >= 0);
        close(efd);
        fd = connect_loopback_port(port);
        CHECK(fd >= 0);
        req = "GET /v1/pull?path=" + epath + " HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n";
        CHECK(send_all_sock(fd, req.data(), req.size()));
        resp = recv_all_http(fd);
        close(fd);
        unlink(epath.c_str());
        sep = resp.find("\r\n\r\n");
        CHECK(sep != std::string::npos);
        CHECK(resp.find("HTTP/1.1 200 OK\r\n") == 0);
        CHECK(resp.substr(0, sep).find("Content-Type: application/octet-stream\r\n") != std::string::npos);
        CHECK(resp.substr(0, sep).find("Content-Length: 0\r\n") != std::string::npos);
        CHECK(resp.size() == sep + 4);

        // Exact 64 MiB boundary streams cleanly in bounded chunks
        std::string max_path = make_tmp_path("pull-exact64m.bin");
        int mfd = open(max_path.c_str(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
        CHECK(mfd >= 0);
        const off_t exact64m = (off_t)(64 << 20);
        CHECK(ftruncate(mfd, exact64m) == 0);
        // Stamp last byte so we prove EOF byte arrived intact
        uint8_t tail_byte = 0xA7;
        CHECK(pwrite(mfd, &tail_byte, 1, exact64m - 1) == 1);
        close(mfd);

        fd = connect_loopback_port(port);
        CHECK(fd >= 0);
        req = "GET /v1/pull?path=" + max_path + " HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n";
        CHECK(send_all_sock(fd, req.data(), req.size()));
        std::string hdr_buf;
        uint64_t body_bytes = 0;
        uint8_t last_seen = 0;
        bool parsed_hdr = false;
        char chunk[32768];
        for (;;) {
            ssize_t r = recv(fd, chunk, sizeof(chunk), 0);
            if (r < 0 && errno == EINTR) continue;
            if (r <= 0) break;
            if (!parsed_hdr) {
                hdr_buf.append(chunk, (size_t)r);
                size_t hsep = hdr_buf.find("\r\n\r\n");
                if (hsep != std::string::npos) {
                    parsed_hdr = true;
                    CHECK(hdr_buf.find("HTTP/1.1 200 OK\r\n") == 0);
                    CHECK(hdr_buf.substr(0, hsep).find("Content-Length: 67108864\r\n") != std::string::npos);
                    size_t rem_len = hdr_buf.size() - (hsep + 4);
                    if (rem_len > 0) {
                        body_bytes += rem_len;
                        last_seen = (uint8_t)hdr_buf.back();
                    }
                    hdr_buf.clear();
                }
            } else {
                body_bytes += (uint64_t)r;
                last_seen = (uint8_t)chunk[r - 1];
            }
        }
        close(fd);
        unlink(max_path.c_str());
        CHECK(parsed_hdr && body_bytes == (uint64_t)exact64m && last_seen == tail_byte);

        // End-to-end HTTP POST /v1/push with binary NUL bytes
        std::string push_path = make_tmp_path("http-push.bin");
        const char push_payload[] = { '\x01', '\x00', '\xFF', '\x42', '\x00', '\x7F' };
        std::string push_hdr = "POST /v1/push?path=" + push_path +
            " HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 6\r\nConnection: close\r\n\r\n";
        fd = connect_loopback_port(port);
        CHECK(fd >= 0);
        CHECK(send_all_sock(fd, push_hdr.data(), push_hdr.size()));
        CHECK(send_all_sock(fd, push_payload, sizeof(push_payload)));
        resp = recv_all_http(fd);
        close(fd);
        CHECK(resp.find("HTTP/1.1 200 OK\r\n") == 0);
        CHECK(resp.find("{\"ok\":true,\"bytes\":6}") != std::string::npos);
        int pfd = open(push_path.c_str(), O_RDONLY | O_CLOEXEC);
        CHECK(pfd >= 0);
        char readback[16] = {};
        CHECK(read(pfd, readback, sizeof(readback)) == (ssize_t)sizeof(push_payload));
        close(pfd);
        CHECK(memcmp(readback, push_payload, sizeof(push_payload)) == 0);
        unlink(push_path.c_str());
        send_raw_expect("POST /v1/push HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 0\r\n\r\n", "400 Bad Request");
    }

    // 3d. Stalled /stream client never stalls fast /stream client or REST
    {
        const char *sreq = "GET /stream HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";
        int stalled = connect_loopback_port(port);
        int tiny = 4096;
        setsockopt(stalled, SOL_SOCKET, SO_RCVBUF, &tiny, sizeof(tiny));
        CHECK(send_all_sock(stalled, sreq, strlen(sreq)));

        int fast = connect_loopback_port(port);
        CHECK(send_all_sock(fast, sreq, strlen(sreq)));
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
        CHECK(ping_ms < 500);

        usleep(50000);
        stop = true;
        shutdown(fast, SHUT_RDWR); close(fast);
        shutdown(stalled, SHUT_RDWR); close(stalled);
        reader.join();
        CHECK(fast_rx.load() > 1024 * 1024);
    }

    // 3e. Atomic /stream registration: concurrent signal_reset + set_orientation
    // must never drop a reset or orientation update in the connect window.
    {
        // Wait for previous subscribers to fully disconnect so keyframe state is clean.
        auto idle_deadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
        while (rctl_http_has_clients(srv) && std::chrono::steady_clock::now() < idle_deadline) {
            uint8_t probe[16] = {0, 0, 0, 1, 0x65};
            rctl_http_push_au(srv, probe, sizeof(probe), true, 1);
            usleep(5000);
        }
        const char *sreq = "GET /stream HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";
        std::vector<uint8_t> kf(256, 0x65);
        kf[0] = 0; kf[1] = 0; kf[2] = 0; kf[3] = 1;
        for (int trial = 0; trial < 20; trial++) {
            const int init_orient = (trial % 2 == 0) ? 1 : 2;
            const int target_orient = (trial % 2 == 0) ? 3 : 4;
            rctl_http_set_orientation(srv, init_orient);
            rctl_http_push_au(srv, kf.data(), kf.size(), true, (uint64_t)(trial + 1) * 1000ULL);

            int fd = connect_loopback_port(port);
            CHECK(fd >= 0);
            struct timeval tv = {0, 80000};
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

            std::thread mutator([&] {
                usleep((useconds_t)((trial % 5) * 100));
                rctl_http_signal_reset(srv);
                rctl_http_set_orientation(srv, target_orient);
            });
            CHECK(send_all_sock(fd, sreq, strlen(sreq)));

            // Read HTTP headers + chunked frames until post_kf (clen == 5+8+32) arrives.
            std::string raw;
            char buf[4096];
            mutator.join();
            // Push a post-reset marker frame so the stream flushes everything cleanly.
            uint8_t post_kf[32] = {0, 0, 0, 1, 0x65, 0xAA, 0xBB, 0xCC};
            rctl_http_push_au(srv, post_kf, sizeof(post_kf), true, 999999ULL);
            bool saw_pre_reset_kf = false;
            bool saw_reset = false;
            bool saw_post_kf = false;
            int last_orient = -1;
            auto rdeadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(500);
            while (std::chrono::steady_clock::now() < rdeadline && !saw_post_kf) {
                ssize_t r = recv(fd, buf, sizeof(buf), 0);
                if (r > 0) {
                    raw.append(buf, (size_t)r);
                } else if (r == 0) {
                    break;
                }
                size_t sep = raw.find("\r\n\r\n");
                if (sep == std::string::npos) continue;
                size_t pos = sep + 4;
                saw_pre_reset_kf = false;
                saw_reset = false;
                saw_post_kf = false;
                last_orient = -1;
                while (pos < raw.size()) {
                    size_t crlf = raw.find("\r\n", pos);
                    if (crlf == std::string::npos) break;
                    size_t clen = (size_t)strtoul(raw.c_str() + pos, nullptr, 16);
                    pos = crlf + 2;
                    if (clen == 0 || pos + clen + 2 > raw.size()) break;
                    const uint8_t *ch = (const uint8_t *)(raw.data() + pos);
                    if (clen >= 5) {
                        uint8_t ftype = ch[0];
                        if (ftype == 1 && clen == 5 + 8 + kf.size()) saw_pre_reset_kf = true;
                        else if (ftype == 1 && clen == 5 + 8 + sizeof(post_kf)) saw_post_kf = true;
                        else if (ftype == 3) saw_reset = true;
                        else if (ftype == 2 && clen >= 6) last_orient = ch[5];
                    }
                    pos += clen + 2;
                }
            }
            shutdown(fd, SHUT_RDWR);
            close(fd);
            // Force slot reap before next trial
            rctl_http_push_au(srv, post_kf, sizeof(post_kf), true, 1000000ULL);

            CHECK(saw_post_kf);
            // If the viewer snapshotted the pre-reset keyframe, it MUST also see the reset!
            if (saw_pre_reset_kf) CHECK(saw_reset);
            // The viewer's final orientation MUST converge to target_orient!
            CHECK(last_orient == target_orient);
        }
    }

    // 3f. Cached keyframe survives a brief 1->0->1 /stream reload (avoiding a
    // black screen during the daemon's 4s idle debounce), and is cleared only
    // by rctl_http_signal_reset().
    {
        auto wait_idle = [&] {
            auto dl = std::chrono::steady_clock::now() + std::chrono::seconds(2);
            while (rctl_http_has_clients(srv) && std::chrono::steady_clock::now() < dl) {
                uint8_t delta[16] = {0, 0, 0, 1, 0x41};
                rctl_http_push_au(srv, delta, sizeof(delta), false, 2);
                usleep(5000);
            }
            CHECK(!rctl_http_has_clients(srv));
        };
        auto read_initial_types = [&](bool &saw_kf, bool &saw_orient) {
            saw_kf = false;
            saw_orient = false;
            const char *sreq = "GET /stream HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";
            int fd = connect_loopback_port(port);
            CHECK(fd >= 0);
            struct timeval tv = {0, 60000};
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
            CHECK(send_all_sock(fd, sreq, strlen(sreq)));
            std::string raw;
            char buf[4096];
            auto dl = std::chrono::steady_clock::now() + std::chrono::milliseconds(200);
            while (std::chrono::steady_clock::now() < dl && !saw_orient) {
                ssize_t r = recv(fd, buf, sizeof(buf), 0);
                if (r > 0) raw.append(buf, (size_t)r);
                else if (r == 0) break;
                size_t sep = raw.find("\r\n\r\n");
                if (sep == std::string::npos) continue;
                size_t pos = sep + 4;
                saw_kf = false;
                saw_orient = false;
                while (pos < raw.size()) {
                    size_t crlf = raw.find("\r\n", pos);
                    if (crlf == std::string::npos) break;
                    size_t clen = (size_t)strtoul(raw.c_str() + pos, nullptr, 16);
                    pos = crlf + 2;
                    if (clen == 0 || pos + clen + 2 > raw.size()) break;
                    const uint8_t *ch = (const uint8_t *)(raw.data() + pos);
                    if (clen >= 5) {
                        if (ch[0] == 1) saw_kf = true;
                        else if (ch[0] == 2) saw_orient = true;
                    }
                    pos += clen + 2;
                }
            }
            shutdown(fd, SHUT_RDWR);
            close(fd);
        };

        wait_idle();
        std::vector<uint8_t> reload_kf(192, 0x65);
        reload_kf[0] = 0; reload_kf[1] = 0; reload_kf[2] = 0; reload_kf[3] = 1;
        rctl_http_push_au(srv, reload_kf.data(), reload_kf.size(), true, 55555ULL);

        bool saw_kf = false, saw_orient = false;
        // Viewer 1 connects, gets cached KF, and disconnects (active_subs 1->0).
        read_initial_types(saw_kf, saw_orient);
        CHECK(saw_kf && saw_orient);
        wait_idle();

        // Viewer 2 reloads immediately without a new keyframe -> MUST still get cached KF!
        read_initial_types(saw_kf, saw_orient);
        CHECK(saw_kf && saw_orient);
        wait_idle();

        // After explicit rctl_http_signal_reset(), cached KF MUST be cleared.
        rctl_http_signal_reset(srv);
        read_initial_types(saw_kf, saw_orient);
        CHECK(!saw_kf && saw_orient);
        wait_idle();
    }

    rctl_http_stop(srv);
    puts("[PASS] http server regression (concurrency, framing, file streaming, slow sub, atomic /stream, clean stop)");
}

// ============================================================================
// 4. LocalAccess regression: 0600 permissions + concurrent thread safety
// ============================================================================
static void test_local_access_regression() {
    NSString *plistPath = RCTL_RELAY_CONFIG_PLIST;
    unlink(plistPath.fileSystemRepresentation);
    NSDictionary *initial = @{
        @"Enabled": @YES,
        @"RelayURL": @"wss://relay.example",
        @"DeviceSecret": @"0123456789abcdef0123456789abcdef",
        @"LocalAccessEnabled": @YES,
    };
    CHECK([initial writeToFile:plistPath atomically:YES]);
    chmod(plistPath.fileSystemRepresentation, 0644); // simulate legacy overly broad perms

    char err[128] = {};
    CHECK(rctl_local_access_set_enabled(false, err, sizeof(err)));
    struct stat st = {};
    CHECK(stat(plistPath.fileSystemRepresentation, &st) == 0);
    CHECK((st.st_mode & 0777) == 0600);
    CHECK(!rctl_local_access_enabled());

    std::atomic<bool> stop{false};
    std::thread reader([&] {
        while (!stop.load()) (void)rctl_local_access_enabled();
    });
    for (int i = 0; i < 30; i++) {
        CHECK(rctl_local_access_set_enabled((i & 1) == 0, err, sizeof(err)));
        CHECK(stat(plistPath.fileSystemRepresentation, &st) == 0);
        CHECK((st.st_mode & 0777) == 0600);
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
    std::string path_str = make_tmp_path("record.ts");
    const char *path = path_str.c_str();
    unlink(path);

    rctl_ts_recorder *rec = rctl_ts_recorder_open(path);
    CHECK(rec != nullptr);
    const std::vector<size_t> sizes = {1, 10, 176, 177, 183, 184, 185, 368, 65536};
    uint64_t base_pts = 95443717600ULL; // near 33-bit 90kHz PTS wraparound!
    for (size_t i = 0; i < sizes.size(); i++) {
        std::vector<uint8_t> au(4 + sizes[i], 0x22);
        au[0] = 0; au[1] = 0; au[2] = 0; au[3] = 1;
        au[4] = (i == 0) ? 0x65 : 0x41;
        CHECK(rctl_ts_recorder_write(rec, au.data(), au.size(), i == 0, base_pts + i * 33333ULL));
        if (i == 0) {
            // Verify direct unbuffered write: disk bytes match reported bytes
            // immediately BEFORE close (no hidden stdio buffer masking ENOSPC).
            struct stat st = {};
            CHECK(stat(path, &st) == 0);
            CHECK((uint64_t)st.st_size == rctl_ts_recorder_bytes(rec));
            CHECK(st.st_size > 0 && (st.st_size % 188) == 0);
        }
    }
    rctl_ts_recorder_close(rec);

    FILE *f = fopen(path, "rb");
    CHECK(f != nullptr);
    fseek(f, 0, SEEK_END);
    long sz = ftell(f);
    fseek(f, 0, SEEK_SET);
    CHECK(sz > 0 && (sz % 188) == 0);
    std::vector<uint8_t> data((size_t)sz);
    CHECK(fread(data.data(), 1, data.size(), f) == data.size());
    fclose(f);
    unlink(path);

    int pat_cnt = 0, pmt_cnt = 0, vid_cnt = 0;
    for (size_t off = 0; off < data.size(); off += 188) {
        CHECK(data[off] == 0x47);
        uint16_t pid = (uint16_t)(((data[off + 1] & 0x1F) << 8) | data[off + 2]);
        if (pid == 0x0000) pat_cnt++;
        else if (pid == 0x0100) pmt_cnt++;
        else if (pid == 0x0101) vid_cnt++;
        else CHECK(false);
    }
    CHECK(pat_cnt >= 1 && pmt_cnt >= 1 && vid_cnt > 350);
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
    CHECK(rctl_camera_ingest_start());
    uint64_t gen = rctl_camera_set_enabled(true, 1, 15, 1500000);

    // 6a. Pre-HELLO DoS protection: 40 silent sockets (> kMaxPendingHello) plus
    // a 1-byte slowloris socket MUST NOT block a legitimate HELLO+VIDEO client.
    std::vector<int> silent_fds;
    for (int i = 0; i < 40; i++) {
        int sfd = connect_loopback_port(RCTL_CAMERA_INGEST_PORT);
        CHECK(sfd >= 0);
        silent_fds.push_back(sfd);
    }
    int slowloris_fd = connect_loopback_port(RCTL_CAMERA_INGEST_PORT);
    CHECK(slowloris_fd >= 0);
    uint8_t one_byte = 0x52;
    CHECK(send_all_sock(slowloris_fd, &one_byte, 1));
    usleep(30000);

    auto t_valid = std::chrono::steady_clock::now();
    int fd = connect_loopback_port(RCTL_CAMERA_INGEST_PORT);
    CHECK(fd >= 0);

    const char *owner = "com.example.camtest";
    rctl_camera_header hello = {};
    hello.magic_be = htonl(RCTL_CAMERA_MAGIC);
    hello.version = RCTL_CAMERA_VERSION;
    hello.type = RCTL_CAMERA_MSG_HELLO;
    hello.flags_be = htons(0);
    hello.length_be = htonl((uint32_t)strlen(owner));
    hello.pts_us_be = reg_hton64(0);
    hello.generation_be = reg_hton64(gen);
    CHECK(send_all_sock(fd, &hello, sizeof(hello)));
    CHECK(send_all_sock(fd, owner, strlen(owner)));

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
        CHECK(send_all_sock(fd, &hdr, sizeof(hdr)));
        CHECK(send_all_sock(fd, au, sizeof(au)));
    }

    auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(500);
    while (g_cam_frames.load() < 2 && std::chrono::steady_clock::now() < deadline) usleep(5000);
    auto elapsed_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - t_valid).count();
    CHECK(g_cam_frames.load() == 2);
    CHECK(elapsed_ms < 500);

    // 6b. Verify slowloris pre-HELLO socket is closed by the server's ~2s
    // wall-clock deadline, while the authenticated stream stays open after pause.
    struct pollfd sp = { slowloris_fd, POLLIN, 0 };
    CHECK(poll(&sp, 1, 2600) > 0);
    char b = 0;
    ssize_t sr = recv(slowloris_fd, &b, 1, 0);
    CHECK(sr <= 0);
    close(slowloris_fd);
    for (int sfd : silent_fds) close(sfd);

    // Authenticated stream still delivers frames after the 2s pause!
    uint8_t au3[64];
    memset(au3, 0x44, sizeof(au3));
    au3[0] = 0; au3[1] = 0; au3[2] = 0; au3[3] = 1; au3[4] = 0x41;
    rctl_camera_header hdr3 = {};
    hdr3.magic_be = htonl(RCTL_CAMERA_MAGIC);
    hdr3.version = RCTL_CAMERA_VERSION;
    hdr3.type = RCTL_CAMERA_MSG_VIDEO;
    hdr3.flags_be = htons(0);
    hdr3.length_be = htonl((uint32_t)sizeof(au3));
    hdr3.pts_us_be = reg_hton64(3000000ULL);
    hdr3.generation_be = reg_hton64(gen);
    CHECK(send_all_sock(fd, &hdr3, sizeof(hdr3)));
    CHECK(send_all_sock(fd, au3, sizeof(au3)));
    deadline = std::chrono::steady_clock::now() + std::chrono::seconds(1);
    while (g_cam_frames.load() < 3 && std::chrono::steady_clock::now() < deadline) usleep(5000);
    CHECK(g_cam_frames.load() == 3);

    close(fd);
    (void)rctl_camera_set_enabled(false, 1, 15, 1500000);
    puts("[PASS] camera ingest regression (40-socket pre-HELLO DoS, slowloris timeout, paused stream)");
}

// ============================================================================
// 7. MediaLibrary ASCII & UTF-8 search + pagination + thumbnail open-fd regression
// ============================================================================
static bool write_tiny_jpeg(NSString *path) {
    uint8_t rgba[4] = {255, 0, 0, 255};
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(rgba, 1, 1, 8, 4, cs,
                                             kCGImageAlphaPremultipliedLast);
    CGImageRef img = CGBitmapContextCreateImage(ctx);
    NSMutableData *out = [NSMutableData data];
    CGImageDestinationRef dst = CGImageDestinationCreateWithData(
        (__bridge CFMutableDataRef)out, CFSTR("public.jpeg"), 1, NULL);
    bool ok = false;
    if (dst && img) {
        CGImageDestinationAddImage(dst, img, NULL);
        ok = CGImageDestinationFinalize(dst) && [out writeToFile:path atomically:YES];
    }
    if (dst) CFRelease(dst);
    if (img) CGImageRelease(img);
    if (ctx) CGContextRelease(ctx);
    if (cs) CGColorSpaceRelease(cs);
    return ok;
}

static void test_media_search_regression() {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *mediaRoot = @RCTL_MEDIA_ROOT;
    NSString *base = [mediaRoot stringByDeletingLastPathComponent];
    [fm removeItemAtPath:base error:nil];
    NSString *dcim = [mediaRoot stringByAppendingPathComponent:@"DCIM/100APPLE"];
    NSString *photoData = [mediaRoot stringByAppendingPathComponent:@"PhotoData"];
    CHECK([fm createDirectoryAtPath:dcim withIntermediateDirectories:YES attributes:nil error:nil]);
    CHECK([fm createDirectoryAtPath:photoData withIntermediateDirectories:YES attributes:nil error:nil]);

    const char *names[] = {"IMG_0001.JPG", "Cafe_Alpha.JPG", "Caf\xC3\xA9_Beta.JPG", "CLIP_0009.MOV"};
    for (int i = 0; i < 4; i++) {
        NSString *p = [dcim stringByAppendingPathComponent:[NSString stringWithUTF8String:names[i]]];
        if (i == 0) {
            CHECK(write_tiny_jpeg(p));
        } else {
            CHECK([@"fakebytes" writeToFile:p atomically:YES encoding:NSUTF8StringEncoding error:nil]);
        }
    }
    // Root-level file (ZDIRECTORY = "") + hidden symlink suppressing DCIM target
    NSString *rootPhoto = [mediaRoot stringByAppendingPathComponent:@"ROOT_IMG.JPG"];
    CHECK([@"rootbytes" writeToFile:rootPhoto atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    NSString *secretTarget = [dcim stringByAppendingPathComponent:@"SECRET_HIDDEN.JPG"];
    CHECK([@"secret" writeToFile:secretTarget atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    NSString *hiddenLink = [dcim stringByAppendingPathComponent:@"LINK_HIDDEN.JPG"];
    CHECK(symlink(secretTarget.fileSystemRepresentation, hiddenLink.fileSystemRepresentation) == 0);

    // Create a valid Photos.sqlite with root-level ZDIRECTORY="" row and a hidden symlink row.
    sqlite3 *db = nullptr;
    NSString *dbPath = [photoData stringByAppendingPathComponent:@"Photos.sqlite"];
    CHECK(sqlite3_open(dbPath.fileSystemRepresentation, &db) == SQLITE_OK);
    const char *schema =
        "CREATE TABLE ZASSET ("
        "ZDIRECTORY TEXT, ZFILENAME TEXT, ZKIND INTEGER, ZDATECREATED REAL, ZADDEDDATE REAL,"
        "ZWIDTH INTEGER, ZHEIGHT INTEGER, ZDURATION REAL, ZTRASHEDSTATE INTEGER,"
        "ZHIDDEN INTEGER, ZVISIBILITYSTATE INTEGER, ZUUID TEXT);"
        "INSERT INTO ZASSET VALUES ('', 'ROOT_IMG.JPG', 0, 100.0, 100.0, 10, 10, 0.0, 0, 0, 0, 'u-root');"
        "INSERT INTO ZASSET VALUES ('DCIM/100APPLE', 'LINK_HIDDEN.JPG', 0, 101.0, 101.0, 10, 10, 0.0, 0, 1, 0, 'u-hid');";
    CHECK(sqlite3_exec(db, schema, nullptr, nullptr, nullptr) == SQLITE_OK);
    sqlite3_close(db);

    int st = 200, out_len = 0;
    const char *ctype = nullptr;
    // 4 visible DCIM files + 1 root-level file = 5 total; SECRET_HIDDEN.JPG must stay suppressed!
    char *all = rctl_media_handle("/v1/media", "limit=10", nullptr, 0, &st, &out_len, &ctype);
    CHECK(st == 200 && all && strstr(all, "\"total\":5") &&
          strstr(all, "ROOT_IMG.JPG") && !strstr(all, "SECRET_HIDDEN.JPG"));
    free(all);

    // ASCII case-insensitive search fast-path
    st = 200;
    char *q1 = rctl_media_handle("/v1/media", "q=cafe_alpha", nullptr, 0, &st, &out_len, &ctype);
    CHECK(st == 200 && q1 && strstr(q1, "\"total\":1") && strstr(q1, "Cafe_Alpha.JPG"));
    free(q1);

    // Non-ASCII UTF-8 search fallback (percent-encoded "CAFÉ")
    st = 200;
    char *q2 = rctl_media_handle("/v1/media", "q=CAF%C3%89", nullptr, 0, &st, &out_len, &ctype);
    CHECK(st == 200 && q2 && strstr(q2, "\"total\":1") && strstr(q2, "_Beta.JPG"));
    free(q2);

    // Video type filter
    st = 200;
    char *q3 = rctl_media_handle("/v1/media", "type=video", nullptr, 0, &st, &out_len, &ctype);
    CHECK(st == 200 && q3 && strstr(q3, "\"total\":1") && strstr(q3, "CLIP_0009.MOV"));
    free(q3);

    // Thumbnail render (cache miss -> freshJPEG) followed by open-fd cache hit
    st = 200;
    char *qimg = rctl_media_handle("/v1/media", "q=IMG_0001", nullptr, 0, &st, &out_len, &ctype);
    CHECK(st == 200 && qimg != nullptr);
    const char *idp = strstr(qimg, "\"id\":\"");
    CHECK(idp != nullptr);
    idp += 6;
    const char *ide = strchr(idp, '"');
    CHECK(ide != nullptr);
    std::string img_query = "id=" + std::string(idp, (size_t)(ide - idp));
    free(qimg);
    for (int pass = 0; pass < 2; pass++) {
        st = 200; out_len = 0; ctype = nullptr;
        char *jpg = rctl_media_handle("/v1/media_thumb", img_query.c_str(), nullptr, 0, &st, &out_len, &ctype);
        CHECK(st == 200 && jpg != nullptr && out_len > 2 &&
              ctype && !strcmp(ctype, "image/jpeg") &&
              (uint8_t)jpg[0] == 0xFF && (uint8_t)jpg[1] == 0xD8);
        free(jpg);
    }

    rctl_media_guest_invalidate();
    [fm removeItemAtPath:base error:nil];
    puts("[PASS] media library search, DCIM fallback, and open-fd thumb cache regression");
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
                CHECK(st == 200 && issued != nullptr);
                // Extract token
                const char *tp = strstr(issued, "\"token\":\"");
                CHECK(tp != nullptr);
                tp += 9;
                const char *te = strchr(tp, '"');
                CHECK(te != nullptr);
                std::string tok(tp, (size_t)(te - tp));
                free(issued);

                char reason[128] = {};
                CHECK(rctl_destructive_consume("file_delete", target, tok.c_str(), &st, reason, sizeof(reason)));
                // Replay must fail closed
                CHECK(!rctl_destructive_consume("file_delete", target, tok.c_str(), &st, reason, sizeof(reason)));
            }
        });
    }
    for (auto &th : threads) th.join();
    puts("[PASS] destructive actions concurrency regression");
}

// ============================================================================
// 8. Atomic /v1/push file write regression (private temp, fsync, rename, cleanup)
// ============================================================================
struct AtomicPushHookState {
    std::vector<std::string> order;
    size_t write_limit = SIZE_MAX;
    size_t written_total = 0;
    bool fail_write_enospc = false;
    bool fail_fsync = false;
    bool fail_rename = false;
    mode_t mode_during_write = 0;
    mode_t mode_at_rename = 0;
};
static AtomicPushHookState *g_push_hooks = nullptr;

static ssize_t hook_push_write(int fd, const void *buf, size_t len) {
    auto *h = g_push_hooks;
    struct stat st = {};
    if (fstat(fd, &st) == 0 && h->mode_during_write == 0) {
        h->mode_during_write = st.st_mode & 07777;
    }
    h->order.push_back("write");
    if (h->fail_write_enospc) {
        if (h->written_total >= h->write_limit) {
            errno = ENOSPC;
            return -1;
        }
        size_t allow = std::min(len, h->write_limit - h->written_total);
        ssize_t n = ::write(fd, buf, allow);
        if (n > 0) h->written_total += (size_t)n;
        return n;
    }
    ssize_t n = ::write(fd, buf, len);
    if (n > 0) h->written_total += (size_t)n;
    return n;
}

static int hook_push_fsync(int fd) {
    auto *h = g_push_hooks;
    h->order.push_back("fsync");
    if (h->fail_fsync) {
        errno = EIO;
        return -1;
    }
    return ::fsync(fd);
}

static int hook_push_renameat(int olddirfd, const char *oldpath, int newdirfd, const char *newpath) {
    auto *h = g_push_hooks;
    h->order.push_back("renameat");
    struct stat st = {};
    if (fstatat(olddirfd, oldpath, &st, AT_SYMLINK_NOFOLLOW) == 0) {
        h->mode_at_rename = st.st_mode & 07777;
    }
    if (h->fail_rename) {
        errno = EIO;
        return -1;
    }
    return ::renameat(olddirfd, oldpath, newdirfd, newpath);
}

static std::vector<std::string> list_dir_names(const std::string &dir_path) {
    std::vector<std::string> names;
    DIR *d = opendir(dir_path.c_str());
    CHECK(d != nullptr);
    while (struct dirent *e = readdir(d)) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        names.emplace_back(e->d_name);
    }
    closedir(d);
    return names;
}

static std::string read_whole_file(const std::string &path) {
    int fd = open(path.c_str(), O_RDONLY | O_CLOEXEC);
    CHECK(fd >= 0);
    std::string out;
    char buf[4096];
    for (;;) {
        ssize_t r = read(fd, buf, sizeof(buf));
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) break;
        out.append(buf, (size_t)r);
    }
    close(fd);
    return out;
}

static void test_atomic_push_regression() {
    std::string dir = make_tmp_path("atomic-push");
    CHECK(mkdir(dir.c_str(), 0700) == 0);

    // 8a. Permission helper strips setuid, setgid, and sticky bits while keeping rwx.
    CHECK(rctl::fs::atomicWriteMode(false, 0) == 0644);
    CHECK(rctl::fs::atomicWriteMode(true, 0100600) == 0600);
    CHECK(rctl::fs::atomicWriteMode(true, 0100750) == 0750);
    CHECK(rctl::fs::atomicWriteMode(true, 0104755) == 0755);
    CHECK(rctl::fs::atomicWriteMode(true, 0102755) == 0755);
    CHECK(rctl::fs::atomicWriteMode(true, 0106755) == 0755);
    CHECK(rctl::fs::atomicWriteMode(true, 0101755) == 0755);
    CHECK(rctl::fs::atomicWriteMode(true, 0107777) == 0777);

    // 8b. New binary file (with NULs): created private 0600 during write,
    // fsynced before renameat, final mode 0644, zero leftover temp files.
    std::string file = dir + "/target.bin";
    const char payload1[] = { 'A', '\0', 'B', '\xFF', 'C' };
    AtomicPushHookState hooks;
    g_push_hooks = &hooks;
    rctl::fs::AtomicWriteOps ops = { hook_push_write, hook_push_fsync, hook_push_renameat };
    CHECK(rctl::fs::atomicWriteFile(file.c_str(), payload1, sizeof(payload1), &ops) == rctl::fs::AtomicWriteStatus::Ok);
    CHECK(hooks.mode_during_write == 0600);
    CHECK(hooks.mode_at_rename == 0644);
    CHECK(hooks.order.size() == 3 && hooks.order[0] == "write" &&
          hooks.order[1] == "fsync" && hooks.order[2] == "renameat");
    CHECK(read_whole_file(file) == std::string(payload1, sizeof(payload1)));
    struct stat st = {};
    CHECK(lstat(file.c_str(), &st) == 0 && (st.st_mode & 07777) == 0644);
    CHECK(list_dir_names(dir) == std::vector<std::string>({"target.bin"}));

    // 8c. Overwrite existing file preserves mode/owner and strips sticky/special bits.
    CHECK(chmod(file.c_str(), 01750) == 0);
    CHECK(lstat(file.c_str(), &st) == 0);
    const uid_t orig_uid = st.st_uid;
    const gid_t orig_gid = st.st_gid;
    const std::string payload2 = "updated-content-payload";
    hooks = AtomicPushHookState();
    CHECK(rctl::fs::atomicWriteFile(file.c_str(), payload2.data(), payload2.size(), &ops) == rctl::fs::AtomicWriteStatus::Ok);
    CHECK(hooks.mode_during_write == 0600);
    CHECK(hooks.mode_at_rename == 0750);
    CHECK(lstat(file.c_str(), &st) == 0);
    CHECK((st.st_mode & 07777) == 0750);
    CHECK(st.st_uid == orig_uid && st.st_gid == orig_gid);
    CHECK(read_whole_file(file) == payload2);
    CHECK(list_dir_names(dir) == std::vector<std::string>({"target.bin"}));

    // 8d. Mid-write ENOSPC leaves existing target intact and removes temp file.
    hooks = AtomicPushHookState();
    hooks.fail_write_enospc = true;
    hooks.write_limit = 4;
    const std::string partial_attempt = "replacement-that-hits-enospc";
    errno = 0;
    CHECK(rctl::fs::atomicWriteFile(file.c_str(), partial_attempt.data(), partial_attempt.size(), &ops) ==
          rctl::fs::AtomicWriteStatus::WriteFailed);
    CHECK(errno == ENOSPC);
    CHECK(read_whole_file(file) == payload2);
    CHECK(lstat(file.c_str(), &st) == 0 && (st.st_mode & 07777) == 0750);
    CHECK(list_dir_names(dir) == std::vector<std::string>({"target.bin"}));

    // 8e. fsync failure leaves existing target intact and removes temp file.
    hooks = AtomicPushHookState();
    hooks.fail_fsync = true;
    CHECK(rctl::fs::atomicWriteFile(file.c_str(), partial_attempt.data(), partial_attempt.size(), &ops) ==
          rctl::fs::AtomicWriteStatus::WriteFailed);
    CHECK(read_whole_file(file) == payload2);
    CHECK(list_dir_names(dir) == std::vector<std::string>({"target.bin"}));

    // 8f. renameat failure leaves existing target intact and removes temp file.
    hooks = AtomicPushHookState();
    hooks.fail_rename = true;
    CHECK(rctl::fs::atomicWriteFile(file.c_str(), partial_attempt.data(), partial_attempt.size(), &ops) ==
          rctl::fs::AtomicWriteStatus::WriteFailed);
    CHECK(read_whole_file(file) == payload2);
    CHECK(list_dir_names(dir) == std::vector<std::string>({"target.bin"}));
    g_push_hooks = nullptr;

    // 8g. 0-byte empty upload succeeds and preserves existing 0600 mode.
    CHECK(chmod(file.c_str(), 0600) == 0);
    CHECK(rctl::fs::atomicWriteFile(file.c_str(), nullptr, 0) == rctl::fs::AtomicWriteStatus::Ok);
    CHECK(read_whole_file(file).empty());
    CHECK(lstat(file.c_str(), &st) == 0 && (st.st_mode & 07777) == 0600);
    CHECK(list_dir_names(dir) == std::vector<std::string>({"target.bin"}));

    // 8h. Directory, symlink, missing parent, and invalid paths fail closed without temps.
    std::string subdir = dir + "/sub";
    CHECK(mkdir(subdir.c_str(), 0700) == 0);
    CHECK(rctl::fs::atomicWriteFile(subdir.c_str(), "x", 1) == rctl::fs::AtomicWriteStatus::CannotOpen);
    std::string link_path = dir + "/sym";
    CHECK(symlink(file.c_str(), link_path.c_str()) == 0);
    CHECK(rctl::fs::atomicWriteFile(link_path.c_str(), "x", 1) == rctl::fs::AtomicWriteStatus::CannotOpen);
    CHECK(lstat(link_path.c_str(), &st) == 0 && S_ISLNK(st.st_mode));
    CHECK(read_whole_file(file).empty());
    CHECK(rctl::fs::atomicWriteFile((dir + "/no-such-parent/f").c_str(), "x", 1) ==
          rctl::fs::AtomicWriteStatus::CannotOpen);
    CHECK(rctl::fs::atomicWriteFile((dir + "/").c_str(), "x", 1) == rctl::fs::AtomicWriteStatus::CannotOpen);
    CHECK(rctl::fs::atomicWriteFile("", "x", 1) == rctl::fs::AtomicWriteStatus::CannotOpen);

    // 8i. A temporary a crashed write left behind is swept by the next write
    // into that directory once it is stale; a recent one (a write in flight),
    // a link and a lookalike name stay.
    const std::string stale = dir + "/.rctl-push-0123456789abcdef0123456789abcdef.tmp";
    const std::string fresh = dir + "/.rctl-push-fedcba9876543210fedcba9876543210.tmp";
    const std::string staleLink = dir + "/.rctl-push-00000000000000000000000000000000.tmp";
    const std::string lookalike = dir + "/.rctl-push-not-hex.tmp";
    for (const auto &path : {stale, fresh, lookalike}) {
        int fd = open(path.c_str(), O_WRONLY | O_CREAT | O_EXCL, 0600);
        CHECK(fd >= 0 && write(fd, "partial", 7) == 7);
        close(fd);
    }
    CHECK(symlink(file.c_str(), staleLink.c_str()) == 0);
    struct timeval old_times[2] = {{time(nullptr) - 3600, 0}, {time(nullptr) - 3600, 0}};
    CHECK(utimes(stale.c_str(), old_times) == 0 && utimes(lookalike.c_str(), old_times) == 0);
    CHECK(lutimes(staleLink.c_str(), old_times) == 0);
    CHECK(rctl::fs::isPushTemporaryName(".rctl-push-0123456789abcdef0123456789abcdef.tmp") &&
          !rctl::fs::isPushTemporaryName(".rctl-push-0123456789ABCDEF0123456789abcdef.tmp") &&
          !rctl::fs::isPushTemporaryName(".rctl-push-0123.tmp"));
    CHECK(rctl::fs::atomicWriteFile(file.c_str(), "swept", 5) == rctl::fs::AtomicWriteStatus::Ok);
    CHECK(lstat(stale.c_str(), &st) != 0 && errno == ENOENT);
    CHECK(lstat(fresh.c_str(), &st) == 0 && lstat(lookalike.c_str(), &st) == 0);
    CHECK(lstat(staleLink.c_str(), &st) == 0 && S_ISLNK(st.st_mode) && read_whole_file(file) == "swept");
    unlink(fresh.c_str());
    unlink(lookalike.c_str());
    unlink(staleLink.c_str());

    unlink(link_path.c_str());
    rmdir(subdir.c_str());
    unlink(file.c_str());
    rmdir(dir.c_str());
    puts("[PASS] atomic /v1/push write regression (temp 0600, fsync->rename, mode/setid, ENOSPC/EIO cleanup, stale temp sweep)");
}

int main() {
    @autoreleasepool {
        signal(SIGPIPE, SIG_IGN);
        char tmpl[] = "/tmp/rctl-reg-XXXXXX";
        char *made = mkdtemp(tmpl);
        CHECK(made != nullptr);
        g_tmp_dir = made;

        test_ipc_regression();
        test_term_regression();
        test_http_server_regression();
        test_local_access_regression();
        test_mpegts_regression();
        test_camera_ingest_regression();
        test_media_search_regression();
        test_destructive_concurrency();
        test_atomic_push_regression();

        [[NSFileManager defaultManager] removeItemAtPath:[NSString stringWithUTF8String:g_tmp_dir.c_str()] error:nil];
        puts("ALL DAEMON REGRESSION TESTS PASSED!");
    }
    return 0;
}
