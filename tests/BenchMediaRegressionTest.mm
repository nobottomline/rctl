// BenchMediaRegressionTest.mm — Comprehensive correctness, edge-case,
// differential-fuzz, and concurrency regression tests for device-media.
//
// Compile & run (ASan+UBSan):
//   xcrun --sdk macosx clang++ -O2 -fsanitize=address,undefined -std=c++17 -fobjc-arc -Icore \
//     tests/BenchMediaRegressionTest.mm core/audio/VirtualMicDSP.cpp \
//     core/encode/H264Encoder.mm core/input/GameKeyboard.mm core/input/GamePointer.mm \
//     -framework Foundation -framework Accelerate -framework AudioToolbox \
//     -framework CoreVideo -framework CoreMedia -framework VideoToolbox \
//     -framework IOSurface -framework QuartzCore \
//     -o /tmp/rctl-media-reg-asan && /tmp/rctl-media-reg-asan
//
// Compile & run (TSan):
//   xcrun --sdk macosx clang++ -O2 -fsanitize=thread -std=c++17 -fobjc-arc -Icore \
//     tests/BenchMediaRegressionTest.mm core/audio/VirtualMicDSP.cpp \
//     core/encode/H264Encoder.mm core/input/GameKeyboard.mm core/input/GamePointer.mm \
//     -framework Foundation -framework Accelerate -framework AudioToolbox \
//     -framework CoreVideo -framework CoreMedia -framework VideoToolbox \
//     -framework IOSurface -framework QuartzCore \
//     -o /tmp/rctl-media-reg-tsan && /tmp/rctl-media-reg-tsan

#import <Accelerate/Accelerate.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <IOSurface/IOSurface.h>
#import <QuartzCore/QuartzCore.h>
#import <VideoToolbox/VideoToolbox.h>

#include "audio/AudioCaptureRing.h"
#include "audio/CapturePCM.h"
#include "audio/VirtualMicDSP.h"
#include "audio/VirtualMicFormat.h"
#include "capture/DisplayGeometry.h"
#include "encode/AnnexB.h"
#include "encode/H264Encoder.h"
#include "input/GameKeyboard.h"
#include "input/GamePointer.h"
#include "input/InputJsonFast.h"
#include "input/KeyboardLease.h"
#include "input/PointerLease.h"
#include "input/ScriptValidation.h"

#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <locale.h>
#include <new>
#include <thread>
#include <unistd.h>
#include <vector>

#define CHECK(cond)                                                              \
    do {                                                                         \
        if (!(cond)) {                                                           \
            fprintf(stderr, "CHECK FAILED at %s:%d: %s\n", __FILE__, __LINE__,   \
                    #cond);                                                      \
            abort();                                                             \
        }                                                                        \
    } while (0)

static void test_display_geometry_exhaustive() {
    // Test multiple sizes: small, prime/odd, exact tile multiple, large tiled (>512K px triggers dispatch_apply_f), unaligned stride.
    struct Size { size_t w, h, padBytes; };
    Size sizes[] = {
        {2, 2, 0}, {3, 5, 3}, {7, 4, 1}, {32, 32, 0}, {33, 35, 13},
        {64, 96, 64}, {97, 65, 5}, {1024, 768, 64}, {1027, 771, 7}
    };
    for (const auto &sz : sizes) {
        const size_t sStride = sz.w * 4 + sz.padBytes;
        std::vector<uint8_t> src(sz.h * sStride + 16, 0x5A);
        for (size_t y = 0; y < sz.h; ++y) {
            for (size_t x = 0; x < sz.w; ++x) {
                uint32_t px = 0x80000000u | ((uint32_t)(y & 0xFFF) << 12) | (uint32_t)(x & 0xFFF);
                memcpy(src.data() + 3 + y * sStride + x * 4, &px, 4); // intentionally +3 unaligned start!
            }
        }
        for (unsigned char rot = 0; rot < 4; ++rot) {
            size_t dw = (rot & 1) ? sz.h : sz.w;
            size_t dh = (rot & 1) ? sz.w : sz.h;
            size_t dStride = dw * 4 + sz.padBytes;
            std::vector<uint8_t> dst(dh * dStride + 32, 0xA5);
            vImage_Buffer sb = {src.data() + 3, sz.h, sz.w, sStride};
            vImage_Buffer db = {dst.data() + 5, dh, dw, dStride}; // intentionally +5 unaligned start!
            CHECK(rctl_display_normalize(&sb, &db, rot));
            for (size_t y = 0; y < sz.h; ++y) {
                for (size_t x = 0; x < sz.w; ++x) {
                    size_t dx = x, dy = y;
                    if (rot == 1) { dx = y; dy = sz.w - 1 - x; }
                    else if (rot == 2) { dx = sz.w - 1 - x; dy = sz.h - 1 - y; }
                    else if (rot == 3) { dx = sz.h - 1 - y; dy = x; }
                    uint32_t got = 0, exp = 0;
                    memcpy(&got, dst.data() + 5 + dy * dStride + dx * 4, 4);
                    memcpy(&exp, src.data() + 3 + y * sStride + x * 4, 4);
                    CHECK(got == exp);
                }
            }
            // Verify padding & sentinel bytes untouched.
            for (size_t b = 0; b < 5; ++b) CHECK(dst[b] == 0xA5);
            for (size_t y = 0; y < dh; ++y) {
                for (size_t b = dw * 4; b < dStride; ++b) {
                    CHECK(dst[5 + y * dStride + b] == 0xA5);
                }
            }
        }
    }
    // Partial buffer overlap MUST be rejected.
    uint8_t overlap[1024] = {};
    vImage_Buffer s = {overlap, 8, 8, 32};
    vImage_Buffer d = {overlap + 16, 8, 8, 32};
    CHECK(!rctl_display_normalize(&s, &d, 0));
    CHECK(!rctl_display_normalize(&s, &d, 3));
    printf("  [PASS] DisplayGeometry exhaustive + unaligned + overlap checks\n");
}

static void test_capture_pcm_bit_exact() {
    std::vector<float> vals = {
        0.0f, -0.0f, 1.0f, -1.0f, 2.0f, -2.0f, 0.5f, -0.5f, 0.99999f, -0.99999f,
        1e-30f, -1e-30f, 1e20f, -1e20f,
        std::numeric_limits<float>::quiet_NaN(),
        -std::numeric_limits<float>::quiet_NaN(),
        std::numeric_limits<float>::signaling_NaN(),
        std::numeric_limits<float>::infinity(),
        -std::numeric_limits<float>::infinity(),
    };
    uint32_t rng = 0x12345678u;
    for (int i = 0; i < 4096; ++i) {
        rng = rng * 1664525u + 1013904223u;
        float f = ((float)(int32_t)rng / 2147483648.0f) * 1.5f;
        vals.push_back(f);
    }
    for (size_t len = 0; len <= 35; ++len) {
        std::vector<int16_t> got(len), exp(len);
        rctl_capture_float_to_s16(vals.data(), got.data(), len);
        for (size_t i = 0; i < len; ++i) exp[i] = rctl_capture_float_s16(vals[i]);
        CHECK(got == exp);
    }
    std::vector<int16_t> gotAll(vals.size()), expAll(vals.size());
    rctl_capture_float_to_s16(vals.data(), gotAll.data(), vals.size());
    for (size_t i = 0; i < vals.size(); ++i) expAll[i] = rctl_capture_float_s16(vals[i]);
    CHECK(gotAll == expAll);

    // Planar stereo float -> interleaved s16 (including odd lengths)
    for (size_t frames : {(size_t)0, (size_t)1, (size_t)3, (size_t)7, (size_t)8, (size_t)15, (size_t)1024}) {
        std::vector<int16_t> dst(frames * 2), ref(frames * 2);
        const float *L = vals.data();
        const float *R = vals.data() + 7;
        rctl_capture_planar_float_to_s16_stereo(L, R, dst.data(), frames);
        for (size_t i = 0; i < frames; ++i) {
            ref[i * 2] = rctl_capture_float_s16(L[i]);
            ref[i * 2 + 1] = rctl_capture_float_s16(R[i]);
        }
        CHECK(dst == ref);

        std::vector<int16_t> sL(frames), sR(frames), sDst(frames * 2), sRef(frames * 2);
        for (size_t i = 0; i < frames; ++i) {
            sL[i] = (int16_t)(i * 3 - 100);
            sR[i] = (int16_t)(-i * 5 + 200);
            sRef[i * 2] = sL[i];
            sRef[i * 2 + 1] = sR[i];
        }
        rctl_capture_planar_s16_to_s16_stereo(sL.data(), sR.data(), sDst.data(), frames);
        CHECK(sDst == sRef);
    }
    printf("  [PASS] CapturePCM NEON bit-exactness (NaN/Inf/clamp/planar/tails)\n");
}

static void test_audio_capture_ring_mpsc() {
    // Verify posix_memalign + placement new 64B alignment, Dekker wake, and
    // wait-free producer quiescence before freeing the ring (matching rctlaudio.xm).
    void *raw = nullptr;
    CHECK(posix_memalign(&raw, 64, sizeof(rctl::AudioCaptureRing)) == 0 && raw != nullptr);
    CHECK((reinterpret_cast<uintptr_t>(raw) & 63u) == 0);
    auto *ringPtr = new (raw) rctl::AudioCaptureRing();
    CHECK((reinterpret_cast<uintptr_t>(ringPtr->slots[0].samples()) & 15u) == 0);

    std::atomic<rctl::AudioCaptureRing *> atomicRing{ringPtr};
    std::atomic<bool> enabled{true};
    std::atomic<bool> waiting{false};
    std::atomic<int> inFlight{0};
    dispatch_semaphore_t wake = dispatch_semaphore_create(0);
    CHECK(wake != nil);

    auto wakeConsumer = [&]() {
        std::atomic_thread_fence(std::memory_order_seq_cst);
        if (waiting.load(std::memory_order_relaxed) &&
            waiting.exchange(false, std::memory_order_acq_rel)) {
            dispatch_semaphore_signal(wake);
        }
    };

    constexpr int kProducers = 4;
    constexpr int kPerProducer = 5000;
    std::atomic<int> doneProducers{0};
    std::atomic<uint64_t> sentCount{0};
    std::atomic<uint64_t> recvCount{0};

    std::thread consumer([&]() {
        rctl::AudioCaptureRing *ring = atomicRing.load(std::memory_order_acquire);
        for (;;) {
            rctl::AudioCaptureRing::Slot *slot = nullptr;
            uint64_t pos = 0;
            if (!ring->try_pop(&slot, &pos)) {
                if (!enabled.load(std::memory_order_acquire)) break;
                waiting.store(true, std::memory_order_relaxed);
                std::atomic_thread_fence(std::memory_order_seq_cst);
                if (!ring->try_pop(&slot, &pos)) {
                    if (!enabled.load(std::memory_order_acquire)) {
                        waiting.store(false, std::memory_order_relaxed);
                        break;
                    }
                    dispatch_semaphore_wait(wake, dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC));
                    waiting.store(false, std::memory_order_relaxed);
                    continue;
                }
                waiting.store(false, std::memory_order_relaxed);
            }
            const uint8_t *w = slot->wireData();
            CHECK(w[0] == 3);
            uint32_t payloadLen = ((uint32_t)w[1] << 24) | ((uint32_t)w[2] << 16) |
                                  ((uint32_t)w[3] << 8) | w[4];
            CHECK(slot->totalBytes == 5 + payloadLen);
            uint16_t frames = (uint16_t)(((uint16_t)w[19] << 8) | w[20]);
            CHECK(frames == 64);
            int16_t s0 = 0, sLast = 0;
            memcpy(&s0, w + 21, 2);
            memcpy(&sLast, w + 21 + (frames * 2 - 1) * 2, 2);
            CHECK(sLast == (int16_t)(s0 + 127));
            ring->release(slot, pos);
            recvCount.fetch_add(1, std::memory_order_relaxed);
        }
        // Quiesce producers and free ring (Idle means idle).
        atomicRing.store(nullptr, std::memory_order_release);
        std::atomic_thread_fence(std::memory_order_seq_cst);
        while (inFlight.load(std::memory_order_acquire) != 0) {
            std::this_thread::yield();
        }
        ring->~AudioCaptureRing();
        free(ring);
    });

    std::vector<std::thread> producers;
    for (int p = 0; p < kProducers; ++p) {
        producers.emplace_back([&, p]() {
            for (int i = 0; i < kPerProducer; ++i) {
                if (!enabled.load(std::memory_order_acquire)) break;
                inFlight.fetch_add(1, std::memory_order_seq_cst);
                rctl::AudioCaptureRing *r = atomicRing.load(std::memory_order_acquire);
                if (!enabled.load(std::memory_order_seq_cst) || !r) {
                    inFlight.fetch_sub(1, std::memory_order_release);
                    break;
                }
                rctl::AudioCaptureRing::Slot *slot = nullptr;
                uint64_t pos = 0;
                if (r->try_claim(&slot, &pos)) {
                    int16_t base = (int16_t)((p * 1000 + i) & 0x3FFF);
                    int16_t *dst = slot->samples();
                    for (int k = 0; k < 128; ++k) dst[k] = (int16_t)(base + k);
                    uint64_t pts = r->ptsUs.fetch_add(1333, std::memory_order_relaxed);
                    rctl::AudioCaptureRing::write_header(slot, 3, pts, 48000, 2, 64);
                    r->publish(slot, pos);
                    sentCount.fetch_add(1, std::memory_order_relaxed);
                    wakeConsumer();
                }
                inFlight.fetch_sub(1, std::memory_order_release);
            }
            if (doneProducers.fetch_add(1, std::memory_order_acq_rel) + 1 == kProducers) {
                enabled.store(false, std::memory_order_seq_cst);
                dispatch_semaphore_signal(wake);
            }
        });
    }
    for (auto &t : producers) t.join();
    consumer.join();
    CHECK(sentCount.load() == recvCount.load());
    CHECK(atomicRing.load() == nullptr);
    printf("  [PASS] AudioCaptureRing 4P1C lock-free MPSC + Dekker wake + quiesced free (sent=%llu)\n",
           (unsigned long long)sentCount.load());
}

static void collect_sink(void *ctx, uint32_t frame, int16_t sample) {
    auto *v = static_cast<std::vector<int16_t> *>(ctx);
    CHECK(frame == v->size());
    v->push_back(sample);
}

static void test_virtual_mic_dsp_and_format() {
    for (size_t cap : {(size_t)1024, (size_t)1000}) { // power-of-2 AND non-power-of-2
        std::vector<std::atomic<int16_t>> ring(cap);
        for (size_t i = 0; i < cap; ++i) ring[i].store((int16_t)((int)i * 7 - 3000));

        for (double targetRate : {48000.0, 44100.0, 16000.0, 96000.0}) {
            RCTLVirtualMicResampler rOld, rNew;
            uint64_t rd1 = cap - 20, rd2 = cap - 20; // force wrap-around!
            for (int iter = 0; iter < 5; ++iter) {
                uint64_t wr = rd1 + 900;
                std::vector<int16_t> out1, out2(257);
                bool ok1 = rOld.render(ring.data(), cap, wr, rd1, 48000.0, targetRate, 257, 4800, 2880, collect_sink, &out1, &rd1);
                bool ok2 = rNew.renderBlock(ring.data(), cap, wr, rd2, 48000.0, targetRate, 257, 4800, 2880, out2.data(), &rd2);
                CHECK(ok1 && ok2 && rd1 == rd2 && out1 == out2);
            }
        }
        // Exact floor(lastSource) + 2 boundary:
        // ratio = 48000 / 32000 = 1.5; outputFrames = 66 => lastSource = 65 * 1.5 = 97.5.
        // floor(97.5) + 2 = 99 <= available(99) MUST render; available(98) MUST NOT render.
        {
            RCTLVirtualMicResampler rExact;
            int16_t exactOut[66] = {};
            uint64_t nr = 0;
            CHECK(rExact.renderBlock(ring.data(), cap, 99, 0, 48000.0, 32000.0, 66, 0, 0, exactOut, &nr));
            CHECK(nr == 99);
            rExact.reset();
            CHECK(!rExact.renderBlock(ring.data(), cap, 98, 0, 48000.0, 32000.0, 66, 0, 0, exactOut, &nr));
        }
        // NaN/Inf/invalid guards
        RCTLVirtualMicResampler rBad;
        int16_t out[16]; uint64_t nr = 0;
        CHECK(!rBad.renderBlock(ring.data(), cap, 100, 0, NAN, 48000.0, 4, 0, 0, out, &nr));
        CHECK(!rBad.renderBlock(ring.data(), cap, 100, 0, 48000.0, INFINITY, 4, 0, 0, out, &nr));
        CHECK(!rBad.renderBlock(ring.data(), cap, 100, 0, 48000.0, -1.0, 4, 0, 0, out, &nr));
        // Multi-chunk (>1024 frames) ABL test (float32 NI stereo, int16 stereo interleaved, int32 Q31)
        std::vector<std::atomic<int16_t>> bigRing(4096);
        for (size_t i = 0; i < 4096; ++i) bigRing[i].store((int16_t)(i * 3 - 5000));
        float f0[2048] = {}, f1[2048] = {};
        struct { UInt32 n; AudioBuffer b[2]; } abl = {2, {{1, sizeof(f0), f0}, {1, sizeof(f1), f1}}};
        AudioStreamBasicDescription fmt = {};
        fmt.mFormatID = kAudioFormatLinearPCM;
        fmt.mSampleRate = 48000.0;
        fmt.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved;
        fmt.mBitsPerChannel = 32; fmt.mChannelsPerFrame = 2;
        RCTLVirtualMicResampler rAbl;
        uint64_t rd = 0;
        CHECK(rctl_virtual_mic_render_abl(rAbl, bigRing.data(), 4096, 3000, rd, 48000.0, fmt, 2048, 4800, 2880, (AudioBufferList *)&abl, &rd));
        CHECK(rd == 2048);
        for (int i = 0; i < 2048; ++i) {
            float exp = static_cast<float>(bigRing[i].load()) / 32768.0f;
            CHECK(f0[i] == exp && f1[i] == exp);
        }
        // Int32 Q31 interleaved stereo
        int32_t i32[64] = {};
        AudioBufferList abl32 = {1, {{2, sizeof(i32), i32}}};
        AudioStreamBasicDescription fmt32 = {};
        fmt32.mFormatID = kAudioFormatLinearPCM;
        fmt32.mSampleRate = 48000.0;
        fmt32.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
        fmt32.mBitsPerChannel = 32; fmt32.mChannelsPerFrame = 2;
        int16_t mono32[32];
        for (int i = 0; i < 32; ++i) mono32[i] = (int16_t)(i == 0 ? -32768 : (i * 1000 - 15000));
        rctl_virtual_mic_write_abl(&abl32, fmt32, 0, mono32, 32);
        for (int i = 0; i < 32; ++i) {
            int32_t exp = static_cast<int32_t>(static_cast<int64_t>(mono32[i]) * (1LL << 16));
            CHECK(i32[i * 2] == exp && i32[i * 2 + 1] == exp);
        }
    }
    printf("  [PASS] VirtualMicDSP + VirtualMicFormat bit-exact & multi-format checks\n");
}

static void test_annexb_and_encoder_concurrency() {
    // Edge cases in AnnexB.h
    rctl_annexb_buf b = {};
    uint8_t sps[] = {0x67, 0x42, 0x00, 0x1E};
    uint8_t pps[] = {0x68, 0xCE, 0x3C, 0x80};
    const uint8_t *ps[] = {sps, pps};
    const size_t psz[] = {sizeof(sps), sizeof(pps)};
    uint8_t avcc[] = {0, 0, 0, 3, 0x65, 0x11, 0x22, 0, 0, 0, 2, 0x06, 0xAA};
    CHECK(rctl_annexb_pack(&b, ps, psz, 2, avcc, sizeof(avcc), 4));
    const uint8_t expected[] = {
        0,0,0,1, 0x67,0x42,0x00,0x1E,
        0,0,0,1, 0x68,0xCE,0x3C,0x80,
        0,0,0,1, 0x65,0x11,0x22,
        0,0,0,1, 0x06,0xAA
    };
    CHECK(b.len == sizeof(expected) && memcmp(b.data, expected, sizeof(expected)) == 0);
    // Overflow / truncated NAL length must not over-read!
    uint8_t badAvcc[] = {0xFF, 0xFF, 0xFF, 0xFF, 0x65, 0x11};
    CHECK(rctl_annexb_pack(&b, NULL, NULL, 0, badAvcc, sizeof(badAvcc), 4));
    CHECK(b.len == 0);
    // 2-byte NAL header length
    uint8_t avcc2[] = {0, 2, 0x41, 0x99};
    CHECK(rctl_annexb_pack(&b, NULL, NULL, 0, avcc2, sizeof(avcc2), 2));
    CHECK(b.len == 6 && b.data[4] == 0x41 && b.data[5] == 0x99);
    // Large buffer trim (> 2 MiB)
    CHECK(rctl_annexb_buf_reserve(&b, 3 * 1024 * 1024));
    CHECK(b.cap >= 3 * 1024 * 1024);
    rctl_annexb_buf_trim(&b);
    CHECK(b.cap == 0 && b.data == NULL);
    rctl_annexb_buf_free(&b);

    // Invalid encoder create params fail cleanly
    CHECK(rctl_encoder_create(0, 100, 100, 100, 30, 1000000, NULL, NULL) == NULL);

    // Concurrent set_bitrate + request_keyframe + encode (TSan verification!)
    NSDictionary *props = @{
        (__bridge id)kIOSurfaceWidth: @320, (__bridge id)kIOSurfaceHeight: @240,
        (__bridge id)kIOSurfaceBytesPerElement: @4, (__bridge id)kIOSurfacePixelFormat: @((uint32_t)0x42475241),
    };
    IOSurfaceRef surf = IOSurfaceCreate((__bridge CFDictionaryRef)props);
    CHECK(surf != NULL);
    std::atomic<int> cbCount{0};
    auto cb = [](const uint8_t *data, size_t len, bool kf, int64_t pts, void *ctx) {
        (void)kf; (void)pts;
        CHECK(data && len >= 4 && data[0] == 0 && data[1] == 0 && data[2] == 0 && data[3] == 1);
        static_cast<std::atomic<int> *>(ctx)->fetch_add(1, std::memory_order_relaxed);
    };
    rctl_encoder *enc = rctl_encoder_create(320, 240, 320, 240, 30, 1000000, cb, &cbCount);
    CHECK(enc != NULL);
    std::atomic<bool> stop{false};
    std::thread tuner([&]() {
        int bps = 500000;
        while (!stop.load(std::memory_order_acquire)) {
            rctl_encoder_set_bitrate(enc, bps);
            rctl_encoder_request_keyframe(enc);
            bps = (bps == 500000) ? 1500000 : 500000;
            usleep(500);
        }
    });
    for (int i = 0; i < 20; ++i) rctl_encoder_encode(enc, surf, (int64_t)i * 33333);
    stop.store(true, std::memory_order_release);
    tuner.join();
    rctl_encoder_destroy(enc);
    CFRelease(surf);
    CHECK(cbCount.load() > 0);
    printf("  [PASS] AnnexB edge cases + H264Encoder concurrent bitrate/keyframe/encode (%d frames)\n", cbCount.load());
}

static void test_input_json_edge_cases() {
    @autoreleasepool {
        // Pointer fast-path & fallback edge cases
        auto ptrCall = [](const char *s) {
            return rctl_game_pointer_request([NSData dataWithBytes:s length:strlen(s)]);
        };
        CHECK([ptrCall("{\"action\":\"move\",\"owner\":\"0123456789abcdef0123456789abcdef\",\"sequence\":1,\"dx\":-0.5,\"dy\":1.25,\"wheel\":0}") containsString:@"pointer_not_owned"]);
        // Comma-decimal LC_NUMERIC locale MUST NOT break RFC-8259 '.' floats!
        {
            const char *prevLoc = setlocale(LC_NUMERIC, NULL);
            std::string savedLoc = prevLoc ? prevLoc : "C";
            const char *commaLoc = setlocale(LC_NUMERIC, "de_DE.UTF-8");
            if (!commaLoc) commaLoc = setlocale(LC_NUMERIC, "fr_FR.UTF-8");
            CHECK(commaLoc != NULL);
            const char *frac = "{\"action\":\"move\",\"owner\":\"0123456789abcdef0123456789abcdef\",\"sequence\":7,\"dx\":0.5,\"dy\":-0.25,\"wheel\":1.5e-1}";
            rctl::FastPointerRequest parsed;
            rctl::FastJsonStatus st = rctl::parse_fast_pointer_request(
                reinterpret_cast<const uint8_t *>(frac), strlen(frac), &parsed);
            CHECK(st == rctl::FastJsonStatus::OK);
            CHECK(parsed.validDx && fabs(parsed.dx - 0.5) < 1e-12);
            CHECK(parsed.validDy && fabs(parsed.dy - (-0.25)) < 1e-12);
            CHECK(parsed.validWheel && fabs(parsed.wheel - 0.15) < 1e-12);
            CHECK([ptrCall(frac) containsString:@"pointer_not_owned"]);
            setlocale(LC_NUMERIC, savedLoc.c_str());
        }
        // Unpaired surrogate escape -> must fail closed cleanly (no NULL UTF8String crash)
        CHECK([ptrCall("{\"action\":\"release\",\"owner\":\"0123456789abcdef0123456789abcde\\ud800\"}") containsString:@"invalid_pointer_request"]);
        // Escaped unicode string -> hits NSJSONSerialization fallback seamlessly!
        CHECK([ptrCall("{\"\\u0061ction\":\"release\",\"owner\":\"0123456789abcdef0123456789abcdef\"}") containsString:@"\"ok\":true"]);
        // Invalid JSON syntax (leading zero, trailing comma, trailing garbage)
        CHECK([ptrCall("{\"action\":\"move\",\"owner\":\"0123456789abcdef0123456789abcdef\",\"sequence\":01,\"dx\":0,\"dy\":0,\"wheel\":0}") containsString:@"invalid_pointer_request"]);
        CHECK([ptrCall("{\"action\":\"release\",\"owner\":\"0123456789abcdef0123456789abcdef\",}") containsString:@"invalid_pointer_request"]);
        CHECK([ptrCall("{\"action\":\"release\",\"owner\":\"0123456789abcdef0123456789abcdef\"}x") containsString:@"invalid_pointer_request"]);
        // Overflowing float 1e500 -> fallback to NSJSONSerialization (invalid_pointer_request)
        CHECK([ptrCall("{\"action\":\"move\",\"owner\":\"0123456789abcdef0123456789abcdef\",\"sequence\":1,\"dx\":1e500,\"dy\":0,\"wheel\":0}") containsString:@"invalid_pointer_request"]);
        // Out of range float 1e20 -> invalid_pointer_state
        CHECK([ptrCall("{\"action\":\"move\",\"owner\":\"0123456789abcdef0123456789abcdef\",\"sequence\":1,\"dx\":1e20,\"dy\":0,\"wheel\":0}") containsString:@"invalid_pointer_state"]);
        // Unknown action
        CHECK([ptrCall("{\"action\":\"bogus\",\"owner\":\"0123456789abcdef0123456789abcdef\"}") containsString:@"invalid_pointer_action"]);

        // Keyboard fast-path & fallback edge cases
        auto kbdCall = [](const char *s) {
            return rctl_game_keyboard_request([NSData dataWithBytes:s length:strlen(s)]);
        };
        CHECK([kbdCall("{\"action\":\"state\",\"owner\":\"0123456789abcdef0123456789abcdef\",\"sequence\":1,\"keys\":[4,26,225]}") containsString:@"keyboard_not_owned"]);
        CHECK([kbdCall("{\"action\":\"release\",\"owner\":\"0123456789abcdef0123456789abcde\\ud800\"}") containsString:@"invalid_keyboard_request"]);
        // Escaped unicode -> fallback seamlessly
        CHECK([kbdCall("{\"\\u0061ction\":\"release\",\"owner\":\"0123456789abcdef0123456789abcdef\"}") containsString:@"\"ok\":true"]);
        // 33 keys (even with an invalid usage first!) -> invalid_keyboard_state (matches original priority)
        CHECK([kbdCall("{\"action\":\"state\",\"owner\":\"0123456789abcdef0123456789abcdef\",\"sequence\":1,\"keys\":[999,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31,32,33,34,35]}") containsString:@"invalid_keyboard_state"]);
        // Duplicate before invalid usage -> duplicate_keyboard_usage
        CHECK([kbdCall("{\"action\":\"state\",\"owner\":\"0123456789abcdef0123456789abcdef\",\"sequence\":1,\"keys\":[26,26,999]}") containsString:@"duplicate_keyboard_usage"]);
        // Invalid usage before duplicate -> invalid_keyboard_usage
        CHECK([kbdCall("{\"action\":\"state\",\"owner\":\"0123456789abcdef0123456789abcdef\",\"sequence\":1,\"keys\":[999,26,26]}") containsString:@"invalid_keyboard_usage"]);
        // Nested object inside keys -> fallback -> invalid_keyboard_usage
        CHECK([kbdCall("{\"action\":\"state\",\"owner\":\"0123456789abcdef0123456789abcdef\",\"sequence\":1,\"keys\":[{}]}") containsString:@"invalid_keyboard_usage"]);

        // Zero-alloc KeyboardLease & PointerLease overloads
        {
            const char *id = "0123456789abcdef0123456789abcdef";
            rctl::KeyboardLease kl;
            CHECK(kl.acquire(id, 100) == rctl::KeyboardLease::Result::OK);
            CHECK(kl.matches(id, 32, 200));
            uint64_t mask[4] = {1ULL << 4, 0, 0, 1ULL << (225 - 192)};
            CHECK(kl.replace_mask(id, 32, 5, mask, 200) == rctl::KeyboardLease::Result::OK);
            CHECK(kl.sequence == 5 && kl.deadline == 1700 && kl.keyMask[0] == (1ULL << 4));
            CHECK(kl.replace_mask(id, 32, 5, mask, 300) == rctl::KeyboardLease::Result::Stale);
            CHECK(kl.replace_mask(id, 32, 6, mask, 1700) == rctl::KeyboardLease::Result::Missing);

            rctl::PointerLease pl;
            CHECK(pl.acquire(id, 100));
            CHECK(pl.matches(id, 32, 200));
            CHECK(pl.apply(id, 32, 3, 5, 200));
            CHECK(pl.sequence == 3 && pl.buttons == 5 && pl.deadline == 1700);
            CHECK(!pl.apply(id, 32, 3, 5, 250));
            CHECK(pl.move(id, 32, 10, 250));
            CHECK(pl.motionSequence == 10 && pl.deadline == 1700);
            CHECK(!pl.move(id, 32, 10, 250));
        }

        // ScriptValidation edge cases
        CHECK(rctl_script_valid(@[
            @{@"type": @"tap", @"x": [NSDecimalNumber decimalNumberWithString:@"0.5"], @"y": @0.5},
            @{@"type": @"swipe", @"x1": @0, @"y1": @0, @"x2": @1, @"y2": @1},
            @{@"type": @"swipe", @"x1": @0, @"y1": @0, @"x2": @1, @"y2": @1, @"ms": @100},
            @{@"type": @"button", @"name": @"home"},
            @{@"type": @"button", @"name": @"volup"},
            @{@"type": @"button", @"name": @"cc"},
            @{@"type": @"button", @"name": @"shade"},
            @{@"type": @"launch", @"bundle": @"com.apple.mobilesafari"},
            @{@"type": @"key", @"p": @7, @"u": @26, @"d": @2},
        ]));
        CHECK(!rctl_script_valid(@[@{@"type": @"button", @"name": @"bad"}]));
        CHECK(!rctl_script_valid(@[@{@"type": @"launch", @"bundle": @""}]));
        CHECK(!rctl_script_valid(@[@{@"type": @"wait", @"ms": @YES}]));
        CHECK(!rctl_script_valid(@[@{@"type": @"swipe", @"x1": @0, @"y1": @0, @"x2": @1, @"y2": @1, @"ms": [NSNull null]}]));
        // UTF-8 byte boundary (emoji is 4 UTF-8 bytes, 2 UTF-16 code units): 9 emojis = 36 bytes > 32
        NSString *nineEmoji = @"😀😀😀😀😀😀😀😀😀";
        CHECK(!rctl_script_string(nineEmoji, 32));
        CHECK(rctl_script_string(nineEmoji, 36));
    }
    printf("  [PASS] InputJsonFast / GamePointer / GameKeyboard / ScriptValidation edge cases\n");
}

int main() {
    printf("Running device-media regression test suite...\n");
    test_display_geometry_exhaustive();
    test_capture_pcm_bit_exact();
    test_audio_capture_ring_mpsc();
    test_virtual_mic_dsp_and_format();
    test_annexb_and_encoder_concurrency();
    test_input_json_edge_cases();
    printf("ALL DEVICE-MEDIA REGRESSION TESTS PASSED\n");
    return 0;
}
