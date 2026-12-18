#include "net/MpegTsRecorder.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include <algorithm>
#include <vector>

static const uint16_t kPmtPid = 0x100;
static const uint16_t kVideoPid = 0x101;
static const size_t kTsPacketSize = 188;

struct rctl_ts_recorder {
    int fd = -1;
    uint8_t pat_cc = 0;
    uint8_t pmt_cc = 0;
    uint8_t video_cc = 0;
    uint64_t first_pts_us = 0;
    uint64_t last_pts_90k = 0;
    uint64_t bytes = 0;
    bool started = false;
    std::vector<uint8_t> out_buf;
};

static uint32_t mpeg_crc32(const uint8_t *data, size_t length) {
    uint32_t crc = 0xffffffffU;
    for (size_t i = 0; i < length; i++) {
        crc ^= (uint32_t)data[i] << 24;
        for (int bit = 0; bit < 8; bit++)
            crc = (crc & 0x80000000U) ? (crc << 1) ^ 0x04c11db7U : crc << 1;
    }
    return crc;
}

struct PsiTemplates {
    uint8_t pat_packet[kTsPacketSize];
    uint8_t pmt_packet[kTsPacketSize];

    PsiTemplates() {
        uint8_t pat[16] = {
            0x00, 0xb0, 0x0d, 0x00, 0x01, 0xc1, 0x00, 0x00,
            0x00, 0x01, (uint8_t)(0xe0 | (kPmtPid >> 8)), (uint8_t)kPmtPid,
            0, 0, 0, 0
        };
        uint32_t pat_crc = mpeg_crc32(pat, 12);
        pat[12] = (uint8_t)(pat_crc >> 24);
        pat[13] = (uint8_t)(pat_crc >> 16);
        pat[14] = (uint8_t)(pat_crc >> 8);
        pat[15] = (uint8_t)pat_crc;

        memset(pat_packet, 0xff, sizeof(pat_packet));
        pat_packet[0] = 0x47;
        pat_packet[1] = 0x40;
        pat_packet[2] = 0x00;
        pat_packet[3] = 0x10;
        pat_packet[4] = 0x00;
        memcpy(pat_packet + 5, pat, sizeof(pat));

        uint8_t pmt[21] = {
            0x02, 0xb0, 0x12, 0x00, 0x01, 0xc1, 0x00, 0x00,
            (uint8_t)(0xe0 | (kVideoPid >> 8)), (uint8_t)kVideoPid,
            0xf0, 0x00,
            0x1b, (uint8_t)(0xe0 | (kVideoPid >> 8)), (uint8_t)kVideoPid, 0xf0, 0x00,
            0, 0, 0, 0
        };
        uint32_t pmt_crc = mpeg_crc32(pmt, 17);
        pmt[17] = (uint8_t)(pmt_crc >> 24);
        pmt[18] = (uint8_t)(pmt_crc >> 16);
        pmt[19] = (uint8_t)(pmt_crc >> 8);
        pmt[20] = (uint8_t)pmt_crc;

        memset(pmt_packet, 0xff, sizeof(pmt_packet));
        pmt_packet[0] = 0x47;
        pmt_packet[1] = 0x40 | (uint8_t)(kPmtPid >> 8);
        pmt_packet[2] = (uint8_t)kPmtPid;
        pmt_packet[3] = 0x10;
        pmt_packet[4] = 0x00;
        memcpy(pmt_packet + 5, pmt, sizeof(pmt));
    }
};

static const PsiTemplates &psi_templates() {
    static const PsiTemplates templates;
    return templates;
}

static void append_tables(rctl_ts_recorder *recorder, uint8_t *dst) {
    const PsiTemplates &tpl = psi_templates();
    memcpy(dst, tpl.pat_packet, kTsPacketSize);
    dst[3] = 0x10 | (recorder->pat_cc++ & 0x0f);
    memcpy(dst + kTsPacketSize, tpl.pmt_packet, kTsPacketSize);
    dst[kTsPacketSize + 3] = 0x10 | (recorder->pmt_cc++ & 0x0f);
}

static bool flush_buffer(rctl_ts_recorder *recorder, const uint8_t *data, size_t len) {
    if (!recorder || recorder->fd < 0) return false;
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(recorder->fd, data + off, len - off);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        off += (size_t)n;
        recorder->bytes += (uint64_t)n;
    }
    return true;
}

static void encode_pts(uint8_t out[5], uint64_t pts) {
    pts &= ((1ULL << 33) - 1);
    out[0] = (uint8_t)(0x20 | (((pts >> 30) & 7) << 1) | 1);
    out[1] = (uint8_t)(pts >> 22);
    out[2] = (uint8_t)((((pts >> 15) & 0x7f) << 1) | 1);
    out[3] = (uint8_t)(pts >> 7);
    out[4] = (uint8_t)(((pts & 0x7f) << 1) | 1);
}

static void encode_pcr(uint8_t out[6], uint64_t base) {
    base &= ((1ULL << 33) - 1);
    out[0] = (uint8_t)(base >> 25);
    out[1] = (uint8_t)(base >> 17);
    out[2] = (uint8_t)(base >> 9);
    out[3] = (uint8_t)(base >> 1);
    out[4] = (uint8_t)(((base & 1) << 7) | 0x7e);
    out[5] = 0;
}

static bool write_frame_packets(rctl_ts_recorder *recorder, const uint8_t *payload,
                                size_t payload_length, bool keyframe, uint64_t pts_90k) {
    // VideoToolbox's Annex-B output has no access-unit delimiters. Add one so
    // standards-compliant TS consumers can recover frame boundaries and the
    // durable recording can be losslessly transmuxed to MP4 in the browser.
    uint8_t prefix[20] = {
        0x00, 0x00, 0x01, 0xe0, 0x00, 0x00, 0x80, 0x80, 0x05,
        0, 0, 0, 0, 0,
        0x00, 0x00, 0x00, 0x01, 0x09, 0xf0
    };
    encode_pts(prefix + 9, pts_90k);

    const size_t total_pes = sizeof(prefix) + payload_length;
    const size_t first_payload = std::min<size_t>(total_pes, 176);
    const size_t tail_bytes = total_pes - first_payload;
    const size_t video_packets = 1 + (tail_bytes + 183) / 184;
    const size_t table_packets = keyframe ? 2 : 0;
    const size_t total_bytes = (table_packets + video_packets) * kTsPacketSize;

    recorder->out_buf.resize(total_bytes);
    uint8_t *dst = recorder->out_buf.data();

    if (keyframe) {
        append_tables(recorder, dst);
        dst += 2 * kTsPacketSize;
    }

    // Packet 0: PUSI + PCR + optional RAI (keyframe), consumes all 20 prefix bytes
    // (since payload_length >= 1 => total_pes >= 21, and first_payload >= 21).
    {
        const size_t adaptation_total = 184 - first_payload; // >= 8
        dst[0] = 0x47;
        dst[1] = 0x40 | (uint8_t)(kVideoPid >> 8);
        dst[2] = (uint8_t)kVideoPid;
        dst[3] = 0x30 | (recorder->video_cc++ & 0x0f);
        dst[4] = (uint8_t)(adaptation_total - 1);
        dst[5] = (uint8_t)(0x10 | (keyframe ? 0x40 : 0));
        encode_pcr(dst + 6, pts_90k);
        if (adaptation_total > 8) memset(dst + 12, 0xff, adaptation_total - 8);
        uint8_t *pout = dst + 4 + adaptation_total;
        memcpy(pout, prefix, sizeof(prefix));
        const size_t from_payload = first_payload - sizeof(prefix);
        if (from_payload) memcpy(pout + sizeof(prefix), payload, from_payload);
        dst += kTsPacketSize;
    }

    size_t offset = first_payload - sizeof(prefix);
    size_t remaining = payload_length - offset;
    const uint8_t pid_hi = (uint8_t)(kVideoPid >> 8);
    const uint8_t pid_lo = (uint8_t)kVideoPid;
    uint8_t cc = recorder->video_cc;

    // Fast path: full 184-byte payload packets with zero adaptation stuffing.
    while (remaining >= 184) {
        dst[0] = 0x47;
        dst[1] = pid_hi;
        dst[2] = pid_lo;
        dst[3] = 0x10 | (cc++ & 0x0f);
        memcpy(dst + 4, payload + offset, 184);
        dst += kTsPacketSize;
        offset += 184;
        remaining -= 184;
    }

    // Final partial packet (if any) with adaptation stuffing.
    if (remaining > 0) {
        const size_t adaptation_total = 184 - remaining;
        dst[0] = 0x47;
        dst[1] = pid_hi;
        dst[2] = pid_lo;
        dst[3] = 0x30 | (cc++ & 0x0f);
        dst[4] = (uint8_t)(adaptation_total - 1);
        if (adaptation_total > 1) {
            dst[5] = 0;
            if (adaptation_total > 2) memset(dst + 6, 0xff, adaptation_total - 2);
        }
        memcpy(dst + 4 + adaptation_total, payload + offset, remaining);
    }
    recorder->video_cc = cc;

    return flush_buffer(recorder, recorder->out_buf.data(), total_bytes);
}

rctl_ts_recorder *rctl_ts_recorder_open(const char *path) {
    if (!path || !path[0]) return nullptr;
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (fd < 0) return nullptr;
    rctl_ts_recorder *recorder = new rctl_ts_recorder();
    recorder->fd = fd;
    recorder->out_buf.reserve(128 * 1024);
    uint8_t tables[2 * kTsPacketSize];
    append_tables(recorder, tables);
    if (!flush_buffer(recorder, tables, sizeof(tables))) {
        rctl_ts_recorder_close(recorder);
        return nullptr;
    }
    return recorder;
}

bool rctl_ts_recorder_write(rctl_ts_recorder *recorder, const uint8_t *annex_b,
                            size_t length, bool keyframe, uint64_t pts_us) {
    if (!recorder || !annex_b || !length) return false;
    // A standalone recording must begin with SPS/PPS + IDR. Ignore the tail of
    // the current GOP while the app-side encoder handles our keyframe request.
    if (!recorder->started && !keyframe) return true;
    recorder->started = true;
    if (!recorder->first_pts_us) recorder->first_pts_us = pts_us ? pts_us : 1;
    uint64_t relative_us = pts_us >= recorder->first_pts_us ? pts_us - recorder->first_pts_us : 0;
    uint64_t pts_90k = (relative_us / 1000ULL) * 90ULL + ((relative_us % 1000ULL) * 90ULL) / 1000ULL;
    if (pts_90k <= recorder->last_pts_90k && recorder->last_pts_90k)
        pts_90k = recorder->last_pts_90k + 1;
    recorder->last_pts_90k = pts_90k;
    return write_frame_packets(recorder, annex_b, length, keyframe, pts_90k);
}

void rctl_ts_recorder_close(rctl_ts_recorder *recorder) {
    if (!recorder) return;
    if (recorder->fd >= 0) {
        close(recorder->fd);
        recorder->fd = -1;
    }
    delete recorder;
}

uint64_t rctl_ts_recorder_bytes(const rctl_ts_recorder *recorder) {
    return recorder ? recorder->bytes : 0;
}

uint64_t rctl_ts_recorder_duration_ms(const rctl_ts_recorder *recorder) {
    return recorder ? recorder->last_pts_90k / 90ULL : 0;
}
