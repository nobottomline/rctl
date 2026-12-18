// rctlaudio — guarded mediaserverd system-audio agent.
//
// The dylib ships as an inactive payload. rctld enables it on demand by copying
// it into the active MobileSubstrate path, creating a capture marker, and
// restarting mediaserverd. Audio callbacks only copy supported Linear PCM into a
// bounded queue; socket I/O runs on a worker thread.

#import <Foundation/Foundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <AudioUnit/AudioUnit.h>
#import <pthread.h>
#import <substrate.h>
#import <sys/socket.h>
#import <sys/un.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <time.h>
#import <sys/stat.h>
#import <errno.h>
#import <stdlib.h>
#import <string.h>
#import <math.h>
#import <dlfcn.h>
#include <atomic>
#include <new>
#import "ipc/Ipc.h"
#import "audio/CapturePCM.h"
#import "audio/AudioCaptureRing.h"

#define RCTL_AUDIO_SOURCE_LOG "/tmp/rctl-audio.log"
#define RCTL_AUDIO_SOURCE_MARKER "/tmp/rctl-audio-tone"
#define RCTL_AUDIO_CAPTURE_MARKER "/tmp/rctl-audio-capture"
#define RCTL_AUDIO_PROBE_MARKER "/tmp/rctl-audio-probe"
#define RCTL_AUDIO_SOURCE_RATE 48000
#define RCTL_AUDIO_SOURCE_FRAMES 960
#define RCTL_CAPTURE_LEASE_SEC 150  // self-disable if the marker isn't re-touched within this window

static FILE *as_log_open(void) {
    return fopen(RCTL_AUDIO_SOURCE_LOG, "a");
}

static void as_log(const char *msg) {
    FILE *f = as_log_open();
    if (!f) return;
    fprintf(f, "[%ld pid=%d] %s\n", (long)time(NULL), getpid(), msg);
    fclose(f);
}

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

static void put_be16(uint8_t *p, uint16_t v) {
    p[0] = (uint8_t)(v >> 8);
    p[1] = (uint8_t)v;
}

#if !defined(__BYTE_ORDER__) || !defined(__ORDER_LITTLE_ENDIAN__) || (__BYTE_ORDER__ != __ORDER_LITTLE_ENDIAN__)
static void put_le16(uint8_t *p, int16_t v) {
    p[0] = (uint8_t)(v & 0xff);
    p[1] = (uint8_t)(((uint16_t)v >> 8) & 0xff);
}
#endif

static bool write_all(int fd, const void *buf, size_t n) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t off = 0;
    while (off < n) {
        ssize_t k = write(fd, p + off, n - off);
        if (k <= 0) { if (k < 0 && errno == EINTR) continue; return false; }
        off += (size_t)k;
    }
    return true;
}

static int connect_unix_audio(void) {
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    struct sockaddr_un a; memset(&a, 0, sizeof(a));
    a.sun_family = AF_UNIX;
    strncpy(a.sun_path, RCTL_AUDIO_IPC_SOCK_PATH, sizeof(a.sun_path) - 1);
    if (connect(fd, (struct sockaddr *)&a, sizeof(a)) == 0) {
        as_log("connected via unix audio socket");
        return fd;
    }
    char line[128];
    snprintf(line, sizeof(line), "unix audio socket connect failed errno=%d %s", errno, strerror(errno));
    as_log(line);
    close(fd);
    return -1;
}

static int connect_tcp_audio(void) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    struct timeval sndto = {.tv_sec = 2, .tv_usec = 0};
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sndto, sizeof(sndto));
    struct sockaddr_in a; memset(&a, 0, sizeof(a));
    a.sin_family = AF_INET;
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    a.sin_port = htons(RCTL_AUDIO_TCP_PORT);
    if (connect(fd, (struct sockaddr *)&a, sizeof(a)) == 0) {
        as_log("connected via tcp audio socket");
        return fd;
    }
    char line[128];
    snprintf(line, sizeof(line), "tcp audio socket connect failed errno=%d %s", errno, strerror(errno));
    as_log(line);
    close(fd);
    return -1;
}

static bool send_pcm_packet(int fd, uint64_t pts_us, uint32_t rate, uint8_t channels,
                            const int16_t *samples, uint16_t frames) {
    if (channels == 0 || channels > 2 || frames == 0 || frames > 4096) return false;
    uint8_t wire[5 + 16 + 4096 * 2 * 2];
    size_t sample_count = (size_t)frames * channels;
    uint32_t payload_len = (uint32_t)(16 + sample_count * 2);
    wire[0] = RCTL_MSG_AUDIO;
    put_be32(wire + 1, payload_len);
    put_be64(wire + 5, pts_us);
    put_be32(wire + 13, rate);
    wire[17] = channels;
    wire[18] = 2;
    put_be16(wire + 19, frames);
#if defined(__BYTE_ORDER__) && defined(__ORDER_LITTLE_ENDIAN__) && (__BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__)
    memcpy(wire + 21, samples, sample_count * sizeof(int16_t));
#else
    for (size_t i = 0; i < sample_count; i++) put_le16(wire + 21 + i * 2, samples[i]);
#endif
    return write_all(fd, wire, 5 + payload_len);
}

static void *tone_thread(void *arg) {
    (void)arg;
    as_log("tone thread starting");
    int fd = connect_unix_audio();
    for (int i = 0; i < 30 && fd < 0; i++) {
        fd = connect_tcp_audio();
        if (fd < 0) usleep(100000);
    }
    if (fd < 0) {
        as_log("audio socket connect failed on all transports");
        return NULL;
    }
    usleep(2000000); // allow an external /stream test reader to be active after mediaserverd restart

    int16_t samples[RCTL_AUDIO_SOURCE_FRAMES];
    double phase = 0.0;
    int sent = 0;
    for (int n = 0; n < 150; n++) {
        for (int i = 0; i < RCTL_AUDIO_SOURCE_FRAMES; i++) {
            samples[i] = (int16_t)(sin(phase * 2.0 * M_PI) * 4200.0);
            phase += 440.0 / (double)RCTL_AUDIO_SOURCE_RATE;
            if (phase >= 1.0) phase -= 1.0;
        }
        if (!send_pcm_packet(fd, (uint64_t)n * 20000, RCTL_AUDIO_SOURCE_RATE, 1,
                             samples, RCTL_AUDIO_SOURCE_FRAMES)) break;
        sent++;
        usleep(20000);
    }
    close(fd);

    char line[96];
    snprintf(line, sizeof(line), "tone thread done packets=%d", sent);
    as_log(line);
    return NULL;
}

static std::atomic<rctl::AudioCaptureRing *> gCaptureRing{nullptr};
static dispatch_semaphore_t gCaptureWake = nil;
static std::atomic<bool> gCaptureEnabled{false};
static std::atomic<bool> gConsumerWaiting{false};
static std::atomic<int> gCaptureProducers{0};
static bool gProbe = false;   // Phase 0: verbose input-path logging, gated by RCTL_AUDIO_PROBE_MARKER
static bool gCaptureWorkerStarted = false;
static std::atomic<int64_t> gCaptureDeadline{0};
static std::atomic<uint64_t> gCaptureSkippedFormats{0};
static std::atomic<bool> gCaptureTtlExpired{false};
static OSStatus (*orig_AudioQueueEnqueueBuffer)(AudioQueueRef, AudioQueueBufferRef,
                                                UInt32, const AudioStreamPacketDescription *) = NULL;
static OSStatus (*orig_AudioQueueEnqueueBufferWithParameters)(AudioQueueRef, AudioQueueBufferRef,
                                                              UInt32, const AudioStreamPacketDescription *,
                                                              UInt32, UInt32, UInt32,
                                                              const AudioQueueParameterEvent *,
                                                              const AudioTimeStamp *, AudioTimeStamp *) = NULL;
static OSStatus (*orig_AudioUnitRender)(AudioUnit, AudioUnitRenderActionFlags *,
                                        const AudioTimeStamp *, UInt32, UInt32,
                                        AudioBufferList *) = NULL;

static rctl::AudioCaptureRing *alloc_capture_ring(void) {
    static_assert(alignof(rctl::AudioCaptureRing) <= 64, "AudioCaptureRing alignment exceeds 64B");
    void *raw = nullptr;
    if (posix_memalign(&raw, 64, sizeof(rctl::AudioCaptureRing)) != 0 || !raw) return nullptr;
    return new (raw) rctl::AudioCaptureRing();
}

static void free_capture_ring(rctl::AudioCaptureRing *ring) {
    if (!ring) return;
    ring->~AudioCaptureRing();
    free(ring);
}

// Wait-free producer guard so capture_worker can safely free the ~1 MB ring
// after capture disables (Idle means idle) without racing realtime audio threads.
struct CaptureProducerGuard {
    bool active = false;
    rctl::AudioCaptureRing *ring = nullptr;
    CaptureProducerGuard() noexcept {
        if (!gCaptureEnabled.load(std::memory_order_acquire)) return;
        gCaptureProducers.fetch_add(1, std::memory_order_seq_cst);
        rctl::AudioCaptureRing *r = gCaptureRing.load(std::memory_order_acquire);
        if (!gCaptureEnabled.load(std::memory_order_seq_cst) || !r) {
            gCaptureProducers.fetch_sub(1, std::memory_order_release);
            return;
        }
        ring = r;
        active = true;
    }
    ~CaptureProducerGuard() noexcept {
        if (active) gCaptureProducers.fetch_sub(1, std::memory_order_release);
    }
};

static inline void wake_capture_worker(void) {
    // Formal C++11 Dekker fence paired with capture_worker's seq_cst fence after
    // gConsumerWaiting.store(true) so publish/disable vs sleep cannot lose a wake.
    std::atomic_thread_fence(std::memory_order_seq_cst);
    if (gCaptureWake &&
        gConsumerWaiting.load(std::memory_order_relaxed) &&
        gConsumerWaiting.exchange(false, std::memory_order_acq_rel)) {
        dispatch_semaphore_signal(gCaptureWake);
    }
}

static void drain_stale_slots(rctl::AudioCaptureRing *ring) {
    if (!ring) return;
    rctl::AudioCaptureRing::Slot *stale = nullptr;
    uint64_t stalePos = 0;
    for (size_t i = 0; i < rctl::AudioCaptureRing::kSlots && ring->try_pop(&stale, &stalePos); ++i) {
        ring->release(stale, stalePos);
    }
}

static void *capture_worker(void *arg) {
    (void)arg;
    as_log("capture worker starting");
    rctl::AudioCaptureRing *ring = gCaptureRing.load(std::memory_order_acquire);
    int fd = -1;
    while (fd < 0 && gCaptureEnabled.load(std::memory_order_acquire)) {
        drain_stale_slots(ring);
        fd = connect_tcp_audio();
        if (fd < 0) usleep(250000);
    }
    if (fd >= 0) drain_stale_slots(ring);
    int sent = 0;
    for (;;) {
        rctl::AudioCaptureRing::Slot *slot = nullptr;
        uint64_t pos = 0;
        if (!ring || !ring->try_pop(&slot, &pos)) {
            if (!gCaptureEnabled.load(std::memory_order_acquire)) break;
            gConsumerWaiting.store(true, std::memory_order_relaxed);
            std::atomic_thread_fence(std::memory_order_seq_cst);
            if (!ring || !ring->try_pop(&slot, &pos)) {
                if (!gCaptureEnabled.load(std::memory_order_acquire)) {
                    gConsumerWaiting.store(false, std::memory_order_relaxed);
                    break;
                }
                dispatch_semaphore_wait(gCaptureWake, dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC));
                gConsumerWaiting.store(false, std::memory_order_relaxed);
                continue;
            }
            gConsumerWaiting.store(false, std::memory_order_relaxed);
        }

        if (fd < 0 || !write_all(fd, slot->wireData(), slot->totalBytes)) {
            ring->release(slot, pos);
            if (fd >= 0) close(fd);
            fd = -1;
            while (fd < 0 && gCaptureEnabled.load(std::memory_order_acquire)) {
                drain_stale_slots(ring);
                fd = connect_tcp_audio();
                if (fd < 0) usleep(250000);
            }
            if (fd >= 0) drain_stale_slots(ring);
            continue;
        }
        ring->release(slot, pos);
        sent++;
        if ((sent % 250) == 0) {
            char line[160];
            snprintf(line, sizeof(line), "capture packets sent=%d dropped=%llu skipped=%llu",
                     sent,
                     (unsigned long long)ring->dropped.load(std::memory_order_relaxed),
                     (unsigned long long)gCaptureSkippedFormats.load(std::memory_order_relaxed));
            as_log(line);
        }
    }
    if (fd >= 0) close(fd);
    // Quiesce any active audio callback before freeing the ~1 MB capture ring.
    gCaptureRing.store(nullptr, std::memory_order_release);
    std::atomic_thread_fence(std::memory_order_seq_cst);
    while (gCaptureProducers.load(std::memory_order_acquire) != 0) {
        usleep(1000);
    }
    uint64_t dropped = 0;
    if (ring) {
        dropped = ring->dropped.load(std::memory_order_relaxed);
        free_capture_ring(ring);
    }
    if (gCaptureTtlExpired.exchange(false, std::memory_order_relaxed)) {
        as_log("capture TTL expired; disabled capture");
    }
    char line[160];
    snprintf(line, sizeof(line), "capture worker stopped sent=%d dropped=%llu skipped=%llu",
             sent,
             (unsigned long long)dropped,
             (unsigned long long)gCaptureSkippedFormats.load(std::memory_order_relaxed));
    as_log(line);
    return NULL;
}

static void *capture_watchdog(void *arg) {
    (void)arg;
    // Lease, not a one-shot TTL: rctld re-touches RCTL_AUDIO_CAPTURE_MARKER every ~60s
    // while a viewer is listening, so the deadline keeps sliding forward and audio
    // stays up. If rctld stops (viewer gone / daemon died), the marker goes stale and
    // capture self-disables -- the mediaserverd tap never lingers unattended.
    for (;;) {
        sleep(20);
        if (!gCaptureEnabled.load(std::memory_order_acquire)) break;
        struct stat stbuf;
        time_t now = time(NULL);
        bool fresh = (stat(RCTL_AUDIO_CAPTURE_MARKER, &stbuf) == 0) &&
                     ((now - stbuf.st_mtime) <= RCTL_CAPTURE_LEASE_SEC);
        if (fresh) {
            gCaptureDeadline.store((int64_t)now + RCTL_CAPTURE_LEASE_SEC, std::memory_order_release);
        } else {
            gCaptureEnabled.store(false, std::memory_order_seq_cst);
            if (gCaptureWake) dispatch_semaphore_signal(gCaptureWake);
            as_log("capture lease expired (marker stale); disabled capture");
            break;
        }
    }
    return NULL;
}

static bool capture_format_supported(const AudioStreamBasicDescription *asbd) {
    return asbd && rctl_capture_pcm_supported(*asbd);
}

// Ring enqueue performs zero allocations, zero locks, and zero disk/socket I/O
// (CoreAudio property queries remain pre-existing in the hook entrypoints).
static void enqueue_interleaved_samples(const AudioStreamBasicDescription *asbd,
                                        const void *data, uint32_t byte_size) {
    if (!data || byte_size == 0) return;
    CaptureProducerGuard guard;
    if (!guard.active) return;
    int64_t deadline = gCaptureDeadline.load(std::memory_order_relaxed);
    if (deadline && (int64_t)time(NULL) >= deadline) {
        gCaptureTtlExpired.store(true, std::memory_order_relaxed);
        gCaptureEnabled.store(false, std::memory_order_seq_cst);
        wake_capture_worker();
        return;
    }
    if (!capture_format_supported(asbd)) {
        gCaptureSkippedFormats.fetch_add(1, std::memory_order_relaxed);
        return;
    }
    if ((asbd->mFormatFlags & kAudioFormatFlagIsNonInterleaved) && asbd->mChannelsPerFrame > 1) return;

    uint32_t channels = asbd->mChannelsPerFrame;
    uint32_t bytes_per_frame = asbd->mBytesPerFrame;
    uint32_t frames_total = byte_size / bytes_per_frame;
    if (frames_total == 0) return;
    uint32_t frames = frames_total > rctl::AudioCaptureRing::kMaxFrames ? rctl::AudioCaptureRing::kMaxFrames : frames_total;
    size_t sample_count = (size_t)frames * channels;

    rctl::AudioCaptureRing::Slot *slot = nullptr;
    uint64_t pos = 0;
    if (!guard.ring->try_claim(&slot, &pos)) return;

    int16_t *dst = slot->samples();
    if (asbd->mBitsPerChannel == 16) {
        memcpy(dst, data, sample_count * sizeof(int16_t));
    } else {
        rctl_capture_float_to_s16((const float *)data, dst, sample_count);
    }

    uint64_t dur_us = (uint64_t)((double)frames * 1000000.0 / asbd->mSampleRate);
    uint64_t pts = guard.ring->ptsUs.fetch_add(dur_us, std::memory_order_relaxed);
    uint32_t rate = (uint32_t)(asbd->mSampleRate + 0.5);
    rctl::AudioCaptureRing::write_header(slot, RCTL_MSG_AUDIO, pts, rate, (uint8_t)channels, (uint16_t)frames);
    guard.ring->publish(slot, pos);
    wake_capture_worker();
}

static void maybe_capture_audioqueue(AudioQueueRef aq, AudioQueueBufferRef buffer) {
    if (!gCaptureEnabled.load(std::memory_order_acquire) || !aq || !buffer ||
        !buffer->mAudioData || buffer->mAudioDataByteSize == 0) return;

    AudioStreamBasicDescription asbd;
    UInt32 sz = sizeof(asbd);
    if (AudioQueueGetProperty(aq, kAudioQueueProperty_StreamDescription, &asbd, &sz) != noErr) return;
    if (sz < sizeof(asbd) || !capture_format_supported(&asbd)) {
        gCaptureSkippedFormats.fetch_add(1, std::memory_order_relaxed);
        return;
    }
    enqueue_interleaved_samples(&asbd, buffer->mAudioData, buffer->mAudioDataByteSize);
}

static void maybe_capture_audiounit(AudioUnit unit, UInt32 bus, UInt32 frames, AudioBufferList *ioData) {
    if (!gCaptureEnabled.load(std::memory_order_acquire) || !unit || !ioData || frames == 0) return;
    AudioStreamBasicDescription asbd;
    UInt32 sz = sizeof(asbd);
    OSStatus st = AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat,
                                       kAudioUnitScope_Output, bus, &asbd, &sz);
    if (st != noErr || sz < sizeof(asbd)) {
        st = AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat,
                                  kAudioUnitScope_Input, bus, &asbd, &sz);
        if (st != noErr || sz < sizeof(asbd)) return;
    }

    if (ioData->mNumberBuffers == 1) {
        AudioBuffer *b = &ioData->mBuffers[0];
        if (!b->mData || !capture_format_supported(&asbd) || b->mNumberChannels != asbd.mChannelsPerFrame) return;
        uint32_t count = MIN(frames, b->mDataByteSize / asbd.mBytesPerFrame);
        enqueue_interleaved_samples(&asbd, b->mData, count * asbd.mBytesPerFrame);
        return;
    }

    if (!capture_format_supported(&asbd) || !(asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) ||
        asbd.mChannelsPerFrame != ioData->mNumberBuffers) {
        gCaptureSkippedFormats.fetch_add(1, std::memory_order_relaxed);
        return;
    }

    CaptureProducerGuard guard;
    if (!guard.active) return;

    int64_t deadline = gCaptureDeadline.load(std::memory_order_relaxed);
    if (deadline && (int64_t)time(NULL) >= deadline) {
        gCaptureTtlExpired.store(true, std::memory_order_relaxed);
        gCaptureEnabled.store(false, std::memory_order_seq_cst);
        wake_capture_worker();
        return;
    }

    uint32_t channels = ioData->mNumberBuffers;
    uint32_t frames_avail = frames > rctl::AudioCaptureRing::kMaxFrames ? rctl::AudioCaptureRing::kMaxFrames : frames;
    unsigned bytesPerSample = asbd.mBitsPerChannel / 8;
    for (uint32_t c = 0; c < channels; c++) {
        if (!rctl_capture_plane_fits(ioData->mBuffers[c], frames_avail, bytesPerSample)) return;
    }

    rctl::AudioCaptureRing::Slot *slot = nullptr;
    uint64_t pos = 0;
    if (!guard.ring->try_claim(&slot, &pos)) return;

    int16_t *dst = slot->samples();
    if (channels == 2) {
        if (asbd.mBitsPerChannel == 16) {
            rctl_capture_planar_s16_to_s16_stereo((const int16_t *)ioData->mBuffers[0].mData,
                                                  (const int16_t *)ioData->mBuffers[1].mData,
                                                  dst, frames_avail);
        } else {
            rctl_capture_planar_float_to_s16_stereo((const float *)ioData->mBuffers[0].mData,
                                                    (const float *)ioData->mBuffers[1].mData,
                                                    dst, frames_avail);
        }
    } else {
        if (asbd.mBitsPerChannel == 16) {
            memcpy(dst, ioData->mBuffers[0].mData, (size_t)frames_avail * sizeof(int16_t));
        } else {
            rctl_capture_float_to_s16((const float *)ioData->mBuffers[0].mData, dst, frames_avail);
        }
    }

    uint64_t dur_us = (uint64_t)((double)frames_avail * 1000000.0 / asbd.mSampleRate);
    uint64_t pts = guard.ring->ptsUs.fetch_add(dur_us, std::memory_order_relaxed);
    uint32_t rate = (uint32_t)(asbd.mSampleRate + 0.5);
    rctl::AudioCaptureRing::write_header(slot, RCTL_MSG_AUDIO, pts, rate, (uint8_t)channels, (uint16_t)frames_avail);
    guard.ring->publish(slot, pos);
    wake_capture_worker();
}

static OSStatus hook_AudioQueueEnqueueBuffer(AudioQueueRef inAQ, AudioQueueBufferRef inBuffer,
                                             UInt32 inNumPacketDescs,
                                             const AudioStreamPacketDescription *inPacketDescs) {
    maybe_capture_audioqueue(inAQ, inBuffer);
    return orig_AudioQueueEnqueueBuffer(inAQ, inBuffer, inNumPacketDescs, inPacketDescs);
}

static OSStatus hook_AudioQueueEnqueueBufferWithParameters(AudioQueueRef inAQ, AudioQueueBufferRef inBuffer,
                                                           UInt32 inNumPacketDescs,
                                                           const AudioStreamPacketDescription *inPacketDescs,
                                                           UInt32 inTrimFramesAtStart,
                                                           UInt32 inTrimFramesAtEnd,
                                                           UInt32 inNumParamValues,
                                                           const AudioQueueParameterEvent *inParamValues,
                                                           const AudioTimeStamp *inStartTime,
                                                           AudioTimeStamp *outActualStartTime) {
    maybe_capture_audioqueue(inAQ, inBuffer);
    return orig_AudioQueueEnqueueBufferWithParameters(inAQ, inBuffer, inNumPacketDescs, inPacketDescs,
                                                      inTrimFramesAtStart, inTrimFramesAtEnd,
                                                      inNumParamValues, inParamValues,
                                                      inStartTime, outActualStartTime);
}

// Phase 0 probe: log every Nth AudioUnitRender's format/bus/scope/peak so we can
// see WHERE the mic PCM appears in mediaserverd -- which unit/bus/scope carries
// non-silent input while an app records (Voice Memos / Discord). Diagnostics only.
static void probe_log_au(AudioUnit unit, UInt32 bus, UInt32 frames, AudioBufferList *io) {
    static unsigned gProbeN = 0;
    if ((++gProbeN & 0x0f) != 0) return;   // ~1 in 16
    AudioStreamBasicDescription a; UInt32 sz = sizeof(a);
    const char *scope = "out";
    if (AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, bus, &a, &sz) != noErr || sz < sizeof(a)) {
        scope = "in"; sz = sizeof(a);
        if (AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, bus, &a, &sz) != noErr) return;
    }
    long peak = 0;
    if (io && io->mNumberBuffers > 0 && io->mBuffers[0].mData && io->mBuffers[0].mDataByteSize) {
        const AudioBuffer *b = &io->mBuffers[0];
        if ((a.mFormatFlags & kAudioFormatFlagIsSignedInteger) && a.mBitsPerChannel == 16) {
            const int16_t *s = (const int16_t *)b->mData; uint32_t n = b->mDataByteSize / 2;
            for (uint32_t i = 0; i < n; i++) { int v = s[i] < 0 ? -s[i] : s[i]; if (v > peak) peak = v; }
        } else if (a.mBitsPerChannel == 32) {
            const float *f = (const float *)b->mData; uint32_t n = b->mDataByteSize / 4;
            for (uint32_t i = 0; i < n; i++) {
                int16_t sv = rctl_capture_float_s16(f[i]);
                long iv = sv < 0 ? -(long)sv : (long)sv;
                if (iv > peak) peak = iv;
            }
        }
    }
    char line[224];
    snprintf(line, sizeof line, "PROBE AUR unit=%p bus=%u nbuf=%u frames=%u rate=%.0f ch=%u bits=%u flags=0x%08x scope=%s peak=%ld",
             (void *)unit, (unsigned)bus, io ? (unsigned)io->mNumberBuffers : 0, (unsigned)frames,
             a.mSampleRate, (unsigned)a.mChannelsPerFrame, (unsigned)a.mBitsPerChannel, (unsigned)a.mFormatFlags, scope, peak);
    as_log(line);
}

static OSStatus hook_AudioUnitRender(AudioUnit inUnit, AudioUnitRenderActionFlags *ioActionFlags,
                                     const AudioTimeStamp *inTimeStamp, UInt32 inOutputBusNumber,
                                     UInt32 inNumberFrames, AudioBufferList *ioData) {
    OSStatus st = orig_AudioUnitRender(inUnit, ioActionFlags, inTimeStamp, inOutputBusNumber,
                                       inNumberFrames, ioData);
    if (st == noErr) {
        if (gProbe) probe_log_au(inUnit, inOutputBusNumber, inNumberFrames, ioData);
        // A silent render need not initialize its sample storage. Never transmit
        // stale contents as sound; downstream playback drains naturally.
        if (!ioActionFlags || !(*ioActionFlags & kAudioUnitRenderAction_OutputIsSilence))
            maybe_capture_audiounit(inUnit, inOutputBusNumber, inNumberFrames, ioData);
    }
    return st;
}

static void start_capture_hook(void) {
    if (gCaptureWorkerStarted) return;
    rctl::AudioCaptureRing *ring = alloc_capture_ring();
    if (!ring) {
        as_log("capture ring allocation failed");
        return;
    }
    gCaptureWake = dispatch_semaphore_create(0);
    if (!gCaptureWake) {
        free_capture_ring(ring);
        as_log("capture semaphore create failed");
        return;
    }
    gCaptureRing.store(ring, std::memory_order_release);
    gCaptureEnabled.store(true, std::memory_order_release);
    gCaptureDeadline.store((int64_t)time(NULL) + RCTL_CAPTURE_LEASE_SEC, std::memory_order_release);
    pthread_t t;
    if (pthread_create(&t, NULL, capture_worker, NULL) == 0) {
        pthread_detach(t);
        gCaptureWorkerStarted = true;
    } else {
        as_log("capture worker create failed");
        gCaptureEnabled.store(false, std::memory_order_release);
        gCaptureRing.store(nullptr, std::memory_order_release);
        gCaptureWake = nil;
        free_capture_ring(ring);
        return;
    }
    pthread_t wt;
    if (pthread_create(&wt, NULL, capture_watchdog, NULL) == 0) pthread_detach(wt);

    char line[96];
    snprintf(line, sizeof(line), "capture enabled lease=%ds", RCTL_CAPTURE_LEASE_SEC);
    as_log(line);

    void *sym = dlsym(RTLD_DEFAULT, "AudioQueueEnqueueBuffer");
    if (sym) {
        MSHookFunction(sym, (void *)hook_AudioQueueEnqueueBuffer, (void **)&orig_AudioQueueEnqueueBuffer);
        as_log("AudioQueueEnqueueBuffer hook installed");
    } else {
        as_log("AudioQueueEnqueueBuffer symbol missing");
    }

    sym = dlsym(RTLD_DEFAULT, "AudioQueueEnqueueBufferWithParameters");
    if (sym) {
        MSHookFunction(sym, (void *)hook_AudioQueueEnqueueBufferWithParameters,
                       (void **)&orig_AudioQueueEnqueueBufferWithParameters);
        as_log("AudioQueueEnqueueBufferWithParameters hook installed");
    } else {
        as_log("AudioQueueEnqueueBufferWithParameters symbol missing");
    }

    sym = dlsym(RTLD_DEFAULT, "AudioUnitRender");
    if (sym) {
        MSHookFunction(sym, (void *)hook_AudioUnitRender, (void **)&orig_AudioUnitRender);
        as_log("AudioUnitRender hook installed");
    } else {
        as_log("AudioUnitRender symbol missing");
    }
}

%ctor {
    @autoreleasepool {
        NSString *proc = [[NSProcessInfo processInfo] processName] ?: @"?";
        if (![proc isEqualToString:@"mediaserverd"]) return;
        gProbe = (access(RCTL_AUDIO_PROBE_MARKER, F_OK) == 0);

        if (access(RCTL_AUDIO_CAPTURE_MARKER, F_OK) == 0) {
            as_log("loaded with capture marker; installing hook");
            start_capture_hook();
            return;
        }

        if (access(RCTL_AUDIO_SOURCE_MARKER, F_OK) != 0) {
            as_log("loaded without marker; idle");
            return;
        }

        as_log("loaded with marker; starting tone thread");
        pthread_t t;
        if (pthread_create(&t, NULL, tone_thread, NULL) == 0) pthread_detach(t);
        else as_log("tone thread create failed");
    }
}
