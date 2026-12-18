#pragma once
#include <cstdint>
#include <cstring>
#include <set>
#include <string>

namespace rctl {
// Monotonic milliseconds; all access is serialized by the SpringBoard owner.
class KeyboardLease {
public:
    static constexpr uint64_t durationMS = 1500;
    enum class Result { OK, Busy, Missing, Stale };
    std::string owner;
    std::set<uint16_t> keys;
    uint64_t keyMask[4] = {};
    uint64_t sequence = 0;
    uint64_t deadline = 0;

    bool expired(uint64_t now) const { return !owner.empty() && now >= deadline; }
    bool matches(const char *id, size_t len, uint64_t now) const {
        return id && len > 0 && owner.size() == len && memcmp(owner.data(), id, len) == 0 && !expired(now);
    }
    bool matches(const std::string &id, uint64_t now) const {
        return matches(id.data(), id.size(), now);
    }
    Result acquire(const std::string &id, uint64_t now) {
        if (id.empty()) return Result::Missing;
        if (!owner.empty()) return matches(id, now) ? Result::OK : Result::Busy;
        owner = id;
        sequence = 0;
        memset(keyMask, 0, sizeof(keyMask));
        deadline = now + durationMS;
        return Result::OK;
    }
    Result replace_mask(const char *id, size_t len, uint64_t seq, const uint64_t nextMask[4], uint64_t now) {
        if (!matches(id, len, now)) return Result::Missing;
        if (seq <= sequence) return Result::Stale;
        sequence = seq;
        if (nextMask) memcpy(keyMask, nextMask, sizeof(keyMask));
        deadline = now + durationMS;
        return Result::OK;
    }
    Result replace(const std::string &id, uint64_t seq, const std::set<uint16_t> &next, uint64_t now) {
        uint64_t mask[4] = {};
        for (uint16_t usage : next) {
            if (usage < 256) mask[usage >> 6] |= (1ULL << (usage & 63u));
        }
        Result r = replace_mask(id.data(), id.size(), seq, mask, now);
        if (r == Result::OK) keys = next;
        return r;
    }
    void clear() { owner.clear(); keys.clear(); memset(keyMask, 0, sizeof(keyMask)); sequence = deadline = 0; }
};
}
