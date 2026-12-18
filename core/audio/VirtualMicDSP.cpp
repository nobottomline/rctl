#include "audio/VirtualMicDSP.h"

#include <cmath>

namespace {

inline bool prepare_window(size_t capacity, uint64_t write, uint64_t &read,
                           double sourceRate, double targetRate, uint32_t outputFrames,
                           uint64_t maxBacklog, uint64_t targetBacklog,
                           double &fraction, uint64_t &expectedRead, bool &synchronized,
                           double &ratioOut, uint64_t *newRead) {
    if (capacity < 2 || write < read || !outputFrames || !newRead ||
        !std::isfinite(sourceRate) || !std::isfinite(targetRate) ||
        !(sourceRate > 0.0) || !(targetRate > 0.0)) {
        return false;
    }

    if (synchronized && read != expectedRead) fraction = 0.0;
    uint64_t available = write - read;
    if (available > capacity) {
        read = write - capacity;
        available = capacity;
        fraction = 0.0;
    }
    if (maxBacklog && available > maxBacklog) {
        uint64_t retained = targetBacklog < available ? targetBacklog : available;
        read = write - retained;
        available = retained;
        fraction = 0.0;
    }

    const double ratio = sourceRate / targetRate;
    const double lastSource = fraction + static_cast<double>(outputFrames - 1) * ratio;
    const double lastFloor = std::floor(lastSource);
    if (!std::isfinite(lastSource) || lastSource < 0.0 ||
        lastFloor >= static_cast<double>(available) ||
        lastFloor >= static_cast<double>(1ULL << 62)) {
        expectedRead = read;
        synchronized = true;
        *newRead = read;
        return false;
    }
    const uint64_t needed = static_cast<uint64_t>(lastFloor) + 2;
    if (available < needed) {
        expectedRead = read;
        synchronized = true;
        *newRead = read;
        return false;
    }
    ratioOut = ratio;
    return true;
}

inline void finish_window(uint64_t read, double ratio, uint32_t outputFrames,
                          double &fraction, uint64_t &expectedRead, bool &synchronized,
                          uint64_t *newRead) {
    if (ratio == 1.0 && fraction == 0.0) {
        *newRead = read + outputFrames;
    } else {
        double consumed = fraction + static_cast<double>(outputFrames) * ratio;
        uint64_t whole = static_cast<uint64_t>(consumed);
        fraction = consumed - static_cast<double>(whole);
        *newRead = read + whole;
    }
    expectedRead = *newRead;
    synchronized = true;
}

} // namespace

bool RCTLVirtualMicResampler::renderBlock(const std::atomic<int16_t> *ring, size_t capacity,
                                          uint64_t write, uint64_t read,
                                          double sourceRate, double targetRate, uint32_t outputFrames,
                                          uint64_t maxBacklog, uint64_t targetBacklog,
                                          int16_t *output, uint64_t *newRead) {
    if (!ring || !output) return false;
    double ratio = 0.0;
    if (!prepare_window(capacity, write, read, sourceRate, targetRate, outputFrames,
                        maxBacklog, targetBacklog, fraction_, expectedRead_, synchronized_,
                        ratio, newRead)) {
        return false;
    }

    const bool pow2 = (capacity & (capacity - 1)) == 0;
    const size_t mask = capacity - 1;
    size_t idx = pow2 ? static_cast<size_t>(read & mask) : static_cast<size_t>(read % capacity);

    // 1:1 fast path (48 kHz -> 48 kHz, the default iOS RemoteIO rate):
    // zero floating-point math, zero divisions, linear wrap-free loads.
    if (ratio == 1.0 && fraction_ == 0.0) {
        uint32_t remaining = outputFrames;
        int16_t *dst = output;
        while (remaining > 0) {
            size_t chunk = capacity - idx;
            if (chunk > remaining) chunk = remaining;
            const std::atomic<int16_t> *src = ring + idx;
            for (size_t i = 0; i < chunk; ++i) {
                dst[i] = src[i].load(std::memory_order_relaxed);
            }
            dst += chunk;
            remaining -= static_cast<uint32_t>(chunk);
            idx += chunk;
            if (idx == capacity) idx = 0;
        }
        finish_window(read, ratio, outputFrames, fraction_, expectedRead_, synchronized_, newRead);
        return true;
    }

    if (pow2) {
        const double frac0 = fraction_;
        for (uint32_t frame = 0; frame < outputFrames; ++frame) {
            double source = frac0 + static_cast<double>(frame) * ratio;
            uint64_t base = static_cast<uint64_t>(source);
            double part = source - static_cast<double>(base);
            size_t i0 = (idx + static_cast<size_t>(base)) & mask;
            size_t i1 = (i0 + 1) & mask;
            int16_t a = ring[i0].load(std::memory_order_relaxed);
            int16_t b = ring[i1].load(std::memory_order_relaxed);
            output[frame] = static_cast<int16_t>(static_cast<double>(a) +
                                                 (static_cast<double>(b) - a) * part);
        }
    } else {
        const double frac0 = fraction_;
        uint64_t prevBase = 0;
        size_t i0 = idx;
        for (uint32_t frame = 0; frame < outputFrames; ++frame) {
            double source = frac0 + static_cast<double>(frame) * ratio;
            uint64_t base = static_cast<uint64_t>(source);
            double part = source - static_cast<double>(base);
            uint64_t step = base - prevBase;
            prevBase = base;
            if (step < capacity) {
                i0 += static_cast<size_t>(step);
                if (i0 >= capacity) i0 -= capacity;
            } else {
                i0 = static_cast<size_t>((read + base) % capacity);
            }
            size_t i1 = i0 + 1;
            if (i1 == capacity) i1 = 0;
            int16_t a = ring[i0].load(std::memory_order_relaxed);
            int16_t b = ring[i1].load(std::memory_order_relaxed);
            output[frame] = static_cast<int16_t>(static_cast<double>(a) +
                                                 (static_cast<double>(b) - a) * part);
        }
    }

    finish_window(read, ratio, outputFrames, fraction_, expectedRead_, synchronized_, newRead);
    return true;
}

bool RCTLVirtualMicResampler::render(const std::atomic<int16_t> *ring, size_t capacity,
                                     uint64_t write, uint64_t read,
                                     double sourceRate, double targetRate, uint32_t outputFrames,
                                     uint64_t maxBacklog, uint64_t targetBacklog,
                                     rctl_virtual_mic_sink sink, void *context, uint64_t *newRead) {
    if (!ring || !sink) return false;
    double ratio = 0.0;
    if (!prepare_window(capacity, write, read, sourceRate, targetRate, outputFrames,
                        maxBacklog, targetBacklog, fraction_, expectedRead_, synchronized_,
                        ratio, newRead)) {
        return false;
    }

    const bool pow2 = (capacity & (capacity - 1)) == 0;
    const size_t mask = capacity - 1;
    size_t idx = pow2 ? static_cast<size_t>(read & mask) : static_cast<size_t>(read % capacity);

    if (ratio == 1.0 && fraction_ == 0.0) {
        uint32_t frame = 0;
        while (frame < outputFrames) {
            size_t chunk = capacity - idx;
            uint32_t rem = outputFrames - frame;
            if (chunk > rem) chunk = rem;
            const std::atomic<int16_t> *src = ring + idx;
            for (size_t i = 0; i < chunk; ++i) {
                sink(context, frame + static_cast<uint32_t>(i), src[i].load(std::memory_order_relaxed));
            }
            frame += static_cast<uint32_t>(chunk);
            idx += chunk;
            if (idx == capacity) idx = 0;
        }
        finish_window(read, ratio, outputFrames, fraction_, expectedRead_, synchronized_, newRead);
        return true;
    }

    if (pow2) {
        const double frac0 = fraction_;
        for (uint32_t frame = 0; frame < outputFrames; ++frame) {
            double source = frac0 + static_cast<double>(frame) * ratio;
            uint64_t base = static_cast<uint64_t>(source);
            double part = source - static_cast<double>(base);
            size_t i0 = (idx + static_cast<size_t>(base)) & mask;
            size_t i1 = (i0 + 1) & mask;
            int16_t a = ring[i0].load(std::memory_order_relaxed);
            int16_t b = ring[i1].load(std::memory_order_relaxed);
            int16_t sample = static_cast<int16_t>(static_cast<double>(a) +
                                                  (static_cast<double>(b) - a) * part);
            sink(context, frame, sample);
        }
    } else {
        const double frac0 = fraction_;
        uint64_t prevBase = 0;
        size_t i0 = idx;
        for (uint32_t frame = 0; frame < outputFrames; ++frame) {
            double source = frac0 + static_cast<double>(frame) * ratio;
            uint64_t base = static_cast<uint64_t>(source);
            double part = source - static_cast<double>(base);
            uint64_t step = base - prevBase;
            prevBase = base;
            if (step < capacity) {
                i0 += static_cast<size_t>(step);
                if (i0 >= capacity) i0 -= capacity;
            } else {
                i0 = static_cast<size_t>((read + base) % capacity);
            }
            size_t i1 = i0 + 1;
            if (i1 == capacity) i1 = 0;
            int16_t a = ring[i0].load(std::memory_order_relaxed);
            int16_t b = ring[i1].load(std::memory_order_relaxed);
            int16_t sample = static_cast<int16_t>(static_cast<double>(a) +
                                                  (static_cast<double>(b) - a) * part);
            sink(context, frame, sample);
        }
    }

    finish_window(read, ratio, outputFrames, fraction_, expectedRead_, synchronized_, newRead);
    return true;
}

void RCTLVirtualMicResampler::reset() {
    fraction_ = 0.0;
    expectedRead_ = 0;
    synchronized_ = false;
}
