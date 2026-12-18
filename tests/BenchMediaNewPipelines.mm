// BenchMediaNewPipelines.mm — Apples-to-apples BEFORE vs AFTER microbenchmarks
// for the new zero-alloc / NEON / lock-free production media pipelines.
//
// Compile & run:
//   xcrun --sdk macosx clang++ -O2 -std=c++17 -fobjc-arc -Icore \
//     tests/BenchMediaNewPipelines.mm core/audio/VirtualMicDSP.cpp \
//     -framework Foundation -framework AudioToolbox \
//     -o /tmp/rctl-bench-pipelines && /tmp/rctl-bench-pipelines

#import <AudioToolbox/AudioToolbox.h>
#import <Foundation/Foundation.h>

#include "audio/AudioCaptureRing.h"
#include "audio/CapturePCM.h"
#include "audio/VirtualMicDSP.h"
#include "audio/VirtualMicFormat.h"
#include "encode/AnnexB.h"
#include "input/InputJsonFast.h"
#include "input/KeyboardLease.h"
#include "input/PointerLease.h"
#include "input/ScriptValidation.h"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mach/mach_time.h>
#include <pthread.h>
#include <vector>

typedef void(malloc_logger_t)(uint32_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uint32_t);
extern "C" malloc_logger_t *malloc_logger;

static std::atomic<uint64_t> gAllocs{0};
static std::atomic<bool> gTrack{false};
static pthread_t gThread;

static void logger_cb(uint32_t type, uintptr_t, uintptr_t arg2, uintptr_t, uintptr_t result, uint32_t) {
    if (!gTrack.load(std::memory_order_relaxed) || !pthread_equal(pthread_self(), gThread)) return;
    if ((type & 2) && result) gAllocs.fetch_add(1, std::memory_order_relaxed);
    (void)arg2;
}

static uint64_t now_ns() {
    static mach_timebase_info_data_t tb = [] {
        mach_timebase_info_data_t i; mach_timebase_info(&i); return i;
    }();
    return (mach_absolute_time() * tb.numer) / tb.denom;
}

static volatile uint64_t gSink = 0;

struct Stats { double p50, p99; };
static Stats summarize(std::vector<uint64_t> &v) {
    std::sort(v.begin(), v.end());
    return {(double)v[v.size() / 2], (double)v[(v.size() * 99) / 100]};
}

// --- Baseline VirtualMic per-sample sink (exact mirror of pre-change VirtualMicClient.mm) ---
struct BaselineVmicCtx { AudioBufferList *io; AudioStreamBasicDescription fmt; };
static void baseline_vmic_sink(void *raw, uint32_t frame, int16_t sample) {
    auto *ctx = (BaselineVmicCtx *)raw;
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
    }
}

static bool baseline_resampler_render(const std::atomic<int16_t> *ring, size_t capacity,
                                      uint64_t write, uint64_t read,
                                      double sourceRate, double targetRate, uint32_t outputFrames,
                                      double &fraction, rctl_virtual_mic_sink sink, void *ctx, uint64_t *newRead) {
    double ratio = sourceRate / targetRate;
    for (uint32_t frame = 0; frame < outputFrames; frame++) {
        double source = fraction + static_cast<double>(frame) * ratio;
        uint64_t base = static_cast<uint64_t>(source);
        double part = source - static_cast<double>(base);
        int16_t a = ring[(read + base) % capacity].load(std::memory_order_relaxed);
        int16_t b = ring[(read + base + 1) % capacity].load(std::memory_order_relaxed);
        int16_t sample = static_cast<int16_t>(static_cast<double>(a) + (static_cast<double>(b) - a) * part);
        sink(ctx, frame, sample);
    }
    double consumed = fraction + static_cast<double>(outputFrames) * ratio;
    uint64_t whole = static_cast<uint64_t>(consumed);
    fraction = consumed - static_cast<double>(whole);
    *newRead = read + whole;
    return true;
}

static void bench_vmic_e2e() {
    printf("\n=== A. VirtualMic AudioUnit Callback (512 frames, stereo Float32 NI) ===\n");
    constexpr size_t kOldCap = 96000;
    constexpr size_t kNewCap = 131072;
    std::vector<std::atomic<int16_t>> oldRing(kOldCap), newRing(kNewCap);
    for (size_t i = 0; i < kOldCap; ++i) oldRing[i].store((int16_t)(sin((double)i * 0.08) * 16000.0));
    for (size_t i = 0; i < kNewCap; ++i) newRing[i].store((int16_t)(sin((double)i * 0.08) * 16000.0));

    float ch0[512] = {}, ch1[512] = {};
    struct { UInt32 mNumberBuffers; AudioBuffer mBuffers[2]; } abl;
    abl.mNumberBuffers = 2;
    abl.mBuffers[0] = {1, sizeof(ch0), ch0};
    abl.mBuffers[1] = {1, sizeof(ch1), ch1};

    AudioStreamBasicDescription fmt = {};
    fmt.mFormatID = kAudioFormatLinearPCM;
    fmt.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved;
    fmt.mBitsPerChannel = 32;
    fmt.mChannelsPerFrame = 2;

    double rates[] = {48000.0, 44100.0, 16000.0};
    const char *names[] = {"48k -> 48k (1:1 iOS)", "48k -> 44.1k (BT/alt)", "48k -> 16k (VPIO)"};
    const int iters = 20000;
    std::vector<uint64_t> tBefore(iters), tAfter(iters);

    for (int r = 0; r < 3; ++r) {
        fmt.mSampleRate = rates[r];
        BaselineVmicCtx bctx = {(AudioBufferList *)&abl, fmt};
        double frac = 0.0;
        uint64_t rPos = 0;
        for (int i = 0; i < 200; ++i) {
            uint64_t nr = rPos;
            baseline_resampler_render(oldRing.data(), kOldCap, rPos + 4096, rPos, 48000.0, rates[r], 512, frac, baseline_vmic_sink, &bctx, &nr);
            rPos = nr;
        }
        for (int i = 0; i < iters; ++i) {
            uint64_t nr = rPos;
            uint64_t t0 = now_ns();
            baseline_resampler_render(oldRing.data(), kOldCap, rPos + 4096, rPos, 48000.0, rates[r], 512, frac, baseline_vmic_sink, &bctx, &nr);
            uint64_t t1 = now_ns();
            rPos = nr;
            tBefore[i] = t1 - t0;
            uint32_t b = 0; memcpy(&b, &ch0[i & 511], 4); gSink ^= b;
        }

        RCTLVirtualMicResampler resampler;
        rPos = 0;
        for (int i = 0; i < 200; ++i) {
            uint64_t nr = rPos;
            rctl_virtual_mic_render_abl(resampler, newRing.data(), kNewCap, rPos + 4096, rPos, 48000.0, fmt, 512, 4800, 2880, (AudioBufferList *)&abl, &nr);
            rPos = nr;
        }
        gThread = pthread_self(); gAllocs.store(0); malloc_logger = logger_cb; gTrack.store(true);
        for (int i = 0; i < iters; ++i) {
            uint64_t nr = rPos;
            uint64_t t0 = now_ns();
            rctl_virtual_mic_render_abl(resampler, newRing.data(), kNewCap, rPos + 4096, rPos, 48000.0, fmt, 512, 4800, 2880, (AudioBufferList *)&abl, &nr);
            uint64_t t1 = now_ns();
            rPos = nr;
            tAfter[i] = t1 - t0;
            uint32_t b = 0; memcpy(&b, &ch0[i & 511], 4); gSink ^= b;
        }
        gTrack.store(false); malloc_logger = nullptr;
        Stats sb = summarize(tBefore), sa = summarize(tAfter);
        printf("  %-22s: BEFORE p50=%5.0f ns (p99=%5.0f) -> AFTER p50=%4.0f ns (p99=%4.0f)  speedup=%5.2fx  allocs=%llu\n",
               names[r], sb.p50, sb.p99, sa.p50, sa.p99, sb.p50 / sa.p50, (unsigned long long)gAllocs.load());
    }
}

static void bench_capture_pcm_neon() {
    printf("\n=== B. CapturePCM NEON Conversion (1024-frame stereo Float32 -> S16LE) ===\n");
    constexpr size_t kFrames = 1024;
    constexpr size_t kSamples = kFrames * 2;
    float inI[kSamples], inL[kFrames], inR[kFrames];
    int16_t out[kSamples];
    for (size_t i = 0; i < kFrames; ++i) {
        float l = sinf((float)i * 0.05f) * 1.15f;
        float r = cosf((float)i * 0.07f) * 1.15f;
        if (i == 17) l = NAN;
        if (i == 31) r = INFINITY;
        inL[i] = l; inR[i] = r; inI[i * 2] = l; inI[i * 2 + 1] = r;
    }
    const int iters = 30000;
    std::vector<uint64_t> tb(iters), ta(iters);

    for (int it = 0; it < iters; ++it) {
        uint64_t t0 = now_ns();
        for (size_t i = 0; i < kSamples; ++i) out[i] = rctl_capture_float_s16(inI[i]);
        uint64_t t1 = now_ns();
        tb[it] = t1 - t0;
        gSink ^= (uint16_t)out[it & (kSamples - 1)];
    }
    for (int it = 0; it < iters; ++it) {
        uint64_t t0 = now_ns();
        rctl_capture_float_to_s16(inI, out, kSamples);
        uint64_t t1 = now_ns();
        ta[it] = t1 - t0;
        gSink ^= (uint16_t)out[it & (kSamples - 1)];
    }
    Stats sb1 = summarize(tb), sa1 = summarize(ta);
    printf("  %-22s: BEFORE p50=%4.0f ns -> AFTER p50=%4.0f ns  speedup=%5.2fx\n",
           "interleaved f32->s16", sb1.p50, sa1.p50, sb1.p50 / sa1.p50);

    for (int it = 0; it < iters; ++it) {
        uint64_t t0 = now_ns();
        for (size_t i = 0; i < kFrames; ++i) out[i * 2 + 0] = rctl_capture_float_s16(inL[i]);
        for (size_t i = 0; i < kFrames; ++i) out[i * 2 + 1] = rctl_capture_float_s16(inR[i]);
        uint64_t t1 = now_ns();
        tb[it] = t1 - t0;
        gSink ^= (uint16_t)out[it & (kSamples - 1)];
    }
    for (int it = 0; it < iters; ++it) {
        uint64_t t0 = now_ns();
        rctl_capture_planar_float_to_s16_stereo(inL, inR, out, kFrames);
        uint64_t t1 = now_ns();
        ta[it] = t1 - t0;
        gSink ^= (uint16_t)out[it & (kSamples - 1)];
    }
    Stats sb2 = summarize(tb), sa2 = summarize(ta);
    printf("  %-22s: BEFORE p50=%4.0f ns -> AFTER p50=%4.0f ns  speedup=%5.2fx\n",
           "planar f32->s16 interl", sb2.p50, sa2.p50, sb2.p50 / sa2.p50);
}

// --- Baseline rctlaudio.xm planar enqueue (2x malloc + calloc + 2x mutex + double copy + free) ---
struct OldPkt { OldPkt *next; uint64_t pts; uint32_t rate; uint8_t ch; uint16_t frames; int16_t *samples; };
static void bench_audio_capture_queue() {
    printf("\n=== C. rctlaudio Realtime Enqueue+Dequeue (1024-frame planar stereo f32) ===\n");
    constexpr uint32_t kFrames = 1024;
    float inL[kFrames], inR[kFrames];
    for (uint32_t i = 0; i < kFrames; ++i) { inL[i] = sinf(i * 0.04f); inR[i] = cosf(i * 0.04f); }

    pthread_mutex_t mtx = PTHREAD_MUTEX_INITIALIZER;
    uint64_t pts = 0;
    const int iters = 20000;
    std::vector<uint64_t> tb(iters), ta(iters);

    gThread = pthread_self(); gAllocs.store(0); malloc_logger = logger_cb; gTrack.store(true);
    for (int it = 0; it < iters; ++it) {
        uint64_t t0 = now_ns();
        // Exact pre-change rctlaudio.xm maybe_capture_audiounit + enqueue_interleaved_samples
        int16_t *tmp = (int16_t *)malloc(kFrames * 2 * sizeof(int16_t));
        for (uint32_t i = 0; i < kFrames; ++i) tmp[i * 2] = rctl_capture_float_s16(inL[i]);
        for (uint32_t i = 0; i < kFrames; ++i) tmp[i * 2 + 1] = rctl_capture_float_s16(inR[i]);
        int16_t *samples = (int16_t *)malloc(kFrames * 2 * sizeof(int16_t));
        memcpy(samples, tmp, kFrames * 2 * sizeof(int16_t));
        OldPkt *pkt = (OldPkt *)calloc(1, sizeof(OldPkt));
        pkt->rate = 48000; pkt->ch = 2; pkt->frames = kFrames; pkt->samples = samples;
        pthread_mutex_lock(&mtx);
        pkt->pts = pts; pts += 21333;
        pthread_mutex_unlock(&mtx);
        pthread_mutex_lock(&mtx);
        OldPkt *popped = pkt;
        pthread_mutex_unlock(&mtx);
        free(tmp);
        uint64_t t1 = now_ns();
        gSink ^= (uint16_t)popped->samples[it & 1023];
        free(popped->samples);
        free(popped);
        tb[it] = t1 - t0;
    }
    gTrack.store(false); malloc_logger = nullptr;
    uint64_t beforeAllocs = gAllocs.load();

    auto *ring = new rctl::AudioCaptureRing();
    gThread = pthread_self(); gAllocs.store(0); malloc_logger = logger_cb; gTrack.store(true);
    for (int it = 0; it < iters; ++it) {
        uint64_t t0 = now_ns();
        rctl::AudioCaptureRing::Slot *slot = nullptr;
        uint64_t pos = 0;
        ring->try_claim(&slot, &pos);
        rctl_capture_planar_float_to_s16_stereo(inL, inR, slot->samples(), kFrames);
        uint64_t p = ring->ptsUs.fetch_add(21333, std::memory_order_relaxed);
        rctl::AudioCaptureRing::write_header(slot, 3, p, 48000, 2, kFrames);
        ring->publish(slot, pos);
        rctl::AudioCaptureRing::Slot *popped = nullptr;
        uint64_t cpos = 0;
        ring->try_pop(&popped, &cpos);
        gSink ^= popped->wireData()[21 + (it & 1023)];
        ring->release(popped, cpos);
        uint64_t t1 = now_ns();
        ta[it] = t1 - t0;
    }
    gTrack.store(false); malloc_logger = nullptr;
    uint64_t afterAllocs = gAllocs.load();
    delete ring;

    Stats sb = summarize(tb), sa = summarize(ta);
    printf("  %-22s: BEFORE p50=%5.0f ns (%.1f allocs/op) -> AFTER p50=%4.0f ns (%.1f allocs/op)  speedup=%5.2fx\n",
           "planar enq+deq", sb.p50, (double)beforeAllocs / iters, sa.p50, (double)afterAllocs / iters, sb.p50 / sa.p50);
}

// --- Annex-B packetizer: old per-frame realloc+free vs new reusable rctl_annexb_pack ---
struct OldBuf { uint8_t *p; size_t len, cap; };
static bool old_buf_append(OldBuf *b, const void *d, size_t n) {
    if (b->len + n > b->cap) {
        size_t cap = (b->len + n) * 2 + 1024;
        uint8_t *p = (uint8_t *)realloc(b->p, cap);
        if (!p) return false;
        b->p = p; b->cap = cap;
    }
    memcpy(b->p + b->len, d, n);
    b->len += n;
    return true;
}

static void bench_annexb() {
    printf("\n=== D. H264Encoder Annex-B Packetizer (160 KB 4-slice IDR keyframe) ===\n");
    uint8_t sps[24], pps[8];
    memset(sps, 0x67, sizeof(sps));
    memset(pps, 0x68, sizeof(pps));
    const uint8_t *psPtrs[2] = {sps, pps};
    const size_t psSizes[2] = {sizeof(sps), sizeof(pps)};
    // Build a realistic 160 KB AVCC keyframe with 4 x 40 KB slices.
    std::vector<uint8_t> avcc;
    for (int s = 0; s < 4; ++s) {
        uint32_t nlen = 40000;
        avcc.push_back((nlen >> 24) & 0xff); avcc.push_back((nlen >> 16) & 0xff);
        avcc.push_back((nlen >> 8) & 0xff);  avcc.push_back(nlen & 0xff);
        size_t off = avcc.size();
        avcc.resize(off + nlen, (uint8_t)(0x65 + s));
    }

    const int iters = 5000;
    std::vector<uint64_t> tb(iters), ta(iters);
    const uint8_t sc[4] = {0, 0, 0, 1};

    gThread = pthread_self(); gAllocs.store(0); malloc_logger = logger_cb; gTrack.store(true);
    for (int it = 0; it < iters; ++it) {
        uint64_t t0 = now_ns();
        OldBuf out = {};
        old_buf_append(&out, sc, 4); old_buf_append(&out, sps, sizeof(sps));
        old_buf_append(&out, sc, 4); old_buf_append(&out, pps, sizeof(pps));
        size_t off = 0;
        while (off + 4 <= avcc.size()) {
            uint32_t nl = ((uint32_t)avcc[off] << 24) | ((uint32_t)avcc[off+1] << 16) |
                          ((uint32_t)avcc[off+2] << 8) | avcc[off+3];
            off += 4;
            old_buf_append(&out, sc, 4);
            old_buf_append(&out, avcc.data() + off, nl);
            off += nl;
        }
        gSink ^= out.p[it & 1023] ^ out.len;
        free(out.p);
        uint64_t t1 = now_ns();
        tb[it] = t1 - t0;
    }
    gTrack.store(false); malloc_logger = nullptr;
    uint64_t beforeAllocs = gAllocs.load();

    rctl_annexb_buf reused = {};
    // Warmup 1 frame (first frame grows reusable buffer once)
    rctl_annexb_pack(&reused, psPtrs, psSizes, 2, avcc.data(), avcc.size(), 4);
    gThread = pthread_self(); gAllocs.store(0); malloc_logger = logger_cb; gTrack.store(true);
    for (int it = 0; it < iters; ++it) {
        uint64_t t0 = now_ns();
        rctl_annexb_pack(&reused, psPtrs, psSizes, 2, avcc.data(), avcc.size(), 4);
        gSink ^= reused.data[it & 1023] ^ reused.len;
        rctl_annexb_buf_trim(&reused);
        uint64_t t1 = now_ns();
        ta[it] = t1 - t0;
    }
    gTrack.store(false); malloc_logger = nullptr;
    uint64_t afterAllocs = gAllocs.load();
    rctl_annexb_buf_free(&reused);

    Stats sb = summarize(tb), sa = summarize(ta);
    printf("  %-22s: BEFORE p50=%5.0f ns (%.1f allocs/op) -> AFTER p50=%5.0f ns (%.1f allocs/op)  speedup=%5.2fx\n",
           "160KB IDR Annex-B", sb.p50, (double)beforeAllocs / iters, sa.p50, (double)afterAllocs / iters, sb.p50 / sa.p50);
}

// --- E. GamePointer / GameKeyboard JSON + lease fast path vs NSJSONSerialization baseline ---
static void bench_input_json() {
    printf("\n=== E. GamePointer & GameKeyboard Parse+Lease (BEFORE NSJSON vs AFTER FastPath) ===\n");
    @autoreleasepool {
        NSData *ptrData = [@"{\"action\":\"move\",\"owner\":\"0123456789abcdef0123456789abcdef\",\"sequence\":42,\"dx\":12.5,\"dy\":-8.25,\"wheel\":0.5}"
                           dataUsingEncoding:NSUTF8StringEncoding];
        NSData *kbdData = [@"{\"action\":\"state\",\"owner\":\"0123456789abcdef0123456789abcdef\",\"sequence\":42,\"keys\":[4,26,225,224]}"
                           dataUsingEncoding:NSUTF8StringEncoding];
        const int iters = 10000;
        std::vector<uint64_t> tb(iters), ta(iters);

        // Pointer move: BEFORE (NSJSONSerialization + NSCharacterSet + std::string lease) vs AFTER (InputJsonFast + zero-alloc lease)
        {
            rctl::PointerLease baseLease, fastLease;
            baseLease.acquire("0123456789abcdef0123456789abcdef", 1000);
            fastLease.acquire("0123456789abcdef0123456789abcdef", 1000);
            NSCharacterSet *hex = [NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"];
            gThread = pthread_self(); gAllocs.store(0); malloc_logger = logger_cb; gTrack.store(true);
            for (int i = 0; i < iters; ++i) {
                @autoreleasepool {
                    uint64_t t0 = now_ns();
                    id obj = [NSJSONSerialization JSONObjectWithData:ptrData options:0 error:nil];
                    if ([obj isKindOfClass:[NSDictionary class]]) {
                        NSString *owner = obj[@"owner"];
                        id seq = obj[@"sequence"], dx = obj[@"dx"], dy = obj[@"dy"], wheel = obj[@"wheel"];
                        if (rctl_script_string(owner, 32) && owner.length == 32 &&
                            [owner rangeOfCharacterFromSet:hex.invertedSet].location == NSNotFound &&
                            rctl_script_number(seq, 1, UINT32_MAX, true) &&
                            rctl_script_number(dx, -2048, 2048, false) &&
                            rctl_script_number(dy, -2048, 2048, false) &&
                            rctl_script_number(wheel, -120, 120, false)) {
                            std::string idStr(owner.UTF8String);
                            gSink ^= (uint64_t)baseLease.matches(idStr, 1500) ^ (uint64_t)[dx doubleValue];
                        }
                    }
                    uint64_t t1 = now_ns();
                    tb[i] = t1 - t0;
                }
            }
            gTrack.store(false); malloc_logger = nullptr;
            uint64_t beforeAllocs = gAllocs.load();

            const uint8_t *bytes = static_cast<const uint8_t *>(ptrData.bytes);
            const size_t len = ptrData.length;
            gThread = pthread_self(); gAllocs.store(0); malloc_logger = logger_cb; gTrack.store(true);
            for (int i = 0; i < iters; ++i) {
                uint64_t t0 = now_ns();
                rctl::FastPointerRequest req;
                if (rctl::parse_fast_pointer_request(bytes, len, &req) == rctl::FastJsonStatus::OK &&
                    req.validOwner && req.validSeq && req.validDx && req.validDy && req.validWheel) {
                    gSink ^= (uint64_t)fastLease.matches(req.owner, 32, 1500) ^ (uint64_t)req.dx;
                }
                uint64_t t1 = now_ns();
                ta[i] = t1 - t0;
            }
            gTrack.store(false); malloc_logger = nullptr;
            uint64_t afterAllocs = gAllocs.load();
            Stats sb = summarize(tb), sa = summarize(ta);
            printf("  %-22s: BEFORE p50=%5.0f ns (%.1f allocs/op) -> AFTER p50=%5.0f ns (%.1f allocs/op)  speedup=%5.2fx\n",
                   "Pointer move+lease", sb.p50, (double)beforeAllocs / iters, sa.p50, (double)afterAllocs / iters, sb.p50 / sa.p50);
        }

        // Keyboard state (4 keys): BEFORE vs AFTER
        {
            rctl::KeyboardLease baseLease, fastLease;
            baseLease.acquire("0123456789abcdef0123456789abcdef", 1000);
            fastLease.acquire("0123456789abcdef0123456789abcdef", 1000);
            NSCharacterSet *hex = [NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"];
            gThread = pthread_self(); gAllocs.store(0); malloc_logger = logger_cb; gTrack.store(true);
            for (int i = 0; i < iters; ++i) {
                @autoreleasepool {
                    uint64_t t0 = now_ns();
                    id obj = [NSJSONSerialization JSONObjectWithData:kbdData options:0 error:nil];
                    if ([obj isKindOfClass:[NSDictionary class]]) {
                        NSString *owner = obj[@"owner"];
                        NSArray *keys = obj[@"keys"];
                        if (rctl_script_string(owner, 32) && owner.length == 32 &&
                            [owner rangeOfCharacterFromSet:hex.invertedSet].location == NSNotFound &&
                            [keys isKindOfClass:[NSArray class]]) {
                            std::set<uint16_t> ks;
                            for (id k in keys) ks.insert((uint16_t)[k unsignedIntValue]);
                            std::string idStr(owner.UTF8String);
                            gSink ^= (uint64_t)baseLease.matches(idStr, 1500) ^ ks.size();
                        }
                    }
                    uint64_t t1 = now_ns();
                    tb[i] = t1 - t0;
                }
            }
            gTrack.store(false); malloc_logger = nullptr;
            uint64_t beforeAllocs = gAllocs.load();

            const uint8_t *bytes = static_cast<const uint8_t *>(kbdData.bytes);
            const size_t len = kbdData.length;
            gThread = pthread_self(); gAllocs.store(0); malloc_logger = logger_cb; gTrack.store(true);
            for (int i = 0; i < iters; ++i) {
                uint64_t t0 = now_ns();
                rctl::FastKeyboardRequest req;
                if (rctl::parse_fast_keyboard_request(bytes, len, &req) == rctl::FastJsonStatus::OK &&
                    req.validOwner && req.validSeq && req.keysError == rctl::FastKeyboardRequest::KeysOK) {
                    gSink ^= (uint64_t)fastLease.matches(req.owner, 32, 1500) ^ req.keyCount;
                }
                uint64_t t1 = now_ns();
                ta[i] = t1 - t0;
            }
            gTrack.store(false); malloc_logger = nullptr;
            uint64_t afterAllocs = gAllocs.load();
            Stats sb = summarize(tb), sa = summarize(ta);
            printf("  %-22s: BEFORE p50=%5.0f ns (%.1f allocs/op) -> AFTER p50=%5.0f ns (%.1f allocs/op)  speedup=%5.2fx\n",
                   "Keyboard 4-key+lease", sb.p50, (double)beforeAllocs / iters, sa.p50, (double)afterAllocs / iters, sb.p50 / sa.p50);
        }
    }
}

int main() {
    printf("rctl device-media BEFORE vs AFTER pipeline microbenchmarks\n");
    bench_vmic_e2e();
    bench_capture_pcm_neon();
    bench_audio_capture_queue();
    bench_annexb();
    bench_input_json();
    printf("\n(sink=%llu)\n", (unsigned long long)gSink);
    return 0;
}
