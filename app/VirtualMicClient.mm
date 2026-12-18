#import <AudioToolbox/AudioToolbox.h>
#import <Foundation/Foundation.h>
#import <arpa/inet.h>
#import <atomic>
#import <cerrno>
#import <cstring>
#import <netinet/in.h>
#import <new>
#import <mutex>
#import <notify.h>
#import <pthread.h>
#import <sys/socket.h>
#import <time.h>
#import <unistd.h>

#import "net/VirtualMicServer.h"
#import "audio/VirtualMicDSP.h"
#import "audio/VirtualMicFormat.h"
#import "VirtualMicClient.h"

static const uint16_t kVirtualMicPort = RCTL_VIRTUAL_MIC_PORT;
// Power-of-two capacity (>2s at 48 kHz) turns ring wrap modulo into a 1-cycle bitmask.
static const size_t kRingSamples = 131072;
static const size_t kRingMask = kRingSamples - 1;
static_assert((kRingSamples & kRingMask) == 0, "kRingSamples must be a power of two");
// Allocate only after the process filter has rejected SpringBoard. A namespace-
// scope array of C++ atomics runs initialization before any constructor guard
// and can prevent later Substitute payloads from loading in SpringBoard.
static std::atomic<int16_t> *g_ring = nullptr;
static_assert(std::atomic<int16_t>::is_always_lock_free, "virtual mic samples must stay realtime-safe");
static std::atomic<uint64_t> g_reset_epoch{0};
static std::mutex g_socket_mutex;
static std::mutex g_ring_producer_mutex;
static int g_receiver_socket = -1;
static std::atomic<uint64_t> g_write{0};
static std::atomic<uint64_t> g_read{0};
static std::atomic<uint64_t> g_last_render_ms{0};
static std::atomic<uint64_t> g_last_packet_ms{0};
static std::atomic<bool> g_capture_seen{false};
static std::atomic<AudioUnit> g_pending_unit{nullptr};
static std::atomic<AudioUnit> g_configured_unit{nullptr};
static std::atomic<uint64_t> g_format_rate{0};
static std::atomic<uint32_t> g_format_flags{0};
static std::atomic<uint32_t> g_format_bits{0};
static std::atomic<uint32_t> g_format_channels{0};

static inline void advance_read_monotonic(uint64_t target) {
    uint64_t cur = g_read.load(std::memory_order_acquire);
    while (cur < target &&
           !g_read.compare_exchange_weak(cur, target, std::memory_order_acq_rel, std::memory_order_acquire)) {}
}

static uint64_t monotonic_ms(void) {
    timespec now = {};
    clock_gettime(CLOCK_MONOTONIC, &now);
    return static_cast<uint64_t>(now.tv_sec) * 1000 + static_cast<uint64_t>(now.tv_nsec / 1000000);
}

enum FormatReadResult {
    FormatReadOK,
    FormatReadUnsupportedUnit,
    FormatReadTransientFailure,
};

static FormatReadResult read_input_format(AudioUnit unit, AudioStreamBasicDescription *format) {
    if (!unit || !format) return FormatReadUnsupportedUnit;
    AudioComponent component = AudioComponentInstanceGetComponent(unit);
    AudioComponentDescription description = {};
    if (!component || AudioComponentGetDescription(component, &description) != noErr) {
        return FormatReadTransientFailure;
    }
    if (description.componentType != kAudioUnitType_Output ||
        (description.componentSubType != kAudioUnitSubType_RemoteIO &&
         description.componentSubType != kAudioUnitSubType_VoiceProcessingIO)) {
        return FormatReadUnsupportedUnit;
    }
    UInt32 size = sizeof(*format);
    if (AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output,
                             1, format, &size) == noErr &&
        format->mFormatID == kAudioFormatLinearPCM && format->mSampleRate >= 8000) {
        return FormatReadOK;
    }
    return FormatReadTransientFailure;
}

static void publish_format(AudioUnit unit, const AudioStreamBasicDescription &format) {
    uint64_t rate = 0;
    static_assert(sizeof(rate) == sizeof(format.mSampleRate), "sample rate storage must match");
    memcpy(&rate, &format.mSampleRate, sizeof(rate));
    g_format_rate.store(rate, std::memory_order_relaxed);
    g_format_flags.store(format.mFormatFlags, std::memory_order_relaxed);
    g_format_bits.store(format.mBitsPerChannel, std::memory_order_relaxed);
    g_format_channels.store(format.mChannelsPerFrame, std::memory_order_relaxed);
    g_configured_unit.store(unit, std::memory_order_release);
}

static bool load_format(AudioUnit unit, AudioStreamBasicDescription *format) {
    if (!format || g_configured_unit.load(std::memory_order_acquire) != unit) return false;
    uint64_t rate = g_format_rate.load(std::memory_order_relaxed);
    memcpy(&format->mSampleRate, &rate, sizeof(rate));
    format->mFormatID = kAudioFormatLinearPCM;
    format->mFormatFlags = g_format_flags.load(std::memory_order_relaxed);
    format->mBitsPerChannel = g_format_bits.load(std::memory_order_relaxed);
    format->mChannelsPerFrame = g_format_channels.load(std::memory_order_relaxed);
    return true;
}

static void *format_main(void *) {
    pthread_setname_np("com.greatlove.rctl.vmic.format");
    AudioUnit lastUnsupportedUnit = nullptr;
    for (;;) {
        AudioUnit pending = g_pending_unit.load(std::memory_order_acquire);
        if (!pending || pending == g_configured_unit.load(std::memory_order_acquire) ||
            pending == lastUnsupportedUnit) {
            usleep(g_capture_seen.load(std::memory_order_acquire) ? 100000 : 250000);
            continue;
        }
        AudioStreamBasicDescription format = {};
        FormatReadResult result = read_input_format(pending, &format);
        if (result == FormatReadOK) {
            lastUnsupportedUnit = nullptr;
            publish_format(pending, format);
        } else if (result == FormatReadUnsupportedUnit) {
            lastUnsupportedUnit = pending;
        } else {
            usleep(200000);
        }
    }
    return nullptr;
}

static void ring_clear(void) {
    std::lock_guard<std::mutex> lock(g_ring_producer_mutex);
    uint64_t write = g_write.load(std::memory_order_acquire);
    advance_read_monotonic(write);
    g_last_packet_ms.store(0, std::memory_order_release);
}

static void ring_push(const int16_t *samples, size_t count) {
    if (!g_ring || !samples || !count) return;
    if (count > kRingSamples) { samples += count - kRingSamples; count = kRingSamples; }
    uint64_t write = g_write.load(std::memory_order_relaxed);
    uint64_t nextWrite = write + count;
    // Advance read BEFORE overwriting slots if the ring would overflow, keeping
    // the consumer's read window valid and strictly monotonic.
    uint64_t read = g_read.load(std::memory_order_acquire);
    if (nextWrite > read && nextWrite - read > kRingSamples) {
        advance_read_monotonic(nextWrite - kRingSamples);
    }
    size_t idx = static_cast<size_t>(write & kRingMask);
    size_t first = kRingSamples - idx;
    if (first > count) first = count;
    for (size_t i = 0; i < first; ++i)
        g_ring[idx + i].store(samples[i], std::memory_order_relaxed);
    for (size_t i = first; i < count; ++i)
        g_ring[i - first].store(samples[i], std::memory_order_relaxed);
    g_write.store(nextWrite, std::memory_order_release);
    g_last_packet_ms.store(monotonic_ms(), std::memory_order_release);
}

// 1=complete, 0=closed/error, -1=receive timeout before any bytes arrived.
static int read_exact(int fd, void *buffer, size_t length) {
    uint8_t *bytes = static_cast<uint8_t *>(buffer);
    bool started = false;
    while (length) {
        ssize_t got = recv(fd, bytes, length, 0);
        if (got < 0) {
            if (errno == EINTR) continue;
            if (!started && (errno == EAGAIN || errno == EWOULDBLOCK)) return -1;
            return 0;
        }
        if (got == 0) return 0;
        started = true;
        bytes += got;
        length -= static_cast<size_t>(got);
    }
    return 1;
}

static void *receiver_main(void *) {
    pthread_setname_np("com.greatlove.rctl.vmic.client");
    bool firstConnection = true;
    for (;;) {
        if (!firstConnection)
            while (!g_capture_seen.load(std::memory_order_acquire)) usleep(250000);
        firstConnection = false;
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) { sleep(1); continue; }
        int one = 1;
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
        sockaddr_in address = {};
        address.sin_family = AF_INET;
        address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        address.sin_port = htons(kVirtualMicPort);
        if (connect(fd, reinterpret_cast<sockaddr *>(&address), sizeof(address)) != 0) {
            close(fd); sleep(1); continue;
        }
        timeval timeout = {.tv_sec = 1, .tv_usec = 0};
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
        {std::lock_guard<std::mutex> lock(g_socket_mutex);g_receiver_socket=fd;}
        ring_clear();
        for (;;) {
            uint64_t epoch=g_reset_epoch.load(std::memory_order_acquire);
            uint32_t networkLength = 0;
            int headerResult = read_exact(fd, &networkLength, sizeof(networkLength));
            if (headerResult < 0) {
                uint64_t lastRender = g_last_render_ms.load(std::memory_order_acquire);
                uint64_t now = monotonic_ms();
                if (lastRender && now > lastRender && now - lastRender > 10000) {
                    g_capture_seen.store(false, std::memory_order_release);
                    break;
                }
                continue;
            }
            if (headerResult == 0) break;
            uint32_t length = ntohl(networkLength);
            if (!length || length > 5760 * sizeof(int16_t) || (length & 1)) break;
            int16_t samples[5760];
            if (read_exact(fd, samples, length) != 1) break;
            {std::lock_guard<std::mutex> lock(g_ring_producer_mutex);
            if(epoch!=g_reset_epoch.load(std::memory_order_acquire))break;
            ring_push(samples, length / sizeof(int16_t));}
        }
        {std::lock_guard<std::mutex> lock(g_socket_mutex);g_receiver_socket=-1;close(fd);}
        ring_clear();
        uint64_t lastRender = g_last_render_ms.load(std::memory_order_acquire);
        uint64_t now = monotonic_ms();
        if (lastRender && now > lastRender && now - lastRender > 10000)
            g_capture_seen.store(false, std::memory_order_release);
        else
            usleep(500000);
    }
    return nullptr;
}

static void replace_input(const AudioStreamBasicDescription &format, UInt32 frames,
                          AudioBufferList *io) {
    if (!io || !io->mNumberBuffers || !frames) return;
    bool supported = ((format.mFormatFlags & kAudioFormatFlagIsFloat) && format.mBitsPerChannel == 32) ||
                     ((format.mFormatFlags & kAudioFormatFlagIsSignedInteger) &&
                      (format.mBitsPerChannel == 16 || format.mBitsPerChannel == 32));
    if (!supported) return;
    uint64_t lastPacket = g_last_packet_ms.load(std::memory_order_acquire);
    uint64_t now = monotonic_ms();
    if (!lastPacket || (now > lastPacket && now - lastPacket > 600)) return;

    uint64_t write = g_write.load(std::memory_order_acquire);
    uint64_t read = g_read.load(std::memory_order_acquire);
    uint64_t newRead = read;
    static thread_local RCTLVirtualMicResampler resampler;
    if (!rctl_virtual_mic_render_abl(resampler, g_ring, kRingSamples, write, read, 48000.0,
                                     format, frames, 4800, 2880, io, &newRead)) return;
    advance_read_monotonic(newRead);
}

static bool infer_format(AudioBufferList *buffers, UInt32 frames,
                         AudioStreamBasicDescription *format) {
    if (!buffers || !buffers->mNumberBuffers || !frames || !format) return false;
    const AudioBuffer &first = buffers->mBuffers[0];
    UInt32 channels = MAX(1u, first.mNumberChannels);
    uint64_t samples = static_cast<uint64_t>(frames) * channels;
    if (!first.mData || !samples || first.mDataByteSize % samples) return false;
    UInt32 bytesPerSample = first.mDataByteSize / samples;
    if (bytesPerSample != sizeof(float) && bytesPerSample != sizeof(int16_t)) return false;
    for (UInt32 i = 1; i < buffers->mNumberBuffers; i++) {
        const AudioBuffer &buffer = buffers->mBuffers[i];
        UInt32 bufferChannels = MAX(1u, buffer.mNumberChannels);
        uint64_t bufferSamples = static_cast<uint64_t>(frames) * bufferChannels;
        if (!buffer.mData || !bufferSamples ||
            buffer.mDataByteSize != bufferSamples * bytesPerSample) return false;
    }
    format->mSampleRate = 48000.0;
    format->mFormatID = kAudioFormatLinearPCM;
    format->mFormatFlags = kAudioFormatFlagIsPacked |
        (bytesPerSample == sizeof(float) ? kAudioFormatFlagIsFloat
                                         : kAudioFormatFlagIsSignedInteger);
    if (buffers->mNumberBuffers > 1) format->mFormatFlags |= kAudioFormatFlagIsNonInterleaved;
    format->mBitsPerChannel = bytesPerSample * 8;
    format->mChannelsPerFrame = buffers->mNumberBuffers > 1 ? 1 : channels;
    return true;
}

OSStatus rctl_virtual_mic_process(AudioUnit unit, AudioUnitRenderActionFlags *flags,
                                  const AudioTimeStamp *timestamp, UInt32 bus, UInt32 frames,
                                  AudioBufferList *io, OSStatus status) {
    (void)flags;
    (void)timestamp;
    if (status != noErr || !g_ring || !unit || bus != 1) return status;
    g_last_render_ms.store(monotonic_ms(), std::memory_order_release);
    g_capture_seen.store(true, std::memory_order_release);
    g_pending_unit.store(unit, std::memory_order_release);
    AudioStreamBasicDescription format = {};
    if (!load_format(unit, &format) && !infer_format(io, frames, &format)) return status;
    replace_input(format, frames, io);
    return status;
}

extern "C" void rctl_virtual_mic_activate(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        g_ring = new (std::nothrow) std::atomic<int16_t>[kRingSamples]();
        if (!g_ring) return;
        int resetToken=0;
        notify_register_dispatch("com.greatlove.rctl.vmic.reset",&resetToken,dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^(int){
            g_reset_epoch.fetch_add(1);ring_clear();
            std::lock_guard<std::mutex> lock(g_socket_mutex);if(g_receiver_socket>=0)shutdown(g_receiver_socket,SHUT_RDWR);
        });
        pthread_t receiver;
        if (pthread_create(&receiver, nullptr, receiver_main, nullptr) == 0)
            pthread_detach(receiver);
        pthread_t format;
        if (pthread_create(&format, nullptr, format_main, nullptr) == 0)
            pthread_detach(format);
    });
}
