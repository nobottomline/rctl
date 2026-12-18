#pragma once

#include <math.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <Accelerate/Accelerate.h>
#include <dispatch/dispatch.h>
#if defined(__aarch64__) || defined(__ARM_NEON)
#include <arm_neon.h>
#endif

// Render-server pixels are not necessarily in UIKit's fixed portrait space.
// CADisplay rotN describes the panel offset; vImage's counterclockwise quadrant
// convention normalizes it (rot270, for example, needs a clockwise quarter turn).
struct rctl_display_geometry {
    size_t render_width, render_height;
    size_t width, height;
    unsigned char rotation;
};

static inline bool rctl_display_dimension(double value) {
    return isfinite(value) && value >= 2 && value <= 16384 && floor(value) == value;
}

static inline bool rctl_display_geometry_resolve(double width, double height,
                                                double renderWidth, double renderHeight,
                                                const char *orientation,
                                                rctl_display_geometry *out) {
    if (!out || !rctl_display_dimension(width) || !rctl_display_dimension(height) ||
        !rctl_display_dimension(renderWidth) || !rctl_display_dimension(renderHeight) ||
        !orientation) return false;
    unsigned char rotation;
    if (!strcmp(orientation, "rot0")) rotation = 0;
    else if (!strcmp(orientation, "rot90")) rotation = 1;
    else if (!strcmp(orientation, "rot180")) rotation = 2;
    else if (!strcmp(orientation, "rot270")) rotation = 3;
    else return false;
    if (width != (rotation & 1 ? renderHeight : renderWidth) ||
        height != (rotation & 1 ? renderWidth : renderHeight)) return false;
    *out = {(size_t)renderWidth, (size_t)renderHeight,
            (size_t)width, (size_t)height, rotation};
    return true;
}

static inline bool rctl_display_buffers_overlap(const void *a, size_t aBytes,
                                                const void *b, size_t bBytes) {
    uintptr_t a0 = (uintptr_t)a;
    uintptr_t b0 = (uintptr_t)b;
    if (a0 == b0) return true;
    return a0 < b0 ? (b0 - a0) < aBytes : (a0 - b0) < bBytes;
}

struct rctl_rot90_ctx {
    const uint8_t *sBase;
    uint8_t *dBase;
    size_t w, h, sStride, dStride;
    size_t fullX, fullY, tilesPerStrip;
    bool ccw;
};

static inline void rctl_rot90_strip(void *raw, size_t strip) {
    const rctl_rot90_ctx *c = (const rctl_rot90_ctx *)raw;
    constexpr size_t kTile = 32;
    const size_t totalXTiles = c->fullX / kTile;
    const size_t xTileBegin = strip * c->tilesPerStrip;
    if (xTileBegin >= totalXTiles) return;
    size_t xTileEnd = xTileBegin + c->tilesPerStrip;
    if (xTileEnd > totalXTiles) xTileEnd = totalXTiles;

    const uint8_t *sBase = c->sBase;
    uint8_t *dBase = c->dBase;
    const size_t w = c->w, h = c->h, sStride = c->sStride, dStride = c->dStride;
    const size_t fullY = c->fullY;
    const bool ccw = c->ccw;

#if defined(__aarch64__)
    alignas(64) uint32_t tile[kTile][kTile + 1];
#endif
    for (size_t xt = xTileBegin; xt < xTileEnd; ++xt) {
        const size_t tx = xt * kTile;
        const size_t dstRowBase = ccw ? (w - tx - kTile) : tx;
        for (size_t colStep = 0; colStep < fullY; colStep += kTile) {
            const size_t ty = ccw ? colStep : (h - kTile - colStep);
            const size_t dstColOff = colStep * 4;
#if defined(__aarch64__)
            for (size_t ly = 0; ly < kTile; ly += 4) {
                const size_t y = ty + ly;
                const uint8_t *sr0 = sBase + (ccw ? (y + 0) : (y + 3)) * sStride + tx * 4;
                const uint8_t *sr1 = sBase + (ccw ? (y + 1) : (y + 2)) * sStride + tx * 4;
                const uint8_t *sr2 = sBase + (ccw ? (y + 2) : (y + 1)) * sStride + tx * 4;
                const uint8_t *sr3 = sBase + (ccw ? (y + 3) : (y + 0)) * sStride + tx * 4;
                const size_t dstCol = ccw ? ly : (kTile - 4 - ly);
                for (size_t lx = 0; lx < kTile; lx += 4) {
                    const size_t sxOff = lx * 4;
                    uint32x4_t r0 = vreinterpretq_u32_u8(vld1q_u8(sr0 + sxOff));
                    uint32x4_t r1 = vreinterpretq_u32_u8(vld1q_u8(sr1 + sxOff));
                    uint32x4_t r2 = vreinterpretq_u32_u8(vld1q_u8(sr2 + sxOff));
                    uint32x4_t r3 = vreinterpretq_u32_u8(vld1q_u8(sr3 + sxOff));

                    uint32x4_t a0 = vtrn1q_u32(r0, r1);
                    uint32x4_t a1 = vtrn2q_u32(r0, r1);
                    uint32x4_t a2 = vtrn1q_u32(r2, r3);
                    uint32x4_t a3 = vtrn2q_u32(r2, r3);

                    uint32x4_t t0 = vreinterpretq_u32_u64(vtrn1q_u64(vreinterpretq_u64_u32(a0), vreinterpretq_u64_u32(a2)));
                    uint32x4_t t1 = vreinterpretq_u32_u64(vtrn1q_u64(vreinterpretq_u64_u32(a1), vreinterpretq_u64_u32(a3)));
                    uint32x4_t t2 = vreinterpretq_u32_u64(vtrn2q_u64(vreinterpretq_u64_u32(a0), vreinterpretq_u64_u32(a2)));
                    uint32x4_t t3 = vreinterpretq_u32_u64(vtrn2q_u64(vreinterpretq_u64_u32(a1), vreinterpretq_u64_u32(a3)));

                    if (ccw) {
                        vst1q_u32(&tile[kTile - 1 - lx][dstCol], t0);
                        vst1q_u32(&tile[kTile - 2 - lx][dstCol], t1);
                        vst1q_u32(&tile[kTile - 3 - lx][dstCol], t2);
                        vst1q_u32(&tile[kTile - 4 - lx][dstCol], t3);
                    } else {
                        vst1q_u32(&tile[lx + 0][dstCol], t0);
                        vst1q_u32(&tile[lx + 1][dstCol], t1);
                        vst1q_u32(&tile[lx + 2][dstCol], t2);
                        vst1q_u32(&tile[lx + 3][dstCol], t3);
                    }
                }
            }
            for (size_t row = 0; row < kTile; ++row) {
                uint8_t *dp = dBase + (dstRowBase + row) * dStride + dstColOff;
                const uint32_t *tp = tile[row];
                vst1q_u8(dp +   0, vreinterpretq_u8_u32(vld1q_u32(tp +  0)));
                vst1q_u8(dp +  16, vreinterpretq_u8_u32(vld1q_u32(tp +  4)));
                vst1q_u8(dp +  32, vreinterpretq_u8_u32(vld1q_u32(tp +  8)));
                vst1q_u8(dp +  48, vreinterpretq_u8_u32(vld1q_u32(tp + 12)));
                vst1q_u8(dp +  64, vreinterpretq_u8_u32(vld1q_u32(tp + 16)));
                vst1q_u8(dp +  80, vreinterpretq_u8_u32(vld1q_u32(tp + 20)));
                vst1q_u8(dp +  96, vreinterpretq_u8_u32(vld1q_u32(tp + 24)));
                vst1q_u8(dp + 112, vreinterpretq_u8_u32(vld1q_u32(tp + 28)));
            }
#else
            for (size_t y = ty; y < ty + kTile; ++y) {
                const uint8_t *sRow = sBase + y * sStride;
                const size_t dxOff = (ccw ? y : (h - 1 - y)) * 4;
                for (size_t x = tx; x < tx + kTile; ++x) {
                    const size_t dy = ccw ? (w - 1 - x) : x;
                    memcpy(dBase + dy * dStride + dxOff, sRow + x * 4, 4);
                }
            }
#endif
        }
    }
}

// Separate, non-overlapping buffers, exact dimensions and padded row strides.
// No scaling or interpolation: preserve every BGRA pixel, including alpha.
// Cache-blocked ARM64 NEON implementation avoids vImage's per-frame GCD tiling
// allocations and strided cache-miss stalls on rotated panels (e.g. iPad Pro rot270).
static inline bool rctl_display_normalize(const vImage_Buffer *src, vImage_Buffer *dst,
                                          unsigned char rotation) {
    if (!src || !dst || !src->data || !dst->data || rotation > 3 ||
        !src->width || !src->height || src->width > 16384 || src->height > 16384 ||
        dst->width != (rotation & 1 ? src->height : src->width) ||
        dst->height != (rotation & 1 ? src->width : src->height) ||
        src->rowBytes < src->width * 4 || dst->rowBytes < dst->width * 4 ||
        src->rowBytes > SIZE_MAX / src->height || dst->rowBytes > SIZE_MAX / dst->height) {
        return false;
    }

    const size_t w = src->width;
    const size_t h = src->height;
    const size_t sStride = src->rowBytes;
    const size_t dStride = dst->rowBytes;
    const size_t sSpan = (h - 1) * sStride + w * 4;
    const size_t dSpan = (dst->height - 1) * dStride + dst->width * 4;
    if (rctl_display_buffers_overlap(src->data, sSpan, dst->data, dSpan)) return false;

    const uint8_t *sBase = (const uint8_t *)src->data;
    uint8_t *dBase = (uint8_t *)dst->data;

    if (rotation == 0) {
        const size_t rowLen = w * 4;
        if (sStride == rowLen && dStride == rowLen) {
            memcpy(dBase, sBase, rowLen * h);
        } else {
            for (size_t y = 0; y < h; ++y) {
                memcpy(dBase + y * dStride, sBase + y * sStride, rowLen);
            }
        }
        return true;
    }

    if (rotation == 2) {
        for (size_t y = 0; y < h; ++y) {
            const uint8_t *sRow = sBase + y * sStride;
            uint8_t *dRow = dBase + (h - 1 - y) * dStride;
            size_t x = 0;
#if defined(__aarch64__) || defined(__ARM_NEON)
            for (; x + 8 <= w; x += 8) {
                uint32x4_t v0 = vreinterpretq_u32_u8(vld1q_u8(sRow + x * 4));
                uint32x4_t v1 = vreinterpretq_u32_u8(vld1q_u8(sRow + (x + 4) * 4));
                v0 = vrev64q_u32(v0);
                v1 = vrev64q_u32(v1);
                v0 = vextq_u32(v0, v0, 2);
                v1 = vextq_u32(v1, v1, 2);
                vst1q_u8(dRow + (w - 4 - x) * 4, vreinterpretq_u8_u32(v0));
                vst1q_u8(dRow + (w - 8 - x) * 4, vreinterpretq_u8_u32(v1));
            }
            for (; x + 4 <= w; x += 4) {
                uint32x4_t v0 = vreinterpretq_u32_u8(vld1q_u8(sRow + x * 4));
                v0 = vrev64q_u32(v0);
                v0 = vextq_u32(v0, v0, 2);
                vst1q_u8(dRow + (w - 4 - x) * 4, vreinterpretq_u8_u32(v0));
            }
#endif
            for (; x < w; ++x) {
                memcpy(dRow + (w - 1 - x) * 4, sRow + x * 4, 4);
            }
        }
        return true;
    }

    // rotation == 1 (90 CCW: dx = y, dy = w - 1 - x)
    // rotation == 3 (270 CW: dx = h - 1 - y, dy = x)
    constexpr size_t kTile = 32;
    const bool ccw = (rotation == 1);
    const size_t fullX = (w / kTile) * kTile;
    const size_t fullY = (h / kTile) * kTile;
    const size_t totalXTiles = fullX / kTile;
    if (totalXTiles > 0 && fullY > 0) {
        size_t strips = (w * h >= 524288 && totalXTiles >= 8) ? 8 : ((w * h >= 262144 && totalXTiles >= 4) ? 4 : 1);
        size_t tilesPerStrip = (totalXTiles + strips - 1) / strips;
        rctl_rot90_ctx ctx = {sBase, dBase, w, h, sStride, dStride, fullX, fullY, tilesPerStrip, ccw};
        if (strips > 1) {
            dispatch_apply_f(strips, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0),
                             &ctx, rctl_rot90_strip);
        } else {
            rctl_rot90_strip(&ctx, 0);
        }
    }
    // Right-edge strip (x in [fullX, w), all y)
    for (size_t y = 0; y < h; ++y) {
        const uint8_t *sRow = sBase + y * sStride;
        const size_t dxOff = (ccw ? y : (h - 1 - y)) * 4;
        for (size_t x = fullX; x < w; ++x) {
            const size_t dy = ccw ? (w - 1 - x) : x;
            memcpy(dBase + dy * dStride + dxOff, sRow + x * 4, 4);
        }
    }
    // Remaining y strip (for ccw: y in [fullY, h); for cw: y in [0, h - fullY), x in [0, fullX))
    if (fullY < h) {
        const size_t yStart = ccw ? fullY : 0;
        const size_t yStop = ccw ? h : (h - fullY);
        for (size_t y = yStart; y < yStop; ++y) {
            const uint8_t *sRow = sBase + y * sStride;
            const size_t dxOff = (ccw ? y : (h - 1 - y)) * 4;
            for (size_t x = 0; x < fullX; ++x) {
                const size_t dy = ccw ? (w - 1 - x) : x;
                memcpy(dBase + dy * dStride + dxOff, sRow + x * 4, 4);
            }
        }
    }
    return true;
}
