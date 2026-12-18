#pragma once

// Lock-free bounded MPSC ring buffer for realtime mediaserverd playback audio capture.
// Ring enqueue itself performs zero heap allocations, zero mutex locks, and zero
// disk/socket I/O; each slot stores the complete 21-byte framed packet header
// directly ahead of 16-byte-aligned S16LE samples so the worker thread sends each
// frame in a single write() syscall with zero extra copies.

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <cstring>

namespace rctl {

struct AudioCaptureRing {
    static constexpr size_t kSlots = 64;
    static constexpr size_t kMask = kSlots - 1;
    static constexpr uint32_t kMaxFrames = 4096;
    static constexpr uint32_t kMaxChannels = 2;
    static constexpr size_t kFrameHeaderBytes = 5;   // [1B RCTL_MSG_AUDIO][4B BE payload len]
    static constexpr size_t kPcmHeaderBytes = 16;    // [8B BE pts][4B BE rate][1B ch][1B bps][2B BE frames]
    static constexpr size_t kPrefixBytes = kFrameHeaderBytes + kPcmHeaderBytes; // 21 bytes
    static constexpr size_t kMaxSampleBytes = kMaxFrames * kMaxChannels * sizeof(int16_t);

    struct alignas(64) Slot {
        std::atomic<uint64_t> seq{0};
        uint32_t totalBytes = 0;
        // 8 (seq) + 4 (totalBytes) + 15 (pad_) + 21 (prefix) = 48 => samples() is 16-byte aligned.
        uint8_t pad_[15];
        uint8_t wire[kPrefixBytes + kMaxSampleBytes];

        int16_t *samples() noexcept {
            return reinterpret_cast<int16_t *>(wire + kPrefixBytes);
        }
        const uint8_t *wireData() const noexcept { return wire; }
    };
    static_assert((offsetof(Slot, wire) + kPrefixBytes) % 16 == 0,
                  "AudioCaptureRing samples() must be 16-byte aligned for NEON stores");
#if defined(__BYTE_ORDER__) && defined(__ORDER_LITTLE_ENDIAN__)
    static_assert(__BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__,
                  "AudioCaptureRing relies on little-endian S16LE sample layout");
#endif

    alignas(64) std::atomic<uint64_t> enqueuePos{0};
    alignas(64) uint64_t dequeuePos = 0; // owned exclusively by single consumer thread
    alignas(64) std::atomic<uint64_t> dropped{0};
    alignas(64) std::atomic<uint64_t> ptsUs{0};
    alignas(64) Slot slots[kSlots];

    AudioCaptureRing() {
        for (size_t i = 0; i < kSlots; ++i) {
            slots[i].seq.store(i, std::memory_order_relaxed);
        }
    }

    static inline void write_header(Slot *slot, uint8_t msgType, uint64_t pts,
                                    uint32_t rate, uint8_t channels, uint16_t frames) noexcept {
        const uint32_t pcmBytes = static_cast<uint32_t>(frames) * channels * 2u;
        const uint32_t payloadLen = static_cast<uint32_t>(kPcmHeaderBytes) + pcmBytes;
        uint8_t *p = slot->wire;
        p[0] = msgType;
        p[1] = static_cast<uint8_t>(payloadLen >> 24);
        p[2] = static_cast<uint8_t>(payloadLen >> 16);
        p[3] = static_cast<uint8_t>(payloadLen >> 8);
        p[4] = static_cast<uint8_t>(payloadLen);
        uint8_t *h = p + kFrameHeaderBytes;
        h[0] = static_cast<uint8_t>(pts >> 56);
        h[1] = static_cast<uint8_t>(pts >> 48);
        h[2] = static_cast<uint8_t>(pts >> 40);
        h[3] = static_cast<uint8_t>(pts >> 32);
        h[4] = static_cast<uint8_t>(pts >> 24);
        h[5] = static_cast<uint8_t>(pts >> 16);
        h[6] = static_cast<uint8_t>(pts >> 8);
        h[7] = static_cast<uint8_t>(pts);
        h[8]  = static_cast<uint8_t>(rate >> 24);
        h[9]  = static_cast<uint8_t>(rate >> 16);
        h[10] = static_cast<uint8_t>(rate >> 8);
        h[11] = static_cast<uint8_t>(rate);
        h[12] = channels;
        h[13] = 2; // bytes per sample (S16LE)
        h[14] = static_cast<uint8_t>(frames >> 8);
        h[15] = static_cast<uint8_t>(frames);
        slot->totalBytes = static_cast<uint32_t>(kPrefixBytes) + pcmBytes;
    }

    // Lock-free producer claim: returns false immediately if ring is full.
    bool try_claim(Slot **outSlot, uint64_t *outPos) noexcept {
        uint64_t pos = enqueuePos.load(std::memory_order_relaxed);
        for (;;) {
            Slot &slot = slots[pos & kMask];
            uint64_t seq = slot.seq.load(std::memory_order_acquire);
            int64_t diff = static_cast<int64_t>(seq) - static_cast<int64_t>(pos);
            if (diff == 0) {
                if (enqueuePos.compare_exchange_weak(pos, pos + 1, std::memory_order_relaxed)) {
                    *outSlot = &slot;
                    *outPos = pos;
                    return true;
                }
            } else if (diff < 0) {
                dropped.fetch_add(1, std::memory_order_relaxed);
                return false;
            } else {
                pos = enqueuePos.load(std::memory_order_relaxed);
            }
        }
    }

    // Wait-free publish after filling slot->samples() and write_header().
    void publish(Slot *slot, uint64_t pos) noexcept {
        slot->seq.store(pos + 1, std::memory_order_release);
    }

    // Wait-free single-consumer dequeue.
    bool try_pop(Slot **outSlot, uint64_t *outPos) noexcept {
        const uint64_t pos = dequeuePos;
        Slot &slot = slots[pos & kMask];
        const uint64_t seq = slot.seq.load(std::memory_order_acquire);
        if (seq == pos + 1) {
            dequeuePos = pos + 1;
            *outSlot = &slot;
            *outPos = pos;
            return true;
        }
        return false;
    }

    // Wait-free single-consumer release after transmitting slot->wireData().
    void release(Slot *slot, uint64_t pos) noexcept {
        slot->seq.store(pos + kSlots, std::memory_order_release);
    }
};

} // namespace rctl
