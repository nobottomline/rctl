#pragma once

#include <AudioToolbox/AudioToolbox.h>
#include <cmath>
#include <stdint.h>
#include <string.h>
#if defined(__aarch64__) || defined(__ARM_NEON)
#include <arm_neon.h>
#endif

#include "audio/VirtualMicDSP.h"

static inline void rctl_vmic_s16_to_f32(const int16_t *src, float *dst, uint32_t count) {
    uint32_t i = 0;
#if defined(__aarch64__) || defined(__ARM_NEON)
    const float32x4_t scale = vdupq_n_f32(1.0f / 32768.0f);
    for (; i + 8 <= count; i += 8) {
        int16x8_t s = vld1q_s16(src + i);
        float32x4_t lo = vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_low_s16(s))), scale);
        float32x4_t hi = vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_high_s16(s))), scale);
        vst1q_f32(dst + i, lo);
        vst1q_f32(dst + i + 4, hi);
    }
    for (; i + 4 <= count; i += 4) {
        int16x4_t s = vld1_s16(src + i);
        float32x4_t v = vmulq_f32(vcvtq_f32_s32(vmovl_s16(s)), scale);
        vst1q_f32(dst + i, v);
    }
#endif
    for (; i < count; ++i) dst[i] = static_cast<float>(src[i]) * (1.0f / 32768.0f);
}

static inline void rctl_vmic_s16_to_f32_stereo(const int16_t *src, float *dst, uint32_t count) {
    uint32_t i = 0;
#if defined(__aarch64__) || defined(__ARM_NEON)
    const float32x4_t scale = vdupq_n_f32(1.0f / 32768.0f);
    for (; i + 4 <= count; i += 4) {
        int16x4_t s = vld1_s16(src + i);
        float32x4_t v = vmulq_f32(vcvtq_f32_s32(vmovl_s16(s)), scale);
        float32x4x2_t pair = {{v, v}};
        vst2q_f32(dst + i * 2, pair);
    }
#endif
    for (; i < count; ++i) {
        float v = static_cast<float>(src[i]) * (1.0f / 32768.0f);
        dst[i * 2] = v;
        dst[i * 2 + 1] = v;
    }
}

static inline void rctl_vmic_s16_to_s16_stereo(const int16_t *src, int16_t *dst, uint32_t count) {
    uint32_t i = 0;
#if defined(__aarch64__) || defined(__ARM_NEON)
    for (; i + 8 <= count; i += 8) {
        int16x8_t v = vld1q_s16(src + i);
        int16x8x2_t pair = {{v, v}};
        vst2q_s16(dst + i * 2, pair);
    }
#endif
    for (; i < count; ++i) {
        int16_t v = src[i];
        dst[i * 2] = v;
        dst[i * 2 + 1] = v;
    }
}

// Realtime-safe, allocation-free writer from a contiguous mono int16 block
// into an AudioUnit AudioBufferList. Hoists format decoding and buffer bounds
// checks once per block instead of per sample.
static inline void rctl_virtual_mic_write_abl(AudioBufferList *io,
                                              const AudioStreamBasicDescription &format,
                                              uint32_t frameOffset,
                                              const int16_t *mono,
                                              uint32_t count) {
    if (!io || !io->mNumberBuffers || !mono || !count) return;
    const bool nonInterleaved = (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    const UInt32 channels = format.mChannelsPerFrame > 1 ? format.mChannelsPerFrame : 1;

    if ((format.mFormatFlags & kAudioFormatFlagIsFloat) && format.mBitsPerChannel == 32) {
        if (nonInterleaved) {
            const float *firstConverted = nullptr;
            uint32_t firstConvertedCount = 0;
            for (UInt32 b = 0; b < io->mNumberBuffers; ++b) {
                if (!io->mBuffers[b].mData) continue;
                uint32_t capFrames = io->mBuffers[b].mDataByteSize / sizeof(float);
                if (capFrames <= frameOffset) continue;
                uint32_t n = capFrames - frameOffset;
                if (n > count) n = count;
                float *dst = static_cast<float *>(io->mBuffers[b].mData) + frameOffset;
                if (firstConverted && n <= firstConvertedCount) {
                    memcpy(dst, firstConverted, n * sizeof(float));
                } else {
                    rctl_vmic_s16_to_f32(mono, dst, n);
                    if (!firstConverted || n > firstConvertedCount) {
                        firstConverted = dst;
                        firstConvertedCount = n;
                    }
                }
            }
        } else if (io->mBuffers[0].mData) {
            uint32_t capFrames = io->mBuffers[0].mDataByteSize / (channels * sizeof(float));
            if (capFrames <= frameOffset) return;
            uint32_t n = capFrames - frameOffset;
            if (n > count) n = count;
            float *dst = static_cast<float *>(io->mBuffers[0].mData) + frameOffset * channels;
            if (channels == 1) {
                rctl_vmic_s16_to_f32(mono, dst, n);
            } else if (channels == 2) {
                rctl_vmic_s16_to_f32_stereo(mono, dst, n);
            } else {
                for (uint32_t i = 0; i < n; ++i) {
                    float v = static_cast<float>(mono[i]) * (1.0f / 32768.0f);
                    float *out = dst + i * channels;
                    for (UInt32 c = 0; c < channels; ++c) out[c] = v;
                }
            }
        }
        return;
    }

    if ((format.mFormatFlags & kAudioFormatFlagIsSignedInteger) && format.mBitsPerChannel == 16) {
        if (nonInterleaved) {
            for (UInt32 b = 0; b < io->mNumberBuffers; ++b) {
                if (!io->mBuffers[b].mData) continue;
                uint32_t capFrames = io->mBuffers[b].mDataByteSize / sizeof(int16_t);
                if (capFrames <= frameOffset) continue;
                uint32_t n = capFrames - frameOffset;
                if (n > count) n = count;
                memcpy(static_cast<int16_t *>(io->mBuffers[b].mData) + frameOffset, mono, n * sizeof(int16_t));
            }
        } else if (io->mBuffers[0].mData) {
            uint32_t capFrames = io->mBuffers[0].mDataByteSize / (channels * sizeof(int16_t));
            if (capFrames <= frameOffset) return;
            uint32_t n = capFrames - frameOffset;
            if (n > count) n = count;
            int16_t *dst = static_cast<int16_t *>(io->mBuffers[0].mData) + frameOffset * channels;
            if (channels == 1) {
                memcpy(dst, mono, n * sizeof(int16_t));
            } else if (channels == 2) {
                rctl_vmic_s16_to_s16_stereo(mono, dst, n);
            } else {
                for (uint32_t i = 0; i < n; ++i) {
                    int16_t v = mono[i];
                    int16_t *out = dst + i * channels;
                    for (UInt32 c = 0; c < channels; ++c) out[c] = v;
                }
            }
        }
        return;
    }

    if ((format.mFormatFlags & kAudioFormatFlagIsSignedInteger) && format.mBitsPerChannel == 32) {
        UInt32 fractionBits = (format.mFormatFlags & kLinearPCMFormatFlagsSampleFractionMask) >>
                              kLinearPCMFormatFlagsSampleFractionShift;
        if (!fractionBits) fractionBits = 31;
        if (fractionBits > 31u) fractionBits = 31u;
        const bool shiftUp = fractionBits >= 15;
        const int64_t mul = shiftUp ? (1LL << (fractionBits - 15)) : 1;
        const int32_t div = shiftUp ? 1 : (1 << (15 - fractionBits));

        if (nonInterleaved) {
            const int32_t *firstConverted = nullptr;
            uint32_t firstConvertedCount = 0;
            for (UInt32 b = 0; b < io->mNumberBuffers; ++b) {
                if (!io->mBuffers[b].mData) continue;
                uint32_t capFrames = io->mBuffers[b].mDataByteSize / sizeof(int32_t);
                if (capFrames <= frameOffset) continue;
                uint32_t n = capFrames - frameOffset;
                if (n > count) n = count;
                int32_t *dst = static_cast<int32_t *>(io->mBuffers[b].mData) + frameOffset;
                if (firstConverted && n <= firstConvertedCount) {
                    memcpy(dst, firstConverted, n * sizeof(int32_t));
                } else {
                    if (shiftUp) {
                        for (uint32_t i = 0; i < n; ++i)
                            dst[i] = static_cast<int32_t>(static_cast<int64_t>(mono[i]) * mul);
                    } else {
                        for (uint32_t i = 0; i < n; ++i)
                            dst[i] = static_cast<int32_t>(mono[i]) / div;
                    }
                    if (!firstConverted || n > firstConvertedCount) {
                        firstConverted = dst;
                        firstConvertedCount = n;
                    }
                }
            }
        } else if (io->mBuffers[0].mData) {
            uint32_t capFrames = io->mBuffers[0].mDataByteSize / (channels * sizeof(int32_t));
            if (capFrames <= frameOffset) return;
            uint32_t n = capFrames - frameOffset;
            if (n > count) n = count;
            int32_t *dst = static_cast<int32_t *>(io->mBuffers[0].mData) + frameOffset * channels;
            for (uint32_t i = 0; i < n; ++i) {
                int32_t v = shiftUp ? static_cast<int32_t>(static_cast<int64_t>(mono[i]) * mul)
                                    : static_cast<int32_t>(mono[i]) / div;
                int32_t *out = dst + i * channels;
                for (UInt32 c = 0; c < channels; ++c) out[c] = v;
            }
        }
    }
}

// Render resampled mono PCM from `ring` directly into `io` in bounded stack
// chunks so arbitrarily large AudioUnit buffers never allocate on the heap.
static inline bool rctl_virtual_mic_render_abl(RCTLVirtualMicResampler &resampler,
                                               const std::atomic<int16_t> *ring,
                                               size_t capacity,
                                               uint64_t write, uint64_t read,
                                               double sourceRate,
                                               const AudioStreamBasicDescription &format,
                                               uint32_t outputFrames,
                                               uint64_t maxBacklog, uint64_t targetBacklog,
                                               AudioBufferList *io,
                                               uint64_t *newRead) {
    if (!ring || capacity < 2 || !io || !outputFrames || !newRead) return false;
    constexpr uint32_t kChunk = 1024;
    int16_t mono[kChunk];
    if (outputFrames <= kChunk) {
        if (!resampler.renderBlock(ring, capacity, write, read, sourceRate, format.mSampleRate,
                                   outputFrames, maxBacklog, targetBacklog, mono, newRead)) {
            return false;
        }
        rctl_virtual_mic_write_abl(io, format, 0, mono, outputFrames);
        return true;
    }

    // For buffers > 1024 frames, preflight total availability before modifying `io`
    // so an underflow preserves the real microphone buffer intact.
    if (write < read || !std::isfinite(sourceRate) || !std::isfinite(format.mSampleRate) ||
        !(sourceRate > 0.0) || !(format.mSampleRate > 0.0)) {
        return false;
    }
    uint64_t avail = write - read;
    uint64_t effRead = read;
    if (avail > capacity) { effRead = write - capacity; avail = capacity; }
    if (maxBacklog && avail > maxBacklog) {
        uint64_t retained = targetBacklog < avail ? targetBacklog : avail;
        effRead = write - retained;
        avail = retained;
    }
    double ratio = sourceRate / format.mSampleRate;
    double totalNeeded = 1.0 + static_cast<double>(outputFrames - 1) * ratio + 2.0;
    if (!std::isfinite(totalNeeded) || totalNeeded > static_cast<double>(avail)) {
        *newRead = effRead;
        return false;
    }

    uint64_t curRead = read;
    uint32_t offset = 0;
    while (offset < outputFrames) {
        uint32_t n = outputFrames - offset;
        if (n > kChunk) n = kChunk;
        uint64_t nextRead = curRead;
        // Apply maxBacklog clamp only on the first chunk so multi-chunk renders stay continuous.
        if (!resampler.renderBlock(ring, capacity, write, curRead, sourceRate, format.mSampleRate,
                                   n, offset == 0 ? maxBacklog : 0, targetBacklog, mono, &nextRead)) {
            *newRead = curRead;
            return offset > 0;
        }
        rctl_virtual_mic_write_abl(io, format, offset, mono, n);
        curRead = nextRead;
        offset += n;
    }
    *newRead = curRead;
    return true;
}
