// BenchMediaHotPaths.mm — Host benchmark suite for device-media hot paths.
//
// Compile & run:
//   xcrun --sdk macosx clang++ -O2 -std=c++17 -fobjc-arc -Icore \
//     tests/BenchMediaHotPaths.mm \
//     core/audio/VirtualMicDSP.cpp \
//     core/encode/H264Encoder.mm \
//     core/input/GameKeyboard.mm \
//     core/input/GamePointer.mm \
//     -framework Foundation -framework Accelerate -framework CoreVideo \
//     -framework CoreMedia -framework VideoToolbox -framework IOSurface \
//     -framework QuartzCore -framework AudioToolbox \
//     -o /tmp/rctl-bench-media && /tmp/rctl-bench-media

#import <Foundation/Foundation.h>
#import <Accelerate/Accelerate.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <IOSurface/IOSurface.h>
#import <QuartzCore/QuartzCore.h>
#import <VideoToolbox/VideoToolbox.h>

#include "audio/CapturePCM.h"
#include "audio/VirtualMicDSP.h"
#include "capture/DisplayGeometry.h"
#include "encode/H264Encoder.h"
#include "input/GameKeyboard.h"
#include "input/GamePointer.h"
#include "input/KeyboardLease.h"
#include "input/PointerEvents.h"
#include "input/PointerLease.h"
#include "input/ScriptValidation.h"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <dlfcn.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <vector>

// Darwin libc malloc_logger hook for exact allocation counting (zero impact when NULL).
typedef void(malloc_logger_t)(uint32_t type_flags, uintptr_t zone_ptr, uintptr_t arg2,
                              uintptr_t arg3, uintptr_t return_val, uint32_t num_hot_frames_to_skip);
extern "C" malloc_logger_t *malloc_logger;

static std::atomic<uint64_t> gAllocs{0};
static std::atomic<uint64_t> gFrees{0};
static std::atomic<uint64_t> gAllocBytes{0};
static std::atomic<bool> gTrackAllocs{false};
static pthread_t gTrackedThread;
static std::atomic<bool> gTrackAllThreads{false};

static void bench_malloc_logger(uint32_t type, uintptr_t arg1, uintptr_t arg2, uintptr_t arg3,
                                uintptr_t result, uint32_t) {
    (void)arg1;
    if (!gTrackAllocs.load(std::memory_order_relaxed)) return;
    if (!gTrackAllThreads.load(std::memory_order_relaxed) &&
        !pthread_equal(pthread_self(), gTrackedThread)) return;
    constexpr uint32_t kAlloc = 2;
    constexpr uint32_t kDealloc = 4;
    if ((type & (kAlloc | kDealloc)) == (kAlloc | kDealloc)) {
        // realloc: arg2 = old ptr, arg3 = new size
        if (result) {
            gAllocs.fetch_add(1, std::memory_order_relaxed);
            gAllocBytes.fetch_add((uint64_t)arg3, std::memory_order_relaxed);
        }
    } else if (type & kAlloc) {
        if (result) {
            gAllocs.fetch_add(1, std::memory_order_relaxed);
            gAllocBytes.fetch_add((uint64_t)arg2, std::memory_order_relaxed);
        }
    } else if (type & kDealloc) {
        if (arg2) gFrees.fetch_add(1, std::memory_order_relaxed);
    }
}

struct AllocScope {
    uint64_t allocs = 0;
    uint64_t frees = 0;
    uint64_t bytes = 0;
    void begin(bool allThreads = false) {
        gTrackedThread = pthread_self();
        gTrackAllThreads.store(allThreads, std::memory_order_relaxed);
        gAllocs.store(0, std::memory_order_relaxed);
        gFrees.store(0, std::memory_order_relaxed);
        gAllocBytes.store(0, std::memory_order_relaxed);
        malloc_logger = bench_malloc_logger;
        gTrackAllocs.store(true, std::memory_order_release);
    }
    void end() {
        gTrackAllocs.store(false, std::memory_order_release);
        malloc_logger = nullptr;
        allocs = gAllocs.load(std::memory_order_relaxed);
        frees = gFrees.load(std::memory_order_relaxed);
        bytes = gAllocBytes.load(std::memory_order_relaxed);
    }
};

static uint64_t now_ns() {
    static mach_timebase_info_data_t tb = [] {
        mach_timebase_info_data_t info;
        mach_timebase_info(&info);
        return info;
    }();
    return (mach_absolute_time() * tb.numer) / tb.denom;
}

static volatile uint64_t gSink = 0;

struct Stats {
    double p50_ns;
    double p99_ns;
    double mean_ns;
    double ops_per_sec;
};

static Stats summarize(std::vector<uint64_t> &samples_ns) {
    std::sort(samples_ns.begin(), samples_ns.end());
    uint64_t sum = 0;
    for (uint64_t v : samples_ns) sum += v;
    size_t n = samples_ns.size();
    double mean = n ? (double)sum / (double)n : 0.0;
    double p50 = n ? (double)samples_ns[n / 2] : 0.0;
    double p99 = n ? (double)samples_ns[(n * 99) / 100] : 0.0;
    double ops = mean > 0.0 ? 1e9 / mean : 0.0;
    return {p50, p99, mean, ops};
}

// -----------------------------------------------------------------------------
// 1. DisplayGeometry: 2732x2048 iPad Pro BGRA normalization (rot0/90/180/270)
// -----------------------------------------------------------------------------
static void bench_display_geometry() {
    printf("\n=== 1. DisplayGeometry (2732x2048 BGRA, 64B-aligned stride) ===\n");
    const size_t srcW = 2732, srcH = 2048;
    const size_t srcStride = ((srcW * 4 + 63) & ~63UL);
    uint8_t *srcMem = nullptr;
    posix_memalign((void **)&srcMem, 64, srcStride * srcH);
    for (size_t i = 0; i < srcStride * srcH; i += 4) {
        uint32_t px = 0xFF000000u | (uint32_t)((i * 2654435761u) >> 8);
        memcpy(srcMem + i, &px, 4);
    }

    const unsigned char rots[4] = {0, 1, 2, 3};
    const char *names[4] = {"rot0 (copy)", "rot90 (CCW)", "rot180", "rot270 (iPad Pro CW)"};
    for (int r = 0; r < 4; ++r) {
        unsigned char rot = rots[r];
        size_t dstW = (rot & 1) ? srcH : srcW;
        size_t dstH = (rot & 1) ? srcW : srcH;
        size_t dstStride = ((dstW * 4 + 63) & ~63UL);
        uint8_t *dstMem = nullptr;
        posix_memalign((void **)&dstMem, 64, dstStride * dstH);
        memset(dstMem, 0, dstStride * dstH);

        vImage_Buffer src = {srcMem, srcH, srcW, srcStride};
        vImage_Buffer dst = {dstMem, dstH, dstW, dstStride};

        // Warmup
        for (int i = 0; i < 5; ++i) {
            bool ok = rctl_display_normalize(&src, &dst, rot);
            if (!ok) { fprintf(stderr, "normalize failed rot=%u\n", rot); exit(1); }
        }

        const int iters = 60;
        std::vector<uint64_t> times(iters);
        AllocScope allocs;
        allocs.begin(false);
        for (int i = 0; i < iters; ++i) {
            uint64_t t0 = now_ns();
            bool ok = rctl_display_normalize(&src, &dst, rot);
            uint64_t t1 = now_ns();
            if (!ok) exit(1);
            times[i] = t1 - t0;
            gSink ^= ((uint32_t *)dstMem)[(i * 997) % dstW];
        }
        allocs.end();
        Stats st = summarize(times);
        double bytes_per_frame = (double)srcW * srcH * 4.0 * 2.0; // read + write
        double gbps = (bytes_per_frame / (st.p50_ns * 1e-9)) / 1e9;
        printf("  %-22s: p50=%6.2f ms  p99=%6.2f ms  %6.1f fps  %5.2f GB/s  allocs/op=%.2f\n",
               names[r], st.p50_ns / 1e6, st.p99_ns / 1e6, st.ops_per_sec, gbps,
               (double)allocs.allocs / iters);
        free(dstMem);
    }
    free(srcMem);
}

// -----------------------------------------------------------------------------
// 2. Real VideoToolbox H264Encoder (IOSurface -> Annex-B callback)
// -----------------------------------------------------------------------------
struct EncBenchCtx {
    std::atomic<int> received{0};
    std::atomic<uint64_t> bytes{0};
    std::atomic<int> keyframes{0};
    std::atomic<uint64_t> checksum{0};
};

static void enc_bench_cb(const uint8_t *data, size_t len, bool keyframe, int64_t pts_us, void *ctx) {
    (void)pts_us;
    auto *c = (EncBenchCtx *)ctx;
    c->bytes.fetch_add(len, std::memory_order_relaxed);
    if (keyframe) c->keyframes.fetch_add(1, std::memory_order_relaxed);
    if (len >= 8) {
        uint64_t v = 0;
        memcpy(&v, data, 8);
        c->checksum.fetch_xor(v ^ len, std::memory_order_relaxed);
    }
    c->received.fetch_add(1, std::memory_order_release);
}

static IOSurfaceRef make_test_surface(size_t w, size_t h) {
    NSDictionary *props = @{
        (__bridge id)kIOSurfaceWidth: @(w),
        (__bridge id)kIOSurfaceHeight: @(h),
        (__bridge id)kIOSurfaceBytesPerElement: @(4),
        (__bridge id)kIOSurfacePixelFormat: @((uint32_t)0x42475241),
    };
    IOSurfaceRef s = IOSurfaceCreate((__bridge CFDictionaryRef)props);
    if (!s) return nullptr;
    IOSurfaceLock(s, 0, nullptr);
    uint8_t *base = (uint8_t *)IOSurfaceGetBaseAddress(s);
    size_t bpr = IOSurfaceGetBytesPerRow(s);
    for (size_t y = 0; y < h; ++y) {
        uint32_t *row = (uint32_t *)(base + y * bpr);
        for (size_t x = 0; x < w; ++x) {
            row[x] = 0xFF000000u | (((uint32_t)x & 0xFF) << 16) | (((uint32_t)y & 0xFF) << 8) | ((uint32_t)(x ^ y) & 0xFF);
        }
    }
    IOSurfaceUnlock(s, 0, nullptr);
    return s;
}

static void bench_h264_encoder() {
    printf("\n=== 2. H264Encoder (real VideoToolbox IOSurface -> Annex-B) ===\n");
    struct Case { const char *name; int sw, sh, dw, dh, fps, br; };
    Case cases[] = {
        {"1280x720 native",         1280, 720,  1280, 720,  30, 4000000},
        {"1668x2224 -> 834x1112",   1668, 2224, 834,  1112, 30, 4000000},
    };
    for (const auto &tc : cases) {
        IOSurfaceRef surf = make_test_surface((size_t)tc.sw, (size_t)tc.sh);
        if (!surf) { fprintf(stderr, "IOSurfaceCreate failed\n"); exit(1); }
        EncBenchCtx ctx;
        rctl_encoder *enc = rctl_encoder_create(tc.sw, tc.sh, tc.dw, tc.dh, tc.fps, tc.br, enc_bench_cb, &ctx);
        if (!enc) { fprintf(stderr, "rctl_encoder_create failed\n"); CFRelease(surf); exit(1); }

        // Warmup 10 frames
        for (int i = 0; i < 10; ++i) {
            rctl_encoder_encode(enc, surf, (int64_t)i * 33333);
        }
        // Wait for warmup frames
        uint64_t waitStart = now_ns();
        while (ctx.received.load(std::memory_order_acquire) < 10 && now_ns() - waitStart < 2000000000ULL) usleep(1000);

        const int frames = 120;
        ctx.received.store(0);
        ctx.bytes.store(0);
        ctx.keyframes.store(0);
        std::vector<uint64_t> times(frames);
        AllocScope allocs;
        allocs.begin(true); // include VT callback thread allocations!
        uint64_t tStart = now_ns();
        for (int i = 0; i < frames; ++i) {
            if ((i % 30) == 0) rctl_encoder_request_keyframe(enc);
            uint64_t t0 = now_ns();
            rctl_encoder_encode(enc, surf, (int64_t)(i + 10) * 33333);
            uint64_t t1 = now_ns();
            times[i] = t1 - t0;
        }
        rctl_encoder_destroy(enc);
        uint64_t tEnd = now_ns();
        allocs.end();

        Stats st = summarize(times);
        double total_ms = (double)(tEnd - tStart) / 1e6;
        int rx = ctx.received.load();
        printf("  %-22s: submit p50=%6.1f us  p99=%7.1f us  e2e=%6.1f fps (%d rx, %d idr, %llu KB)  allocs/frame=%.1f  KB_alloc/frame=%.1f\n",
               tc.name, st.p50_ns / 1e3, st.p99_ns / 1e3,
               rx > 0 ? (double)rx / (total_ms / 1e3) : 0.0,
               rx, ctx.keyframes.load(),
               (unsigned long long)(ctx.bytes.load() / 1024),
               rx > 0 ? (double)allocs.allocs / rx : 0.0,
               rx > 0 ? (double)allocs.bytes / (rx * 1024.0) : 0.0);
        gSink ^= ctx.checksum.load();
        CFRelease(surf);
    }
}

// -----------------------------------------------------------------------------
// 3. VirtualMicDSP: resampler + AudioBufferList sink
// -----------------------------------------------------------------------------
struct VmicSinkCtx {
    AudioBufferList *io;
    AudioStreamBasicDescription fmt;
};

// Exact mirror of VirtualMicClient.mm baseline write_sample (used via callback).
static void vmic_baseline_sink(void *raw, uint32_t frame, int16_t sample) {
    auto *ctx = (VmicSinkCtx *)raw;
    const auto &format = ctx->fmt;
    AudioBufferList *io = ctx->io;
    bool nonInterleaved = (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    UInt32 channels = format.mChannelsPerFrame > 1 ? format.mChannelsPerFrame : 1;
    if (format.mFormatFlags & kAudioFormatFlagIsFloat) {
        float value = static_cast<float>(sample) / 32768.0f;
        if (nonInterleaved) {
            for (UInt32 b = 0; b < io->mNumberBuffers; b++) {
                if (io->mBuffers[b].mData && io->mBuffers[b].mDataByteSize >= (frame + 1) * sizeof(float))
                    static_cast<float *>(io->mBuffers[b].mData)[frame] = value;
            }
        } else if (io->mNumberBuffers && io->mBuffers[0].mData &&
                   io->mBuffers[0].mDataByteSize >= (frame + 1) * channels * sizeof(float)) {
            float *out = static_cast<float *>(io->mBuffers[0].mData) + frame * channels;
            for (UInt32 c = 0; c < channels; c++) out[c] = value;
        }
    } else if ((format.mFormatFlags & kAudioFormatFlagIsSignedInteger) && format.mBitsPerChannel == 16) {
        if (nonInterleaved) {
            for (UInt32 b = 0; b < io->mNumberBuffers; b++) {
                if (io->mBuffers[b].mData && io->mBuffers[b].mDataByteSize >= (frame + 1) * sizeof(int16_t))
                    static_cast<int16_t *>(io->mBuffers[b].mData)[frame] = sample;
            }
        } else if (io->mNumberBuffers && io->mBuffers[0].mData &&
                   io->mBuffers[0].mDataByteSize >= (frame + 1) * channels * sizeof(int16_t)) {
            int16_t *out = static_cast<int16_t *>(io->mBuffers[0].mData) + frame * channels;
            for (UInt32 c = 0; c < channels; c++) out[c] = sample;
        }
    }
}

static void bench_virtual_mic_dsp() {
    printf("\n=== 3. VirtualMicDSP (512-frame AudioUnit callback) ===\n");
    constexpr size_t kCap = 96000;
    std::vector<std::atomic<int16_t>> ring(kCap);
    for (size_t i = 0; i < kCap; ++i) {
        ring[i].store((int16_t)(sin((double)i * 0.08) * 16000.0), std::memory_order_relaxed);
    }

    float ch0[512] = {}, ch1[512] = {};
    struct {
        UInt32 mNumberBuffers;
        AudioBuffer mBuffers[2];
    } abl;
    abl.mNumberBuffers = 2;
    abl.mBuffers[0] = {1, sizeof(ch0), ch0};
    abl.mBuffers[1] = {1, sizeof(ch1), ch1};

    AudioStreamBasicDescription fmt = {};
    fmt.mFormatID = kAudioFormatLinearPCM;
    fmt.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved;
    fmt.mBitsPerChannel = 32;
    fmt.mChannelsPerFrame = 2;

    double rates[] = {48000.0, 44100.0, 16000.0};
    const char *names[] = {"48k -> 48k stereo f32", "48k -> 44.1k stereo f32", "48k -> 16k stereo f32"};
    for (int r = 0; r < 3; ++r) {
        fmt.mSampleRate = rates[r];
        VmicSinkCtx ctx = {(AudioBufferList *)&abl, fmt};
        RCTLVirtualMicResampler resampler;
        uint64_t readPos = 0;
        const int iters = 20000;
        std::vector<uint64_t> times(iters);

        // Warmup
        for (int i = 0; i < 200; ++i) {
            uint64_t newRead = readPos;
            resampler.render(ring.data(), kCap, readPos + 4096, readPos, 48000.0, rates[r],
                             512, 4800, 2880, vmic_baseline_sink, &ctx, &newRead);
            readPos = newRead;
        }

        AllocScope allocs;
        allocs.begin(false);
        for (int i = 0; i < iters; ++i) {
            uint64_t newRead = readPos;
            uint64_t t0 = now_ns();
            bool ok = resampler.render(ring.data(), kCap, readPos + 4096, readPos, 48000.0, rates[r],
                                       512, 4800, 2880, vmic_baseline_sink, &ctx, &newRead);
            uint64_t t1 = now_ns();
            if (!ok) { fprintf(stderr, "resampler failed\n"); exit(1); }
            readPos = newRead;
            times[i] = t1 - t0;
            uint32_t bits = 0;
            memcpy(&bits, &ch0[i & 511], 4);
            gSink ^= bits;
        }
        allocs.end();
        Stats st = summarize(times);
        double msamples = (512.0 / (st.p50_ns * 1e-9)) / 1e6;
        printf("  %-24s: p50=%6.0f ns  p99=%6.0f ns  %6.1f MS/s  allocs=%llu\n",
               names[r], st.p50_ns, st.p99_ns, msamples, (unsigned long long)allocs.allocs);
    }
}

// -----------------------------------------------------------------------------
// 4. CapturePCM: Float32 -> S16LE conversion (interleaved & planar stereo)
// -----------------------------------------------------------------------------
static void bench_capture_pcm() {
    printf("\n=== 4. CapturePCM (1024-frame stereo Float32 -> S16LE) ===\n");
    constexpr size_t kFrames = 1024;
    constexpr size_t kSamples = kFrames * 2;
    float inInterleaved[kSamples];
    float inLeft[kFrames], inRight[kFrames];
    int16_t out[kSamples];
    for (size_t i = 0; i < kFrames; ++i) {
        float l = sinf((float)i * 0.05f) * 1.15f; // includes saturation
        float r = cosf((float)i * 0.07f) * 1.15f;
        if (i == 17) l = NAN;
        if (i == 31) r = INFINITY;
        inLeft[i] = l;
        inRight[i] = r;
        inInterleaved[i * 2] = l;
        inInterleaved[i * 2 + 1] = r;
    }

    const int iters = 30000;
    std::vector<uint64_t> times(iters);

    // 4a: interleaved (rctlaudio.xm lines 349-351)
    AllocScope allocs;
    allocs.begin(false);
    for (int it = 0; it < iters; ++it) {
        uint64_t t0 = now_ns();
        for (size_t i = 0; i < kSamples; ++i) out[i] = rctl_capture_float_s16(inInterleaved[i]);
        uint64_t t1 = now_ns();
        times[it] = t1 - t0;
        gSink ^= (uint16_t)out[it & (kSamples - 1)];
    }
    allocs.end();
    Stats st1 = summarize(times);
    printf("  %-24s: p50=%6.0f ns  p99=%6.0f ns  %6.1f MS/s  allocs=%llu\n",
           "interleaved f32->s16", st1.p50_ns, st1.p99_ns,
           (kSamples / (st1.p50_ns * 1e-9)) / 1e6, (unsigned long long)allocs.allocs);

    // 4b: planar stereo -> interleaved s16 (rctlaudio.xm lines 415-427)
    allocs.begin(false);
    for (int it = 0; it < iters; ++it) {
        uint64_t t0 = now_ns();
        for (size_t i = 0; i < kFrames; ++i) out[i * 2 + 0] = rctl_capture_float_s16(inLeft[i]);
        for (size_t i = 0; i < kFrames; ++i) out[i * 2 + 1] = rctl_capture_float_s16(inRight[i]);
        uint64_t t1 = now_ns();
        times[it] = t1 - t0;
        gSink ^= (uint16_t)out[it & (kSamples - 1)];
    }
    allocs.end();
    Stats st2 = summarize(times);
    printf("  %-24s: p50=%6.0f ns  p99=%6.0f ns  %6.1f MS/s  allocs=%llu\n",
           "planar f32->s16 interl", st2.p50_ns, st2.p99_ns,
           (kSamples / (st2.p50_ns * 1e-9)) / 1e6, (unsigned long long)allocs.allocs);
}

// -----------------------------------------------------------------------------
// 5. GamePointer & PointerEvents (on macOS host without a virtual HID service,
//    times request parsing, validation, and lease check/release path; see
//    BenchMediaNewPipelines.mm Section E for direct NSJSONSerialization baseline)
// -----------------------------------------------------------------------------
static void bench_game_pointer() {
    printf("\n=== 5. GamePointer & PointerEvents ===\n");
    @autoreleasepool {
        NSData *moveReq = [@"{\"action\":\"move\",\"owner\":\"0123456789abcdef0123456789abcdef\",\"sequence\":42,\"dx\":12.5,\"dy\":-8.25,\"wheel\":0}"
                           dataUsingEncoding:NSUTF8StringEncoding];
        NSData *stateReq = [@"{\"action\":\"state\",\"owner\":\"0123456789abcdef0123456789abcdef\",\"sequence\":42,\"buttons\":1,\"dx\":2,\"dy\":-3,\"wheel\":0}"
                            dataUsingEncoding:NSUTF8StringEncoding];
        NSData *relReq = [@"{\"action\":\"release\",\"owner\":\"0123456789abcdef0123456789abcdef\"}"
                          dataUsingEncoding:NSUTF8StringEncoding];

        // Warmup
        for (int i = 0; i < 200; ++i) {
            @autoreleasepool { (void)rctl_game_pointer_request(moveReq); }
        }

        const int iters = 20000;
        std::vector<uint64_t> times(iters);
        struct { const char *name; NSData *req; } cases[] = {
            {"pointer move req",    moveReq},
            {"pointer state req",   stateReq},
            {"pointer release req", relReq},
        };
        for (const auto &tc : cases) {
            AllocScope allocs;
            allocs.begin(false);
            for (int i = 0; i < iters; ++i) {
                @autoreleasepool {
                    uint64_t t0 = now_ns();
                    NSString *resp = rctl_game_pointer_request(tc.req);
                    uint64_t t1 = now_ns();
                    times[i] = t1 - t0;
                    gSink ^= resp.length;
                }
            }
            allocs.end();
            Stats st = summarize(times);
            printf("  %-24s: p50=%6.0f ns  p99=%6.0f ns  %7.0f req/s  allocs/op=%.1f\n",
                   tc.name, st.p50_ns, st.p99_ns, st.ops_per_sec, (double)allocs.allocs / iters);
        }

        // PointerEvents::mouse construction
        dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW);
        rctl::PointerEvents api;
        api.create = (decltype(api.create))dlsym(RTLD_DEFAULT, "IOHIDEventCreateRelativePointerEvent");
        api.children = (decltype(api.children))dlsym(RTLD_DEFAULT, "IOHIDEventGetChildren");
        api.type = (decltype(api.type))dlsym(RTLD_DEFAULT, "IOHIDEventGetType");
        api.setInteger = (decltype(api.setInteger))dlsym(RTLD_DEFAULT, "IOHIDEventSetIntegerValue");
        if (api.available()) {
            const int peIters = 20000;
            std::vector<uint64_t> peTimes(peIters);
            AllocScope allocs;
            allocs.begin(false);
            for (int i = 0; i < peIters; ++i) {
                uint32_t prev = (uint32_t)(i & 31);
                uint32_t cur = (i & 3) ? prev : ((prev + 1) & 31); // 75% pure motion, 25% click
                uint64_t t0 = now_ns();
                CFTypeRef ev = api.mouse(mach_absolute_time(), 4.0, -2.0, cur, prev);
                uint64_t t1 = now_ns();
                if (ev) { gSink ^= (uintptr_t)ev; CFRelease(ev); }
                peTimes[i] = t1 - t0;
            }
            allocs.end();
            Stats st = summarize(peTimes);
            printf("  %-24s: p50=%6.0f ns  p99=%6.0f ns  %7.0f ev/s   allocs/op=%.1f\n",
                   "PointerEvents::mouse", st.p50_ns, st.p99_ns, st.ops_per_sec, (double)allocs.allocs / peIters);
        }
    }
}

// -----------------------------------------------------------------------------
// 6. GameKeyboard validation & lease
// -----------------------------------------------------------------------------
static void bench_game_keyboard() {
    printf("\n=== 6. GameKeyboard ===\n");
    @autoreleasepool {
        NSData *stateReq = [@"{\"action\":\"state\",\"owner\":\"0123456789abcdef0123456789abcdef\",\"sequence\":15,\"keys\":[4,26,225,224]}"
                            dataUsingEncoding:NSUTF8StringEncoding];
        NSData *relReq = [@"{\"action\":\"release\",\"owner\":\"0123456789abcdef0123456789abcdef\"}"
                          dataUsingEncoding:NSUTF8StringEncoding];
        for (int i = 0; i < 200; ++i) { @autoreleasepool { (void)rctl_game_keyboard_request(stateReq); } }

        const int iters = 20000;
        std::vector<uint64_t> times(iters);
        struct { const char *name; NSData *req; } cases[] = {
            {"keyboard state 4-key",  stateReq},
            {"keyboard release req",  relReq},
        };
        for (const auto &tc : cases) {
            AllocScope allocs;
            allocs.begin(false);
            for (int i = 0; i < iters; ++i) {
                @autoreleasepool {
                    uint64_t t0 = now_ns();
                    NSString *resp = rctl_game_keyboard_request(tc.req);
                    uint64_t t1 = now_ns();
                    times[i] = t1 - t0;
                    gSink ^= resp.length;
                }
            }
            allocs.end();
            Stats st = summarize(times);
            printf("  %-24s: p50=%6.0f ns  p99=%6.0f ns  %7.0f req/s  allocs/op=%.1f\n",
                   tc.name, st.p50_ns, st.p99_ns, st.ops_per_sec, (double)allocs.allocs / iters);
        }
    }
}

// -----------------------------------------------------------------------------
// 7. ScriptValidation (1000-action macro script)
// -----------------------------------------------------------------------------
static void bench_script_validation() {
    printf("\n=== 7. ScriptValidation (1000-action macro) ===\n");
    @autoreleasepool {
        NSMutableArray *actions = [NSMutableArray arrayWithCapacity:1000];
        for (int i = 0; i < 1000; ++i) {
            switch (i % 7) {
                case 0: [actions addObject:@{@"type": @"tap", @"x": @0.5, @"y": @0.5}]; break;
                case 1: [actions addObject:@{@"type": @"swipe", @"x1": @0.2, @"y1": @0.8, @"x2": @0.8, @"y2": @0.2, @"ms": @250}]; break;
                case 2: [actions addObject:@{@"type": @"input", @"phase": @1, @"id": @0, @"x": @0.4, @"y": @0.6}]; break;
                case 3: [actions addObject:@{@"type": @"input_key", @"p": @7, @"u": @26, @"d": @2}]; break;
                case 4: [actions addObject:@{@"type": @"wait", @"ms": @10}]; break;
                case 5: [actions addObject:@{@"type": @"button", @"name": @"home"}]; break;
                case 6: [actions addObject:@{@"type": @"type", @"text": @"hello world"}]; break;
            }
        }

        for (int i = 0; i < 50; ++i) { @autoreleasepool { (void)rctl_script_valid(actions); } }

        const int iters = 2000;
        std::vector<uint64_t> times(iters);
        AllocScope allocs;
        allocs.begin(false);
        for (int i = 0; i < iters; ++i) {
            @autoreleasepool {
                uint64_t t0 = now_ns();
                bool ok = rctl_script_valid(actions);
                uint64_t t1 = now_ns();
                if (!ok) exit(1);
                times[i] = t1 - t0;
                gSink ^= (uint64_t)ok;
            }
        }
        allocs.end();
        Stats st = summarize(times);
        printf("  %-24s: p50=%6.1f us  p99=%6.1f us  %7.0f sc/s   allocs/op=%.1f\n",
               "rctl_script_valid(1000)", st.p50_ns / 1e3, st.p99_ns / 1e3, st.ops_per_sec,
               (double)allocs.allocs / iters);
    }
}

int main() {
    printf("rctl device-media host benchmark suite\n");
    bench_display_geometry();
    bench_h264_encoder();
    bench_virtual_mic_dsp();
    bench_capture_pcm();
    bench_game_pointer();
    bench_game_keyboard();
    bench_script_validation();
    printf("\n(sink=%llu)\n", (unsigned long long)gSink);
    return 0;
}
