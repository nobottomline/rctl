#include "net/CameraIngest.h"
#include "net/CameraProtocol.h"
#include "net/MpegTsRecorder.h"
#include "net/WebRTCBridge.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <notify.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include <atomic>
#include <ctype.h>
#include <new>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <map>
#include <set>
#include <string>
#include <vector>

static pthread_mutex_t g_camera_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_camera_watchdog_cond = PTHREAD_COND_INITIALIZER;
static bool g_camera_enabled = false;
static int g_camera_position = 1;
static int g_camera_fps = 10;
static int g_camera_bitrate = 1500000;
static uint64_t g_camera_generation = 1;
static uint64_t g_camera_owner_epoch = 0;
static uint64_t g_camera_frames = 0;
static uint64_t g_camera_bytes = 0;
static uint64_t g_camera_last_frame_ms = 0;
static uint64_t g_camera_lease_deadline_ms = 0;
static char g_camera_owner[128] = {0};
static std::map<uint64_t,std::map<std::string,pid_t>> g_camera_agents;
static void (*g_camera_expired_cb)(void) = NULL;
static std::atomic<int> g_camera_clients{0};
static constexpr int kMaxCameraClients = 16;
static constexpr size_t kMaxPendingHello = 32;
static constexpr uint32_t kMaxHelloPayload = 1024;
static constexpr uint64_t kHelloTimeoutMs = 2000;

static pthread_mutex_t g_record_lock = PTHREAD_MUTEX_INITIALIZER;
static rctl_ts_recorder *g_camera_recorder = NULL;
static uint64_t g_record_last_bytes = 0;
static uint64_t g_record_last_ms = 0;

static void camera_set_cloexec(int fd) {
    int flags = fcntl(fd, F_GETFD, 0);
    if (flags >= 0) (void)fcntl(fd, F_SETFD, flags | FD_CLOEXEC);
}

static void camera_set_nonblock(int fd, bool nonblock) {
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0) return;
    (void)fcntl(fd, F_SETFL, nonblock ? (flags | O_NONBLOCK) : (flags & ~O_NONBLOCK));
}

static uint64_t camera_now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)ts.tv_nsec / 1000000ULL;
}

static uint64_t camera_hton64(uint64_t value) {
#if __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
    return ((uint64_t)htonl((uint32_t)(value & 0xffffffffULL)) << 32) |
           htonl((uint32_t)(value >> 32));
#else
    return value;
#endif
}

static uint64_t camera_ntoh64(uint64_t value) { return camera_hton64(value); }

// Buffered stream reader for camera ingest: eliminates separate tiny header
// read() syscalls and retries EINTR safely.
struct CameraReader {
    int fd;
    uint8_t buf[65536];
    size_t pos = 0;
    size_t len = 0;

    bool read_exact(void *dst, size_t n) {
        uint8_t *out = static_cast<uint8_t *>(dst);
        while (n > 0) {
            size_t avail = len - pos;
            if (avail > 0) {
                size_t take = avail < n ? avail : n;
                memcpy(out, buf + pos, take);
                pos += take;
                if (pos == len) pos = len = 0;
                out += take;
                n -= take;
                continue;
            }
            if (n >= sizeof(buf)) {
                ssize_t count = read(fd, out, n);
                if (count < 0 && errno == EINTR) continue;
                if (count <= 0) return false;
                out += (size_t)count;
                n -= (size_t)count;
                continue;
            }
            ssize_t count = read(fd, buf, sizeof(buf));
            if (count < 0 && errno == EINTR) continue;
            if (count <= 0) return false;
            pos = 0;
            len = (size_t)count;
        }
        return true;
    }
};

static void camera_sanitize_owner(char *dst, size_t dst_len, const uint8_t *src, size_t src_len) {
    if (!dst_len) return;
    size_t n = src_len < dst_len - 1 ? src_len : dst_len - 1;
    for (size_t i = 0; i < n; i++) {
        unsigned char c = src[i];
        dst[i] = (isalnum(c) || c == '.' || c == '-' || c == '_') ? (char)c : '_';
    }
    dst[n] = 0;
}

struct CameraClientArgs {
    int fd;
    uint64_t generation;
    uint64_t epoch;
};

static void *camera_client_main(void *raw_args) {
    CameraClientArgs *args = static_cast<CameraClientArgs *>(raw_args);
    int fd = args->fd;
    uint64_t generation = args->generation;
    uint64_t epoch = args->epoch;
    delete args;

    CameraReader reader;
    reader.fd = fd;
    std::vector<uint8_t> payload;
    payload.reserve(65536);

    for (;;) {
        rctl_camera_header header;
        if (!reader.read_exact(&header, sizeof(header))) break;
        if (ntohl(header.magic_be) != RCTL_CAMERA_MAGIC ||
            header.version != RCTL_CAMERA_VERSION) break;
        uint32_t length = ntohl(header.length_be);
        uint16_t flags = ntohs(header.flags_be);
        uint64_t pts_us = camera_ntoh64(header.pts_us_be);
        if (length > RCTL_CAMERA_MAX_PAYLOAD) break;
        payload.resize(length);
        if (length && !reader.read_exact(payload.data(), length)) break;

        if (header.type == RCTL_CAMERA_MSG_VIDEO && length > 0) {
            bool current = false;
            pthread_mutex_lock(&g_camera_lock);
            current = g_camera_enabled && generation == g_camera_generation &&
                      epoch == g_camera_owner_epoch;
            if (current) {
                g_camera_frames++;
                g_camera_bytes += length;
                g_camera_last_frame_ms = camera_now_ms();
            }
            pthread_mutex_unlock(&g_camera_lock);
            if (current) {
                const bool keyframe = (flags & RCTL_CAMERA_FLAG_KEYFRAME) != 0;
                rctl_webrtc_push_camera_au(payload.data(), length, keyframe, pts_us);
                pthread_mutex_lock(&g_record_lock);
                if (g_camera_recorder &&
                    !rctl_ts_recorder_write(g_camera_recorder, payload.data(), length, keyframe, pts_us)) {
                    g_record_last_bytes = rctl_ts_recorder_bytes(g_camera_recorder);
                    g_record_last_ms = rctl_ts_recorder_duration_ms(g_camera_recorder);
                    rctl_ts_recorder_close(g_camera_recorder);
                    g_camera_recorder = NULL;
                }
                pthread_mutex_unlock(&g_record_lock);
            }
        }
    }

    close(fd);
    g_camera_clients.fetch_sub(1, std::memory_order_relaxed);
    return NULL;
}

struct PendingHello {
    int fd = -1;
    uint64_t deadline_ms = 0;
    uint32_t body_len = 0;
    size_t got = 0;
    bool have_header = false;
    uint8_t buf[sizeof(rctl_camera_header) + kMaxHelloPayload];
};

// Advance a non-blocking pre-HELLO socket. Returns true to keep waiting, false
// if the socket was closed or promoted to an authenticated camera worker.
static bool service_pending_hello(PendingHello &p, short revents, uint64_t now) {
    if (revents & (POLLERR | POLLNVAL)) {
        close(p.fd);
        p.fd = -1;
        return false;
    }
    if (revents & (POLLIN | POLLHUP)) {
        for (;;) {
            if (!p.have_header) {
                size_t want = sizeof(rctl_camera_header) - p.got;
                ssize_t n = read(p.fd, p.buf + p.got, want);
                if (n < 0) {
                    if (errno == EINTR) continue;
                    if (errno == EAGAIN || errno == EWOULDBLOCK) break;
                    close(p.fd);
                    p.fd = -1;
                    return false;
                }
                if (n == 0) {
                    close(p.fd);
                    p.fd = -1;
                    return false;
                }
                p.got += (size_t)n;
                if (p.got < sizeof(rctl_camera_header)) continue;
                rctl_camera_header hdr;
                memcpy(&hdr, p.buf, sizeof(hdr));
                uint32_t len = ntohl(hdr.length_be);
                if (ntohl(hdr.magic_be) != RCTL_CAMERA_MAGIC ||
                    hdr.version != RCTL_CAMERA_VERSION ||
                    hdr.type != RCTL_CAMERA_MSG_HELLO ||
                    len > kMaxHelloPayload) {
                    close(p.fd);
                    p.fd = -1;
                    return false;
                }
                p.body_len = len;
                p.have_header = true;
            }
            size_t total = sizeof(rctl_camera_header) + p.body_len;
            if (p.got < total) {
                ssize_t n = read(p.fd, p.buf + p.got, total - p.got);
                if (n < 0) {
                    if (errno == EINTR) continue;
                    if (errno == EAGAIN || errno == EWOULDBLOCK) break;
                    close(p.fd);
                    p.fd = -1;
                    return false;
                }
                if (n == 0) {
                    close(p.fd);
                    p.fd = -1;
                    return false;
                }
                p.got += (size_t)n;
                if (p.got < total) continue;
            }

            // Complete HELLO received without over-reading into VIDEO frames.
            rctl_camera_header hdr;
            memcpy(&hdr, p.buf, sizeof(hdr));
            uint64_t message_generation = camera_ntoh64(hdr.generation_be);
            uint64_t epoch = 0;
            bool admitted = false;
            pthread_mutex_lock(&g_camera_lock);
            if (g_camera_enabled && message_generation == g_camera_generation) {
                if (g_camera_clients.fetch_add(1, std::memory_order_relaxed) < kMaxCameraClients) {
                    epoch = ++g_camera_owner_epoch;
                    camera_sanitize_owner(g_camera_owner, sizeof(g_camera_owner),
                                          p.buf + sizeof(rctl_camera_header), p.body_len);
                    g_camera_last_frame_ms = 0;
                    admitted = true;
                } else {
                    g_camera_clients.fetch_sub(1, std::memory_order_relaxed);
                }
            }
            pthread_mutex_unlock(&g_camera_lock);

            if (!admitted) {
                close(p.fd);
                p.fd = -1;
                return false;
            }

            // Restore blocking mode with no receive timeout (matches base: paused
            // live camera streams must remain open across silent intervals).
            int fd = p.fd;
            p.fd = -1;
            camera_set_nonblock(fd, false);
            CameraClientArgs *args = new (std::nothrow) CameraClientArgs{ fd, message_generation, epoch };
            pthread_t thread;
            if (args && pthread_create(&thread, NULL, camera_client_main, args) == 0) {
                pthread_detach(thread);
            } else {
                delete args;
                g_camera_clients.fetch_sub(1, std::memory_order_relaxed);
                close(fd);
            }
            return false;
        }
    }
    if (now >= p.deadline_ms) {
        close(p.fd);
        p.fd = -1;
        return false;
    }
    return true;
}

// Single non-blocking poll() loop handles pre-HELLO handshakes with a strict
// monotonic deadline and oldest-pending eviction, so silent or slowloris
// sockets cannot spawn threads or starve an authentic CameraAgent.
static void *camera_listener_main(void *raw_listener) {
    int listener = (int)(intptr_t)raw_listener;
    camera_set_nonblock(listener, true);
    int one = 1;
    std::vector<PendingHello> pending(kMaxPendingHello);
    size_t pending_count = 0;
    struct pollfd pfds[1 + kMaxPendingHello];

    for (;;) {
        int timeout_ms = -1;
        if (pending_count > 0) {
            uint64_t now = camera_now_ms();
            uint64_t min_deadline = pending[0].deadline_ms;
            for (size_t i = 1; i < pending_count; ++i) {
                if (pending[i].deadline_ms < min_deadline) min_deadline = pending[i].deadline_ms;
            }
            timeout_ms = (min_deadline > now) ? (int)(min_deadline - now) : 0;
        }
        pfds[0].fd = listener;
        pfds[0].events = POLLIN;
        pfds[0].revents = 0;
        for (size_t i = 0; i < pending_count; ++i) {
            pfds[1 + i].fd = pending[i].fd;
            pfds[1 + i].events = POLLIN;
            pfds[1 + i].revents = 0;
        }
        int rc = poll(pfds, (nfds_t)(1 + pending_count), timeout_ms);
        if (rc < 0) {
            if (errno == EINTR) continue;
            usleep(50000);
            continue;
        }
        uint64_t now = camera_now_ms();

        // Service pending pre-HELLO sockets (compact on close/promotion).
        size_t i = 0;
        while (i < pending_count) {
            if (!service_pending_hello(pending[i], pfds[1 + i].revents, now)) {
                pending_count--;
                if (i < pending_count) {
                    pending[i] = pending[pending_count];
                    pfds[1 + i] = pfds[1 + pending_count];
                }
                continue;
            }
            ++i;
        }

        // Drain newly accepted sockets into pending[].
        if (pfds[0].revents & POLLIN) {
            for (;;) {
                int fd = accept(listener, NULL, NULL);
                if (fd < 0) {
                    if (errno == EINTR) continue;
                    if (errno == EMFILE || errno == ENFILE) usleep(10000);
                    break;
                }
                camera_set_cloexec(fd);
                setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
                camera_set_nonblock(fd, true);
                size_t slot;
                if (pending_count >= kMaxPendingHello) {
                    slot = 0;
                    for (size_t k = 1; k < pending_count; ++k) {
                        if (pending[k].deadline_ms < pending[slot].deadline_ms) slot = k;
                    }
                    close(pending[slot].fd);
                } else {
                    slot = pending_count++;
                }
                pending[slot].fd = fd;
                pending[slot].deadline_ms = now + kHelloTimeoutMs;
                pending[slot].body_len = 0;
                pending[slot].got = 0;
                pending[slot].have_header = false;
            }
        }
    }
}

// Idle-silent lease watchdog: sleeps on condvar with zero wakeups while live
// camera is disabled, and sleeps until the exact lease deadline when active.
static void *camera_watchdog_main(void *) {
    for (;;) {
        bool expired = false;
        int position = 1, fps = 10, bitrate = 1500000;
        void (*expired_cb)(void) = NULL;
        pthread_mutex_lock(&g_camera_lock);
        while (!g_camera_enabled || !g_camera_lease_deadline_ms) {
            pthread_cond_wait(&g_camera_watchdog_cond, &g_camera_lock);
        }
        uint64_t now = camera_now_ms();
        if (now <= g_camera_lease_deadline_ms) {
            uint64_t wait_ms = (g_camera_lease_deadline_ms - now) + 50;
            struct timespec rel = { (time_t)(wait_ms / 1000ULL), (long)((wait_ms % 1000ULL) * 1000000ULL) };
            pthread_cond_timedwait_relative_np(&g_camera_watchdog_cond, &g_camera_lock, &rel);
            now = camera_now_ms();
        }
        expired = g_camera_enabled && g_camera_lease_deadline_ms && now > g_camera_lease_deadline_ms;
        position = g_camera_position;
        fps = g_camera_fps;
        bitrate = g_camera_bitrate;
        expired_cb = g_camera_expired_cb;
        pthread_mutex_unlock(&g_camera_lock);
        if (expired) {
            rctl_camera_set_enabled(false, position, fps, bitrate);
            if (expired_cb) expired_cb();
        }
    }
}

bool rctl_camera_ingest_start(void) {
    int listener = socket(AF_INET, SOCK_STREAM, 0);
    if (listener < 0) return false;
    camera_set_cloexec(listener);
    int one = 1;
    setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    struct sockaddr_in address;
    memset(&address, 0, sizeof(address));
    address.sin_family = AF_INET;
    address.sin_port = htons(RCTL_CAMERA_INGEST_PORT);
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(listener, (struct sockaddr *)&address, sizeof(address)) != 0 ||
        listen(listener, 64) != 0) {
        close(listener);
        return false;
    }
    pthread_t thread;
    if (pthread_create(&thread, NULL, camera_listener_main, (void *)(intptr_t)listener) != 0) {
        close(listener);
        return false;
    }
    pthread_detach(thread);
    pthread_t watchdog;
    if (pthread_create(&watchdog, NULL, camera_watchdog_main, NULL) == 0)
        pthread_detach(watchdog);
    return true;
}

void rctl_camera_set_expired_cb(void (*callback)(void)) {
    pthread_mutex_lock(&g_camera_lock);
    g_camera_expired_cb = callback;
    pthread_mutex_unlock(&g_camera_lock);
}

uint64_t rctl_camera_set_enabled(bool enabled, int position, int fps, int bitrate_bps) {
    if (position != 2) position = 1;
    if (fps < 5) fps = 5;
    if (fps > 30) fps = 30;
    if (bitrate_bps < 300000) bitrate_bps = 300000;
    if (bitrate_bps > 5000000) bitrate_bps = 5000000;

    pthread_mutex_lock(&g_camera_lock);
    bool changed = enabled != g_camera_enabled || position != g_camera_position ||
                   fps != g_camera_fps || bitrate_bps != g_camera_bitrate;
    g_camera_enabled = enabled;
    g_camera_position = position;
    g_camera_fps = fps;
    g_camera_bitrate = bitrate_bps;
    g_camera_lease_deadline_ms = enabled ? camera_now_ms() + 30000 : 0;
    if (changed) {
        g_camera_generation++;
        g_camera_owner_epoch++;
        g_camera_last_frame_ms = 0;
        g_camera_owner[0] = 0;
    }
    uint64_t generation = g_camera_generation;
    pthread_cond_signal(&g_camera_watchdog_cond);
    pthread_mutex_unlock(&g_camera_lock);

    if (changed) notify_post("com.greatlove.rctl.cam.sync");
    if (!enabled) rctl_camera_record_stop();
    return generation;
}

uint64_t rctl_camera_set_active(bool enabled) {
    pthread_mutex_lock(&g_camera_lock);
    int position = g_camera_position;
    int fps = g_camera_fps;
    int bitrate = g_camera_bitrate;
    pthread_mutex_unlock(&g_camera_lock);
    return rctl_camera_set_enabled(enabled, position, fps, bitrate);
}

void rctl_camera_renew_lease(void) {
    pthread_mutex_lock(&g_camera_lock);
    if (g_camera_enabled) {
        g_camera_lease_deadline_ms = camera_now_ms() + 30000;
        pthread_cond_signal(&g_camera_watchdog_cond);
    }
    pthread_mutex_unlock(&g_camera_lock);
}

bool rctl_camera_is_enabled(void) {
    pthread_mutex_lock(&g_camera_lock);
    bool enabled = g_camera_enabled;
    pthread_mutex_unlock(&g_camera_lock);
    return enabled;
}

char *rctl_camera_agent_state_json(void) {
    pthread_mutex_lock(&g_camera_lock);
    bool enabled = g_camera_enabled;
    int position = g_camera_position;
    int fps = g_camera_fps;
    int bitrate = g_camera_bitrate;
    uint64_t generation = g_camera_generation;
    pthread_mutex_unlock(&g_camera_lock);
    char *json = (char *)malloc(256);
    if (!json) return NULL;
    snprintf(json, 256,
             "{\"enabled\":%s,\"position\":\"%s\",\"generation\":%llu,\"fps\":%d,\"bitrate\":%d}",
             enabled ? "true" : "false", position == 2 ? "front" : "back",
             (unsigned long long)generation, fps, bitrate);
    return json;
}

static void camera_prune_exited_agents_locked() {
    for (auto generation = g_camera_agents.begin(); generation != g_camera_agents.end();) {
        for (auto agent = generation->second.begin(); agent != generation->second.end();) {
            if (kill(agent->second, 0) < 0 && errno == ESRCH) agent = generation->second.erase(agent);
            else ++agent;
        }
        if (generation->second.empty()) generation = g_camera_agents.erase(generation);
        else ++generation;
    }
}

char *rctl_camera_agent_state_owned(const char *agent, uint64_t stopped_generation, int process_id) {
    if (!agent || strlen(agent) != 32 || strspn(agent, "0123456789abcdef") != 32 || process_id < 2) return NULL;
    pthread_mutex_lock(&g_camera_lock);
    camera_prune_exited_agents_locked();
    for (auto stopped = g_camera_agents.begin(); stopped != g_camera_agents.end() && stopped->first <= stopped_generation;) {
        stopped->second.erase(agent);
        if (stopped->second.empty()) stopped = g_camera_agents.erase(stopped);
        else ++stopped;
    }
    const bool enabled = g_camera_enabled;
    if (enabled) {
        auto &agents = g_camera_agents[g_camera_generation];
        if (agents.count(agent) || agents.size() < 32) agents[agent] = process_id;
        else { pthread_mutex_unlock(&g_camera_lock); return NULL; }
    }
    bool bounded = g_camera_agents.size() < 64;
    char *state = (char *)malloc(256);
    if (state) {
        snprintf(state, 256,
                 "{\"enabled\":%s,\"position\":\"%s\",\"generation\":%llu,\"fps\":%d,\"bitrate\":%d}",
                 enabled ? "true" : "false", g_camera_position == 2 ? "front" : "back",
                 (unsigned long long)g_camera_generation, g_camera_fps, g_camera_bitrate);
    }
    pthread_mutex_unlock(&g_camera_lock);
    if (!bounded) { free(state); return NULL; }
    return state;
}

bool rctl_camera_generation_retired(uint64_t generation) {
    pthread_mutex_lock(&g_camera_lock);
    camera_prune_exited_agents_locked();
    bool retired = !g_camera_agents.count(generation);
    pthread_mutex_unlock(&g_camera_lock);
    return retired;
}

char *rctl_camera_status_json(void) {
    pthread_mutex_lock(&g_camera_lock);
    bool enabled = g_camera_enabled;
    int position = g_camera_position;
    int fps = g_camera_fps;
    int bitrate = g_camera_bitrate;
    uint64_t generation = g_camera_generation;
    uint64_t frames = g_camera_frames;
    uint64_t bytes = g_camera_bytes;
    uint64_t last = g_camera_last_frame_ms;
    char owner[sizeof(g_camera_owner)];
    memcpy(owner, g_camera_owner, sizeof(owner));
    pthread_mutex_unlock(&g_camera_lock);

    pthread_mutex_lock(&g_record_lock);
    bool recording = g_camera_recorder != NULL;
    uint64_t record_bytes = rctl_ts_recorder_bytes(g_camera_recorder);
    uint64_t record_ms = rctl_ts_recorder_duration_ms(g_camera_recorder);
    if (!recording) {
        record_bytes = g_record_last_bytes;
        record_ms = g_record_last_ms;
    }
    pthread_mutex_unlock(&g_record_lock);
    if (!recording) {
        struct stat st;
        if (stat(RCTL_CAMERA_RECORD_PATH, &st) == 0) record_bytes = (uint64_t)st.st_size;
    }

    uint64_t age = last ? camera_now_ms() - last : 0;
    const char *state = !enabled ? "off" : (last && age < 2500 ? "live" : "waiting_for_app");
    char *json = (char *)malloc(768);
    if (!json) return NULL;
    snprintf(json, 768,
             "{\"enabled\":%s,\"state\":\"%s\",\"position\":\"%s\",\"generation\":%llu,"
             "\"fps\":%d,\"bitrate\":%d,\"owner\":\"%s\",\"frames\":%llu,\"bytes\":%llu,\"last_frame_ms\":%llu,"
             "\"recording\":%s,\"record_bytes\":%llu,\"record_ms\":%llu,\"record_path\":\"%s\"}",
             enabled ? "true" : "false", state, position == 2 ? "front" : "back",
             (unsigned long long)generation, fps, bitrate, owner,
             (unsigned long long)frames, (unsigned long long)bytes,
             (unsigned long long)(last ? age : 0), recording ? "true" : "false",
             (unsigned long long)record_bytes, (unsigned long long)record_ms,
             RCTL_CAMERA_RECORD_PATH);
    return json;
}

bool rctl_camera_record_start(void) {
    if (!rctl_camera_is_enabled()) return false;
    mkdir("/var/mobile/Library/Caches/com.greatlove.rctl", 0755);
    pthread_mutex_lock(&g_record_lock);
    if (!rctl_camera_is_enabled()) {
        pthread_mutex_unlock(&g_record_lock);
        return false;
    }
    if (g_camera_recorder) rctl_ts_recorder_close(g_camera_recorder);
    g_camera_recorder = rctl_ts_recorder_open(RCTL_CAMERA_RECORD_PATH);
    bool ok = g_camera_recorder != NULL;
    if (ok) {
        g_record_last_bytes = 0;
        g_record_last_ms = 0;
    }
    pthread_mutex_unlock(&g_record_lock);
    if (ok) notify_post("com.greatlove.rctl.cam.keyframe");
    return ok;
}

void rctl_camera_record_stop(void) {
    pthread_mutex_lock(&g_record_lock);
    rctl_ts_recorder *recorder = g_camera_recorder;
    g_camera_recorder = NULL;
    if (recorder) {
        g_record_last_bytes = rctl_ts_recorder_bytes(recorder);
        g_record_last_ms = rctl_ts_recorder_duration_ms(recorder);
    }
    pthread_mutex_unlock(&g_record_lock);
    rctl_ts_recorder_close(recorder);
}

void rctl_camera_record_discard(void) {
    rctl_camera_record_stop();
    unlink(RCTL_CAMERA_RECORD_PATH);
    pthread_mutex_lock(&g_record_lock);
    g_record_last_bytes = 0;
    g_record_last_ms = 0;
    pthread_mutex_unlock(&g_record_lock);
}
