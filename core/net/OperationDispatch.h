#pragma once
// Session-owned RPC machinery shared by the guest and native controller
// dispatchers: admission and drain, the per-second request window, single-use
// confirmation tokens and bounded reply serialization. Each dispatcher keeps its
// own operation table, authority checks and device adapter; only these
// lifecycle invariants are common, so a fix here applies to both.

#include <mach/mach_time.h>
// <streambuf> before nlohmann/json: the iOS SDK module map requires it.
#include <streambuf>
#include <nlohmann/json.hpp>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstdlib>
#include <mutex>
#include <string>

namespace rctl::ops {

// Sleep-inclusive device clock, the same base as the authorization lease.
inline double continuousSeconds() {
    static const mach_timebase_info_data_t base = [] { mach_timebase_info_data_t b; mach_timebase_info(&b); return b; }();
    return double(mach_continuous_time()) * base.numer / base.denom / 1e9;
}

inline bool constantTimeEqual(const std::string &a, const std::string &b) {
    if (a.size() != b.size() || a.empty()) return false;
    unsigned char diff = 0;
    for (size_t i = 0; i < a.size(); ++i) diff |= (unsigned char)(a[i] ^ b[i]);
    return diff == 0;
}

// Random version-4 UUID text: opaque handles and confirmation tokens.
inline std::string opaqueToken() {
    uint8_t b[16];
    arc4random_buf(b, sizeof(b));
    b[6] = (uint8_t)((b[6] & 0x0F) | 0x40);
    b[8] = (uint8_t)((b[8] & 0x3F) | 0x80);
    static const char kHex[] = "0123456789ABCDEF";
    char buf[36];
    int o = 0;
    for (int i = 0; i < 16; ++i) {
        if (i == 4 || i == 6 || i == 8 || i == 10) buf[o++] = '-';
        buf[o++] = kHex[b[i] >> 4];
        buf[o++] = kHex[b[i] & 0x0F];
    }
    return std::string(buf, sizeof(buf));
}

// Admission and drain for one session. A request is admitted before it is
// queued and released after its reply is produced, so `drain` proves that no
// admitted work can still touch the device. `ended` stops new admissions.
struct RequestGate {
    std::atomic<bool> ended{false};
    std::atomic<unsigned> pending{0};
    std::mutex drainMutex;
    std::condition_variable drained;

    bool admit(unsigned limit) {
        unsigned current = pending.load(std::memory_order_seq_cst);
        for (;;) {
            if (current >= limit) return false;
            if (pending.compare_exchange_weak(current, current + 1, std::memory_order_seq_cst, std::memory_order_seq_cst)) return true;
        }
    }
    void release() {
        { std::lock_guard<std::mutex> lock(drainMutex); pending.fetch_sub(1); }
        drained.notify_all();
    }
    // Waits for admitted work. A timeout leaves cleanup pending; callers must not
    // report retirement while this returns false.
    bool drain(std::chrono::milliseconds timeout) {
        std::unique_lock<std::mutex> lock(drainMutex);
        drained.wait_until(lock, std::chrono::steady_clock::now() + timeout, [&] { return pending.load() == 0; });
        return pending.load() == 0;
    }
};

// Containers a request may nest, the envelope object included. The nlohmann
// parser is iterative, but copying or serializing a value recurses once per
// level: a 48 KB body nested 24,000 deep overflows a 512 KiB dispatch worker
// stack. Bodies are scanned before they are parsed, so no deeper value exists.
inline constexpr unsigned maxNesting = 16;

// False when `text` nests objects or arrays deeper than `limit`. Brackets in
// strings do not count. Malformed text may pass; the parser rejects it, and a
// valid document passes only if it is within the limit.
inline bool nestingWithin(const char *text, size_t length, unsigned limit = maxNesting) {
    unsigned depth = 0;
    bool inString = false, escaped = false;
    for (size_t i = 0; i < length; ++i) {
        const char c = text[i];
        if (inString) {
            if (escaped) escaped = false;
            else if (c == '\\') escaped = true;
            else if (c == '"') inString = false;
        } else if (c == '"') {
            inString = true;
        } else if (c == '[' || c == '{') {
            if (++depth > limit) return false;
        } else if ((c == ']' || c == '}') && depth) {
            --depth;
        }
    }
    return true;
}

// Fixed one-second window. Rejected requests still count, so a flood cannot
// buy capacity by being refused.
struct RateWindow {
    double start = 0;
    unsigned count = 0;
    bool admit(double now, unsigned limit) {
        if (now - start > 1) { start = now; count = 0; }
        return ++count <= limit;
    }
};

// One outstanding confirmation per session, bound to the exact operation and
// canonical argument text. A failed attempt does not consume it; a successful
// one does, so a token can authorize one action at most.
struct ConfirmationSlot {
    std::string token, operation, arguments;
    double deadline = 0;

    std::string issue(const std::string &op, const std::string &canonicalArguments, double now, double lifetime) {
        token = opaqueToken();
        operation = op;
        arguments = canonicalArguments;
        deadline = now + lifetime;
        return token;
    }
    bool consume(const std::string &candidate, const std::string &op, const std::string &canonicalArguments, double now) {
        if (!constantTimeEqual(candidate, token) || op != operation || canonicalArguments != arguments || now >= deadline) return false;
        token.clear();
        arguments.clear();
        return true;
    }
    void clear() { token.clear(); operation.clear(); arguments.clear(); deadline = 0; }
};

// Serializes a reply without letting oversized or unencodable native metadata
// escape the channel limit. The caller still releases its admission.
inline std::string serializeReply(const nlohmann::json &reply, uint64_t id, size_t limit) {
    try {
        auto value = reply.dump();
        if (value.size() > limit) return nlohmann::json{{"id", id}, {"error", "response_too_large"}}.dump();
        return value;
    } catch (const nlohmann::json::exception &) {
        return nlohmann::json{{"id", id}, {"error", "response_unavailable"}}.dump();
    }
}

} // namespace rctl::ops
