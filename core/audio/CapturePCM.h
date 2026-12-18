#pragma once
#include <AudioToolbox/AudioToolbox.h>
#include <math.h>
#include <stddef.h>
#include <stdint.h>
#if defined(__aarch64__) || defined(__ARM_NEON)
#include <arm_neon.h>
#endif

static inline bool rctl_capture_pcm_supported(const AudioStreamBasicDescription &f) {
    if (f.mFormatID != kAudioFormatLinearPCM || !isfinite(f.mSampleRate) ||
        f.mSampleRate < 8000 || f.mSampleRate > 192000 ||
        f.mChannelsPerFrame < 1 || f.mChannelsPerFrame > 2 ||
        (f.mFormatFlags & kAudioFormatFlagIsBigEndian) ||
        !(f.mFormatFlags & kAudioFormatFlagIsPacked)) return false;
    bool floating = (f.mFormatFlags & kAudioFormatFlagIsFloat) != 0;
    bool integer = (f.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0;
    if (!((floating && !integer && f.mBitsPerChannel == 32) ||
          (integer && !floating && f.mBitsPerChannel == 16))) return false;
    unsigned channels = (f.mFormatFlags & kAudioFormatFlagIsNonInterleaved) ? 1 : f.mChannelsPerFrame;
    return f.mBytesPerFrame == channels * (f.mBitsPerChannel / 8);
}

static inline int16_t rctl_capture_float_s16(float v) {
    if (!isfinite(v)) return 0;
    if (v > 1) v = 1;
    if (v < -1) v = -1;
    return static_cast<int16_t>(v * 32767.0f);
}

static inline bool rctl_capture_plane_fits(const AudioBuffer &b, unsigned frames, unsigned bytesPerSample) {
    return b.mData && b.mNumberChannels == 1 && bytesPerSample > 0 && frames <= b.mDataByteSize / bytesPerSample;
}

#if defined(__aarch64__) || defined(__ARM_NEON)
static inline int16x4_t rctl_capture_f32x4_to_s16x4(float32x4_t v) {
    const uint32x4_t absMask = vdupq_n_u32(0x7FFFFFFFu);
    const uint32x4_t infBits = vdupq_n_u32(0x7F800000u);
    const float32x4_t vOne = vdupq_n_f32(1.0f);
    const float32x4_t vNegOne = vdupq_n_f32(-1.0f);
    const float32x4_t vScale = vdupq_n_f32(32767.0f);
    uint32x4_t vu = vreinterpretq_u32_f32(v);
    uint32x4_t finiteMask = vcltq_u32(vandq_u32(vu, absMask), infBits);
    float32x4_t clean = vreinterpretq_f32_u32(vandq_u32(vu, finiteMask));
    float32x4_t clamped = vmaxq_f32(vNegOne, vminq_f32(vOne, clean));
    return vmovn_s32(vcvtq_s32_f32(vmulq_f32(clamped, vScale)));
}
#endif

// Bit-exact vectorized conversion matching rctl_capture_float_s16 (NaN/Inf -> 0,
// clamp [-1, 1], scale 32767.0f, truncate toward zero).
static inline void rctl_capture_float_to_s16(const float *src, int16_t *dst, size_t count) {
    size_t i = 0;
#if defined(__aarch64__) || defined(__ARM_NEON)
    for (; i + 8 <= count; i += 8) {
        int16x4_t lo = rctl_capture_f32x4_to_s16x4(vld1q_f32(src + i));
        int16x4_t hi = rctl_capture_f32x4_to_s16x4(vld1q_f32(src + i + 4));
        vst1q_s16(dst + i, vcombine_s16(lo, hi));
    }
    for (; i + 4 <= count; i += 4) {
        vst1_s16(dst + i, rctl_capture_f32x4_to_s16x4(vld1q_f32(src + i)));
    }
#endif
    for (; i < count; ++i) dst[i] = rctl_capture_float_s16(src[i]);
}

// Single-pass planar stereo Float32 -> interleaved S16LE using NEON vst2.
static inline void rctl_capture_planar_float_to_s16_stereo(const float *left, const float *right,
                                                          int16_t *dst, size_t frames) {
    size_t i = 0;
#if defined(__aarch64__) || defined(__ARM_NEON)
    for (; i + 8 <= frames; i += 8) {
        int16x8_t l = vcombine_s16(rctl_capture_f32x4_to_s16x4(vld1q_f32(left + i)),
                                   rctl_capture_f32x4_to_s16x4(vld1q_f32(left + i + 4)));
        int16x8_t r = vcombine_s16(rctl_capture_f32x4_to_s16x4(vld1q_f32(right + i)),
                                   rctl_capture_f32x4_to_s16x4(vld1q_f32(right + i + 4)));
        int16x8x2_t interleaved = {{l, r}};
        vst2q_s16(dst + i * 2, interleaved);
    }
    for (; i + 4 <= frames; i += 4) {
        int16x4_t l = rctl_capture_f32x4_to_s16x4(vld1q_f32(left + i));
        int16x4_t r = rctl_capture_f32x4_to_s16x4(vld1q_f32(right + i));
        int16x4x2_t interleaved = {{l, r}};
        vst2_s16(dst + i * 2, interleaved);
    }
#endif
    for (; i < frames; ++i) {
        dst[i * 2] = rctl_capture_float_s16(left[i]);
        dst[i * 2 + 1] = rctl_capture_float_s16(right[i]);
    }
}

// Single-pass planar stereo S16 -> interleaved S16 using NEON vst2.
static inline void rctl_capture_planar_s16_to_s16_stereo(const int16_t *left, const int16_t *right,
                                                        int16_t *dst, size_t frames) {
    size_t i = 0;
#if defined(__aarch64__) || defined(__ARM_NEON)
    for (; i + 8 <= frames; i += 8) {
        int16x8x2_t interleaved = {{vld1q_s16(left + i), vld1q_s16(right + i)}};
        vst2q_s16(dst + i * 2, interleaved);
    }
#endif
    for (; i < frames; ++i) {
        dst[i * 2] = left[i];
        dst[i * 2 + 1] = right[i];
    }
}
