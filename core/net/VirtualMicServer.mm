#import "net/VirtualMicServer.h"

#import <Foundation/Foundation.h>
#import <arpa/inet.h>
#import <atomic>
#import <chrono>
#import <cstring>
#import <errno.h>
#import <fcntl.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <notify.h>
#import <pthread.h>
#import <sys/socket.h>
#import <unistd.h>

static const uint16_t kVirtualMicPort = RCTL_VIRTUAL_MIC_PORT;
static const size_t kMaxQueuedFrames = 8;
static const size_t kMaxClients = 8;
static const size_t kMaxFrameSamples = 5760;

// Fixed-size pre-allocated slot: stores [4B BE byte-length][PCM samples]
// contiguously so pushes do zero heap allocations and broadcasts issue one
// send() syscall per client.
struct VirtualMicSlot {
    uint8_t wire[4 + kMaxFrameSamples * sizeof(int16_t)];
    size_t wire_bytes;
    size_t sample_count;
    uint64_t generation;
};

// Keep process-lifetime state trivially destructible so detached server
// threads never race C++ static destructors at process exit.
static std::atomic<int> g_route{RCTL_TALK_SPEAKER};
static pthread_mutex_t g_clients_mutex = PTHREAD_MUTEX_INITIALIZER;
static int g_clients[kMaxClients];
static size_t g_client_count = 0;
static pthread_mutex_t g_queue_mutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_queue_cond = PTHREAD_COND_INITIALIZER;
static VirtualMicSlot g_ring[kMaxQueuedFrames];
static size_t g_ring_head = 0;
static size_t g_ring_count = 0;
static bool g_sender_stop = false;
static std::atomic<uint64_t> g_generation{1};
static std::atomic<uint64_t> g_last_notify_ms{0};
static std::atomic<uint64_t> g_frames_pushed{0};
static std::atomic<uint64_t> g_frames_broadcast{0};

static void set_cloexec(int fd) {
    int flags = fcntl(fd, F_GETFD, 0);
    if (flags >= 0) (void)fcntl(fd, F_SETFD, flags | FD_CLOEXEC);
}

static uint64_t monotonic_ms(void) {
    return static_cast<uint64_t>(std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count());
}

static void notify_active_app(void) {
    uint64_t now = monotonic_ms();
    uint64_t prior = g_last_notify_ms.load(std::memory_order_relaxed);
    if (now - prior < 1000 ||
        !g_last_notify_ms.compare_exchange_strong(prior, now, std::memory_order_relaxed)) return;
    notify_post("com.greatlove.rctl.vmic.active");
}

static bool write_all(int fd, const void *buffer, size_t length) {
    const uint8_t *bytes = static_cast<const uint8_t *>(buffer);
    while (length) {
        ssize_t written = send(fd, bytes, length, 0);
        if (written < 0 && errno == EINTR) continue;
        if (written <= 0) return false;
        bytes += written;
        length -= static_cast<size_t>(written);
    }
    return true;
}

static void broadcast(const VirtualMicSlot &slot) {
    pthread_mutex_lock(&g_clients_mutex);
    if (slot.generation != g_generation.load(std::memory_order_acquire)) {
        pthread_mutex_unlock(&g_clients_mutex);
        return;
    }
    size_t keep = 0;
    for (size_t i = 0; i < g_client_count; ++i) {
        int fd = g_clients[i];
        if (!write_all(fd, slot.wire, slot.wire_bytes)) {
            close(fd);
        } else {
            g_clients[keep++] = fd;
        }
    }
    g_client_count = keep;
    if (g_client_count > 0) {
        g_frames_broadcast.fetch_add(slot.sample_count, std::memory_order_relaxed);
    }
    pthread_mutex_unlock(&g_clients_mutex);
}

static void *sender_main(void *) {
    pthread_setname_np("com.greatlove.rctl.vmic.send");
    VirtualMicSlot local;
    for (;;) {
        pthread_mutex_lock(&g_queue_mutex);
        while (g_ring_count == 0 && !g_sender_stop) {
            pthread_cond_wait(&g_queue_cond, &g_queue_mutex);
        }
        if (g_sender_stop && g_ring_count == 0) {
            pthread_mutex_unlock(&g_queue_mutex);
            break;
        }
        const VirtualMicSlot &front = g_ring[g_ring_head];
        local.wire_bytes = front.wire_bytes;
        local.sample_count = front.sample_count;
        local.generation = front.generation;
        memcpy(local.wire, front.wire, front.wire_bytes);
        g_ring_head = (g_ring_head + 1) % kMaxQueuedFrames;
        g_ring_count--;
        pthread_mutex_unlock(&g_queue_mutex);
        if (local.sample_count > 0) broadcast(local);
    }
    return nullptr;
}

static void *accept_main(void *rawListener) {
    pthread_setname_np("com.greatlove.rctl.vmic.accept");
    int listener = static_cast<int>(reinterpret_cast<intptr_t>(rawListener));
    int one = 1;
    for (;;) {
        int client = accept(listener, nullptr, nullptr);
        if (client < 0) {
            if (errno == EINTR) continue;
            usleep(100000);
            continue;
        }
        set_cloexec(client);
        setsockopt(client, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
#ifdef SO_NOSIGPIPE
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
        timeval timeout = {.tv_sec = 0, .tv_usec = 100000};
        setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
        pthread_mutex_lock(&g_clients_mutex);
        if (g_client_count >= kMaxClients) close(client);
        else g_clients[g_client_count++] = client;
        pthread_mutex_unlock(&g_clients_mutex);
    }
    return nullptr;
}

int rctl_vmic_server_start(void) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    static int result = 0;
    static auto start_impl = +[] {
        int listener = socket(AF_INET, SOCK_STREAM, 0);
        if (listener < 0) return;
        set_cloexec(listener);
        int one = 1;
        setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
        sockaddr_in address = {};
        address.sin_family = AF_INET;
        address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        address.sin_port = htons(kVirtualMicPort);
        if (bind(listener, reinterpret_cast<sockaddr *>(&address), sizeof(address)) != 0 ||
            listen(listener, 8) != 0) {
            close(listener);
            return;
        }
        pthread_t acceptThread;
        pthread_t senderThread;
        pthread_mutex_lock(&g_queue_mutex);
        g_sender_stop = false;
        pthread_mutex_unlock(&g_queue_mutex);
        if (pthread_create(&senderThread, nullptr, sender_main, nullptr) != 0) {
            close(listener);
            return;
        }
        if (pthread_create(&acceptThread, nullptr, accept_main,
                           reinterpret_cast<void *>(static_cast<intptr_t>(listener))) != 0) {
            close(listener);
            pthread_mutex_lock(&g_queue_mutex);
            g_sender_stop = true;
            pthread_cond_broadcast(&g_queue_cond);
            pthread_mutex_unlock(&g_queue_mutex);
            pthread_join(senderThread, nullptr);
            return;
        }
        pthread_detach(acceptThread);
        pthread_detach(senderThread);
        result = 1;
    };
    pthread_once(&once, start_impl);
    return result;
}

void rctl_vmic_push(const int16_t *pcm, int frames) {
    if (g_route.load(std::memory_order_relaxed) == RCTL_TALK_SPEAKER) return;
    rctl_vmic_push_routed(pcm, frames);
}

void rctl_vmic_push_routed(const int16_t *pcm, int frames) {
    if (!pcm || frames <= 0 || frames > (int)kMaxFrameSamples) return;
    notify_active_app();
    g_frames_pushed.fetch_add(static_cast<uint64_t>(frames), std::memory_order_relaxed);
    const uint32_t pcm_bytes = static_cast<uint32_t>(frames) * sizeof(int16_t);
    const uint32_t header = htonl(pcm_bytes);
    pthread_mutex_lock(&g_queue_mutex);
    if (g_ring_count >= kMaxQueuedFrames) {
        g_ring_head = (g_ring_head + 1) % kMaxQueuedFrames;
        g_ring_count--;
    }
    VirtualMicSlot &slot = g_ring[(g_ring_head + g_ring_count) % kMaxQueuedFrames];
    memcpy(slot.wire, &header, sizeof(header));
    memcpy(slot.wire + sizeof(header), pcm, pcm_bytes);
    slot.wire_bytes = sizeof(header) + pcm_bytes;
    slot.sample_count = static_cast<size_t>(frames);
    slot.generation = g_generation.load(std::memory_order_acquire);
    g_ring_count++;
    pthread_cond_signal(&g_queue_cond);
    pthread_mutex_unlock(&g_queue_mutex);
}

void rctl_vmic_clear(void) {
    pthread_mutex_lock(&g_queue_mutex);
    g_generation.fetch_add(1, std::memory_order_acq_rel);
    g_ring_head = 0;
    g_ring_count = 0;
    pthread_mutex_unlock(&g_queue_mutex);
    // Drain/fence all old writes before returning. App receivers clear their
    // realtime rings on EOF and on the independent reset notification.
    pthread_mutex_lock(&g_clients_mutex);
    for (size_t i = 0; i < g_client_count; ++i) {
        shutdown(g_clients[i], SHUT_RDWR);
        close(g_clients[i]);
    }
    g_client_count = 0;
    pthread_mutex_unlock(&g_clients_mutex);
    notify_post("com.greatlove.rctl.vmic.reset");
}

void rctl_vmic_set_route(int route) {
    if (route < RCTL_TALK_SPEAKER || route > RCTL_TALK_BOTH) route = RCTL_TALK_SPEAKER;
    g_route.store(route, std::memory_order_relaxed);
}

int rctl_vmic_route(void) {
    return g_route.load(std::memory_order_relaxed);
}

size_t rctl_vmic_client_count(void) {
    pthread_mutex_lock(&g_clients_mutex);
    size_t count = g_client_count;
    pthread_mutex_unlock(&g_clients_mutex);
    return count;
}

uint64_t rctl_vmic_frames_pushed(void) {
    return g_frames_pushed.load(std::memory_order_relaxed);
}

uint64_t rctl_vmic_frames_broadcast(void) {
    return g_frames_broadcast.load(std::memory_order_relaxed);
}
