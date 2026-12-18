#pragma once

#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <stdlib.h>
#include <xlocale.h>

namespace rctl {

enum class FastJsonStatus {
    OK,
    Invalid,   // Syntactically invalid JSON or wrong top-level type
    Fallback,  // Valid/complex syntax (escapes, nested unknown values, duplicate keys) -> use NSJSONSerialization
};

inline bool is_lower_hex_32(const char *s, size_t len) noexcept {
    if (!s || len != 32) return false;
    for (size_t i = 0; i < 32; ++i) {
        unsigned char c = static_cast<unsigned char>(s[i]);
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) return false;
    }
    return true;
}

namespace detail {

struct Cursor {
    const char *p;
    const char *end;

    void skip_ws() noexcept {
        while (p < end) {
            unsigned char c = static_cast<unsigned char>(*p);
            if (c == ' ' || c == '\t' || c == '\r' || c == '\n') ++p;
            else break;
        }
    }

    // Parse a plain unescaped ASCII JSON string. Returns Fallback on '\' or non-ASCII.
    FastJsonStatus read_plain_string(const char **outPtr, size_t *outLen) noexcept {
        skip_ws();
        if (p >= end || *p != '"') return FastJsonStatus::Invalid;
        ++p;
        const char *start = p;
        while (p < end) {
            unsigned char c = static_cast<unsigned char>(*p);
            if (c == '"') {
                *outPtr = start;
                *outLen = static_cast<size_t>(p - start);
                ++p;
                return FastJsonStatus::OK;
            }
            if (c == '\\' || c >= 0x80) return FastJsonStatus::Fallback;
            if (c < 0x20) return FastJsonStatus::Invalid; // RFC 8259 forbids unescaped control chars
            ++p;
        }
        return FastJsonStatus::Invalid;
    }

    // Parse a JSON number strictly per RFC 8259.
    // Falls back on overflow (non-finite) so NSJSONSerialization decides exact error.
    FastJsonStatus read_number(double *out) noexcept {
        skip_ws();
        if (p >= end) return FastJsonStatus::Invalid;
        const char *start = p;
        if (*p == '-') {
            ++p;
            if (p >= end) return FastJsonStatus::Invalid;
        }
        if (*p == '0') {
            ++p;
            if (p < end && *p >= '0' && *p <= '9') return FastJsonStatus::Invalid; // no leading zeros
        } else if (*p >= '1' && *p <= '9') {
            ++p;
            while (p < end && *p >= '0' && *p <= '9') ++p;
        } else {
            return FastJsonStatus::Invalid;
        }
        bool isFloat = false;
        if (p < end && *p == '.') {
            isFloat = true;
            ++p;
            if (p >= end || *p < '0' || *p > '9') return FastJsonStatus::Invalid;
            while (p < end && *p >= '0' && *p <= '9') ++p;
        }
        if (p < end && (*p == 'e' || *p == 'E')) {
            isFloat = true;
            ++p;
            if (p < end && (*p == '+' || *p == '-')) ++p;
            if (p >= end || *p < '0' || *p > '9') return FastJsonStatus::Invalid;
            while (p < end && *p >= '0' && *p <= '9') ++p;
        }
        size_t len = static_cast<size_t>(p - start);
        // Fast integer path for common small integers (sequences, buttons, usages, coords)
        if (!isFloat && len <= 12) {
            bool neg = (start[0] == '-');
            int64_t val = 0;
            for (size_t i = neg ? 1 : 0; i < len; ++i) {
                val = val * 10 + (start[i] - '0');
            }
            *out = static_cast<double>(neg ? -val : val);
            return FastJsonStatus::OK;
        }
        if (len >= 64) return FastJsonStatus::Fallback;
        char buf[64];
        memcpy(buf, start, len);
        buf[len] = '\0';
        char *ep = nullptr;
        // Darwin xlocale convenience API: NULL locale_t uses the C locale so
        // '.' decimal points never fail under comma-decimal LC_NUMERIC locales.
        double d = strtod_l(buf, &ep, NULL);
        if (ep != buf + len) return FastJsonStatus::Invalid;
        if (!std::isfinite(d)) return FastJsonStatus::Fallback;
        *out = d;
        return FastJsonStatus::OK;
    }

    // Skip any simple scalar JSON value (string without escapes, number, true, false, null).
    // Returns Fallback on nested objects/arrays or escaped strings.
    FastJsonStatus skip_simple_value() noexcept {
        skip_ws();
        if (p >= end) return FastJsonStatus::Invalid;
        char c = *p;
        if (c == '"') {
            const char *s = nullptr; size_t n = 0;
            return read_plain_string(&s, &n);
        }
        if (c == '-' || (c >= '0' && c <= '9')) {
            double d = 0;
            return read_number(&d);
        }
        if (c == 't' && end - p >= 4 && memcmp(p, "true", 4) == 0) { p += 4; return FastJsonStatus::OK; }
        if (c == 'f' && end - p >= 5 && memcmp(p, "false", 5) == 0) { p += 5; return FastJsonStatus::OK; }
        if (c == 'n' && end - p >= 4 && memcmp(p, "null", 4) == 0) { p += 4; return FastJsonStatus::OK; }
        if (c == '{' || c == '[') return FastJsonStatus::Fallback;
        return FastJsonStatus::Invalid;
    }
};

} // namespace detail

struct FastPointerRequest {
    enum Action { Unknown = 0, Acquire, Release, Move, State };
    bool hasAction = false, validActionStr = false;
    Action action = Unknown;
    bool hasOwner = false, validOwner = false;
    char owner[33] = {};
    bool hasSeq = false, validSeq = false;
    uint64_t sequence = 0;
    bool hasButtons = false, validButtons = false;
    uint32_t buttons = 0;
    bool hasDx = false, validDx = false;
    double dx = 0;
    bool hasDy = false, validDy = false;
    double dy = 0;
    bool hasWheel = false, validWheel = false;
    double wheel = 0;
};

inline FastJsonStatus parse_fast_pointer_request(const uint8_t *bytes, size_t length,
                                                 FastPointerRequest *out) noexcept {
    if (!bytes || !length || length > 1024 || !out) return FastJsonStatus::Invalid;
    detail::Cursor cur{reinterpret_cast<const char *>(bytes), reinterpret_cast<const char *>(bytes) + length};
    cur.skip_ws();
    if (cur.p >= cur.end || *cur.p != '{') return FastJsonStatus::Invalid;
    ++cur.p;
    cur.skip_ws();
    if (cur.p < cur.end && *cur.p == '}') {
        ++cur.p;
        cur.skip_ws();
        return cur.p == cur.end ? FastJsonStatus::OK : FastJsonStatus::Invalid;
    }

    auto readFieldNumber = [&](bool &seen, bool &valid, double &val, double lo, double hi, bool integral) -> FastJsonStatus {
        if (seen) return FastJsonStatus::Fallback; // duplicate key
        seen = true;
        cur.skip_ws();
        if (cur.p >= cur.end) return FastJsonStatus::Invalid;
        char c = *cur.p;
        if (c == '-' || (c >= '0' && c <= '9')) {
            double d = 0;
            FastJsonStatus st = cur.read_number(&d);
            if (st != FastJsonStatus::OK) return st;
            if (std::isfinite(d) && d >= lo && d <= hi && (!integral || trunc(d) == d)) {
                valid = true;
                val = d;
            } else {
                valid = false;
            }
            return FastJsonStatus::OK;
        }
        // Valid JSON non-number (bool/null/string) -> field invalid, keep validating JSON syntax
        valid = false;
        return cur.skip_simple_value();
    };

    for (;;) {
        const char *key = nullptr;
        size_t keyLen = 0;
        FastJsonStatus ks = cur.read_plain_string(&key, &keyLen);
        if (ks != FastJsonStatus::OK) return ks;
        cur.skip_ws();
        if (cur.p >= cur.end || *cur.p != ':') return FastJsonStatus::Invalid;
        ++cur.p;
        cur.skip_ws();

        FastJsonStatus vs = FastJsonStatus::OK;
        if (keyLen == 6 && memcmp(key, "action", 6) == 0) {
            if (out->hasAction) return FastJsonStatus::Fallback;
            out->hasAction = true;
            if (cur.p < cur.end && *cur.p == '"') {
                const char *v = nullptr; size_t vl = 0;
                vs = cur.read_plain_string(&v, &vl);
                if (vs != FastJsonStatus::OK) return vs;
                if (vl <= 16) {
                    out->validActionStr = true;
                    if (vl == 4 && memcmp(v, "move", 4) == 0) out->action = FastPointerRequest::Move;
                    else if (vl == 5 && memcmp(v, "state", 5) == 0) out->action = FastPointerRequest::State;
                    else if (vl == 7 && memcmp(v, "acquire", 7) == 0) out->action = FastPointerRequest::Acquire;
                    else if (vl == 7 && memcmp(v, "release", 7) == 0) out->action = FastPointerRequest::Release;
                    else out->action = FastPointerRequest::Unknown;
                }
            } else {
                vs = cur.skip_simple_value();
                if (vs != FastJsonStatus::OK) return vs;
            }
        } else if (keyLen == 5 && memcmp(key, "owner", 5) == 0) {
            if (out->hasOwner) return FastJsonStatus::Fallback;
            out->hasOwner = true;
            if (cur.p < cur.end && *cur.p == '"') {
                const char *v = nullptr; size_t vl = 0;
                vs = cur.read_plain_string(&v, &vl);
                if (vs != FastJsonStatus::OK) return vs;
                if (is_lower_hex_32(v, vl)) {
                    memcpy(out->owner, v, 32);
                    out->owner[32] = '\0';
                    out->validOwner = true;
                }
            } else {
                vs = cur.skip_simple_value();
                if (vs != FastJsonStatus::OK) return vs;
            }
        } else if (keyLen == 8 && memcmp(key, "sequence", 8) == 0) {
            double d = 0;
            vs = readFieldNumber(out->hasSeq, out->validSeq, d, 1.0, static_cast<double>(UINT32_MAX), true);
            if (vs != FastJsonStatus::OK) return vs;
            if (out->validSeq) out->sequence = static_cast<uint64_t>(d);
        } else if (keyLen == 7 && memcmp(key, "buttons", 7) == 0) {
            double d = 0;
            vs = readFieldNumber(out->hasButtons, out->validButtons, d, 0.0, 31.0, true);
            if (vs != FastJsonStatus::OK) return vs;
            if (out->validButtons) out->buttons = static_cast<uint32_t>(d);
        } else if (keyLen == 2 && key[0] == 'd' && key[1] == 'x') {
            vs = readFieldNumber(out->hasDx, out->validDx, out->dx, -2048.0, 2048.0, false);
            if (vs != FastJsonStatus::OK) return vs;
        } else if (keyLen == 2 && key[0] == 'd' && key[1] == 'y') {
            vs = readFieldNumber(out->hasDy, out->validDy, out->dy, -2048.0, 2048.0, false);
            if (vs != FastJsonStatus::OK) return vs;
        } else if (keyLen == 5 && memcmp(key, "wheel", 5) == 0) {
            vs = readFieldNumber(out->hasWheel, out->validWheel, out->wheel, -120.0, 120.0, false);
            if (vs != FastJsonStatus::OK) return vs;
        } else {
            vs = cur.skip_simple_value();
            if (vs != FastJsonStatus::OK) return vs;
        }

        cur.skip_ws();
        if (cur.p >= cur.end) return FastJsonStatus::Invalid;
        if (*cur.p == ',') {
            ++cur.p;
            continue;
        }
        if (*cur.p == '}') {
            ++cur.p;
            cur.skip_ws();
            return cur.p == cur.end ? FastJsonStatus::OK : FastJsonStatus::Invalid;
        }
        return FastJsonStatus::Invalid;
    }
}

struct FastKeyboardRequest {
    enum Action { Unknown = 0, Acquire, Release, State };
    enum KeysError { KeysOK = 0, KeysInvalidState, KeysInvalidUsage, KeysDuplicateUsage };
    bool hasAction = false, validActionStr = false;
    Action action = Unknown;
    bool hasOwner = false, validOwner = false;
    char owner[33] = {};
    bool hasSeq = false, validSeq = false;
    uint64_t sequence = 0;
    bool hasKeys = false;
    KeysError keysError = KeysInvalidState;
    uint64_t keyMask[4] = {};
    uint8_t keyCount = 0;
};

inline FastJsonStatus parse_fast_keyboard_request(const uint8_t *bytes, size_t length,
                                                  FastKeyboardRequest *out) noexcept {
    if (!bytes || !length || length > 2048 || !out) return FastJsonStatus::Invalid;
    detail::Cursor cur{reinterpret_cast<const char *>(bytes), reinterpret_cast<const char *>(bytes) + length};
    cur.skip_ws();
    if (cur.p >= cur.end || *cur.p != '{') return FastJsonStatus::Invalid;
    ++cur.p;
    cur.skip_ws();
    if (cur.p < cur.end && *cur.p == '}') {
        ++cur.p;
        cur.skip_ws();
        return cur.p == cur.end ? FastJsonStatus::OK : FastJsonStatus::Invalid;
    }

    for (;;) {
        const char *key = nullptr;
        size_t keyLen = 0;
        FastJsonStatus ks = cur.read_plain_string(&key, &keyLen);
        if (ks != FastJsonStatus::OK) return ks;
        cur.skip_ws();
        if (cur.p >= cur.end || *cur.p != ':') return FastJsonStatus::Invalid;
        ++cur.p;
        cur.skip_ws();

        FastJsonStatus vs = FastJsonStatus::OK;
        if (keyLen == 6 && memcmp(key, "action", 6) == 0) {
            if (out->hasAction) return FastJsonStatus::Fallback;
            out->hasAction = true;
            if (cur.p < cur.end && *cur.p == '"') {
                const char *v = nullptr; size_t vl = 0;
                vs = cur.read_plain_string(&v, &vl);
                if (vs != FastJsonStatus::OK) return vs;
                if (vl <= 16) {
                    out->validActionStr = true;
                    if (vl == 5 && memcmp(v, "state", 5) == 0) out->action = FastKeyboardRequest::State;
                    else if (vl == 7 && memcmp(v, "acquire", 7) == 0) out->action = FastKeyboardRequest::Acquire;
                    else if (vl == 7 && memcmp(v, "release", 7) == 0) out->action = FastKeyboardRequest::Release;
                    else out->action = FastKeyboardRequest::Unknown;
                }
            } else {
                vs = cur.skip_simple_value();
                if (vs != FastJsonStatus::OK) return vs;
            }
        } else if (keyLen == 5 && memcmp(key, "owner", 5) == 0) {
            if (out->hasOwner) return FastJsonStatus::Fallback;
            out->hasOwner = true;
            if (cur.p < cur.end && *cur.p == '"') {
                const char *v = nullptr; size_t vl = 0;
                vs = cur.read_plain_string(&v, &vl);
                if (vs != FastJsonStatus::OK) return vs;
                if (is_lower_hex_32(v, vl)) {
                    memcpy(out->owner, v, 32);
                    out->owner[32] = '\0';
                    out->validOwner = true;
                }
            } else {
                vs = cur.skip_simple_value();
                if (vs != FastJsonStatus::OK) return vs;
            }
        } else if (keyLen == 8 && memcmp(key, "sequence", 8) == 0) {
            if (out->hasSeq) return FastJsonStatus::Fallback;
            out->hasSeq = true;
            if (cur.p < cur.end && (*cur.p == '-' || (*cur.p >= '0' && *cur.p <= '9'))) {
                double d = 0;
                vs = cur.read_number(&d);
                if (vs != FastJsonStatus::OK) return vs;
                if (std::isfinite(d) && d >= 1.0 && d <= static_cast<double>(UINT32_MAX) && trunc(d) == d) {
                    out->validSeq = true;
                    out->sequence = static_cast<uint64_t>(d);
                }
            } else {
                vs = cur.skip_simple_value();
                if (vs != FastJsonStatus::OK) return vs;
            }
        } else if (keyLen == 4 && memcmp(key, "keys", 4) == 0) {
            if (out->hasKeys) return FastJsonStatus::Fallback;
            out->hasKeys = true;
            if (cur.p < cur.end && *cur.p == '[') {
                ++cur.p;
                cur.skip_ws();
                out->keysError = FastKeyboardRequest::KeysOK;
                if (cur.p < cur.end && *cur.p == ']') {
                    ++cur.p;
                } else {
                    size_t count = 0;
                    for (;;) {
                        cur.skip_ws();
                        if (cur.p >= cur.end) return FastJsonStatus::Invalid;
                        ++count;
                        if (count > 32) {
                            // Count exceeds 32 => invalid_keyboard_state; still validate syntax.
                            out->keysError = FastKeyboardRequest::KeysInvalidState;
                        }
                        if (*cur.p == '-' || (*cur.p >= '0' && *cur.p <= '9')) {
                            double d = 0;
                            vs = cur.read_number(&d);
                            if (vs != FastJsonStatus::OK) return vs;
                            if (out->keysError == FastKeyboardRequest::KeysOK) {
                                if (!std::isfinite(d) || trunc(d) != d || d < 4.0 || d > 231.0 ||
                                    (d > 164.0 && d < 224.0)) {
                                    out->keysError = FastKeyboardRequest::KeysInvalidUsage;
                                } else {
                                    unsigned u = static_cast<unsigned>(d);
                                    uint64_t bit = 1ULL << (u & 63u);
                                    uint64_t &word = out->keyMask[u >> 6];
                                    if (word & bit) {
                                        out->keysError = FastKeyboardRequest::KeysDuplicateUsage;
                                    } else {
                                        word |= bit;
                                        out->keyCount++;
                                    }
                                }
                            }
                        } else {
                            vs = cur.skip_simple_value();
                            if (vs != FastJsonStatus::OK) return vs;
                            if (out->keysError == FastKeyboardRequest::KeysOK) {
                                out->keysError = FastKeyboardRequest::KeysInvalidUsage;
                            }
                        }
                        cur.skip_ws();
                        if (cur.p >= cur.end) return FastJsonStatus::Invalid;
                        if (*cur.p == ',') { ++cur.p; continue; }
                        if (*cur.p == ']') { ++cur.p; break; }
                        return FastJsonStatus::Invalid;
                    }
                }
            } else {
                out->keysError = FastKeyboardRequest::KeysInvalidState;
                vs = cur.skip_simple_value();
                if (vs != FastJsonStatus::OK) return vs;
            }
        } else {
            vs = cur.skip_simple_value();
            if (vs != FastJsonStatus::OK) return vs;
        }

        cur.skip_ws();
        if (cur.p >= cur.end) return FastJsonStatus::Invalid;
        if (*cur.p == ',') { ++cur.p; continue; }
        if (*cur.p == '}') {
            ++cur.p;
            cur.skip_ws();
            return cur.p == cur.end ? FastJsonStatus::OK : FastJsonStatus::Invalid;
        }
        return FastJsonStatus::Invalid;
    }
}

} // namespace rctl
