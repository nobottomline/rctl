#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

// Reusable byte buffer for Annex-B H.264 access unit assembly.
// Avoids per-frame malloc/realloc/free churn in SpringBoard and foreground apps.
typedef struct {
    uint8_t *data;
    size_t len;
    size_t cap;
} rctl_annexb_buf;

static const size_t kRctlAnnexBMaxRetainedCap = 2U * 1024U * 1024U;
static const uint8_t kRctlAnnexBStartCode[4] = { 0, 0, 0, 1 };

static inline void rctl_annexb_buf_free(rctl_annexb_buf *b) {
    if (!b) return;
    free(b->data);
    b->data = NULL;
    b->len = 0;
    b->cap = 0;
}

static inline bool rctl_annexb_buf_reserve(rctl_annexb_buf *b, size_t needed) {
    if (!b) return false;
    if (needed <= b->cap) return true;
    size_t next = b->cap ? b->cap : 65536;
    while (next < needed) {
        if (next > SIZE_MAX / 2) {
            next = needed;
            break;
        }
        next *= 2;
    }
    uint8_t *p = (uint8_t *)realloc(b->data, next);
    if (!p) return false;
    b->data = p;
    b->cap = next;
    return true;
}

static inline void rctl_annexb_buf_trim(rctl_annexb_buf *b) {
    if (!b) return;
    b->len = 0;
    if (b->cap > kRctlAnnexBMaxRetainedCap) {
        free(b->data);
        b->data = NULL;
        b->cap = 0;
    }
}

static inline uint32_t rctl_read_nal_len(const uint8_t *p, int headerLen) {
    if (headerLen == 4) {
        return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) |
               ((uint32_t)p[2] << 8)  | (uint32_t)p[3];
    }
    if (headerLen == 2) return ((uint32_t)p[0] << 8) | (uint32_t)p[1];
    if (headerLen == 1) return (uint32_t)p[0];
    return 0;
}

// Convert length-prefixed AVCC/HVCC NAL units (plus optional parameter sets)
// into a contiguous Annex-B access unit inside `out` with at most one resize.
static inline bool rctl_annexb_pack(rctl_annexb_buf *out,
                                    const uint8_t *const *paramSets,
                                    const size_t *paramSizes,
                                    size_t paramCount,
                                    const uint8_t *avcc,
                                    size_t avccLen,
                                    int nalHeaderLen) {
    if (!out) return false;
    out->len = 0;
    if (nalHeaderLen != 4 && nalHeaderLen != 2 && nalHeaderLen != 1) return false;

    // Pass 1: compute exact output size so we allocate/grow at most once.
    size_t needed = 0;
    for (size_t i = 0; i < paramCount; ++i) {
        if (!paramSets || !paramSizes || !paramSets[i] || !paramSizes[i]) continue;
        if (paramSizes[i] > SIZE_MAX - 4 || needed > SIZE_MAX - (4 + paramSizes[i])) return false;
        needed += 4 + paramSizes[i];
    }
    if (avcc && avccLen > 0) {
        size_t off = 0;
        const size_t hlen = (size_t)nalHeaderLen;
        while (avccLen - off >= hlen) {
            uint32_t nalLen = rctl_read_nal_len(avcc + off, nalHeaderLen);
            off += hlen;
            if (nalLen == 0 || nalLen > avccLen - off) break;
            if ((size_t)nalLen > SIZE_MAX - 4 || needed > SIZE_MAX - (4 + (size_t)nalLen)) return false;
            needed += 4 + (size_t)nalLen;
            off += (size_t)nalLen;
        }
    }
    if (needed == 0) return true;
    if (!rctl_annexb_buf_reserve(out, needed)) return false;

    // Pass 2: tight contiguous copy with zero bounds/realloc branches.
    uint8_t *dst = out->data;
    for (size_t i = 0; i < paramCount; ++i) {
        if (!paramSets || !paramSizes || !paramSets[i] || !paramSizes[i]) continue;
        memcpy(dst, kRctlAnnexBStartCode, 4);
        dst += 4;
        memcpy(dst, paramSets[i], paramSizes[i]);
        dst += paramSizes[i];
    }
    if (avcc && avccLen > 0) {
        size_t off = 0;
        const size_t hlen = (size_t)nalHeaderLen;
        while (avccLen - off >= hlen) {
            uint32_t nalLen = rctl_read_nal_len(avcc + off, nalHeaderLen);
            off += hlen;
            if (nalLen == 0 || nalLen > avccLen - off) break;
            memcpy(dst, kRctlAnnexBStartCode, 4);
            dst += 4;
            memcpy(dst, avcc + off, nalLen);
            dst += nalLen;
            off += (size_t)nalLen;
        }
    }
    out->len = (size_t)(dst - out->data);
    return true;
}
