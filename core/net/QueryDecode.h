#pragma once
// Strict decoding of one URL query value, shared by the LAN file routes
// (/v1/push in daemon/main.mm, /v1/pull and /v1/pull_stream in
// HttpStreamServer.mm), so the same encoded path names the same file in both
// directions.
//
// Every '%' must be followed by two hex digits; a decoded NUL is refused (it
// would cut the path short); '+' stays '+' (clients encode paths with
// encodeURIComponent, which writes a space as %20); and the value must fit
// `out` with its terminator. An empty value is refused.
#include <cstddef>
#include <cstring>

namespace rctl::net {

inline int hexNibble(unsigned char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

inline bool decodeQueryValue(const char *source, size_t length, char *out, size_t capacity) {
    if (!source || !out || !capacity) return false;
    size_t used = 0;
    for (size_t i = 0; i < length; i++) {
        unsigned char value = (unsigned char)source[i];
        if (value == 0) return false;
        if (value == '%') {
            if (i + 2 >= length) return false;
            const int high = hexNibble((unsigned char)source[i + 1]);
            const int low = hexNibble((unsigned char)source[i + 2]);
            if (high < 0 || low < 0) return false;
            value = (unsigned char)((high << 4) | low);
            if (value == 0) return false;
            i += 2;
        }
        if (used + 1 >= capacity) return false;
        out[used++] = (char)value;
    }
    out[used] = 0;
    return used > 0;
}

enum class QueryValue { Found, Missing, Invalid };

// Finds `key` among the '&'-separated pairs of `query` (NUL-terminated) and
// decodes its value strictly into `out`.
inline QueryValue queryValue(const char *query, const char *key, char *out, size_t capacity) {
    if (!query || !key) return QueryValue::Missing;
    const size_t keyLength = strlen(key);
    for (const char *pair = query; *pair;) {
        const char *end = strchr(pair, '&');
        const size_t length = end ? (size_t)(end - pair) : strlen(pair);
        if (length > keyLength && memcmp(pair, key, keyLength) == 0 && pair[keyLength] == '=')
            return decodeQueryValue(pair + keyLength + 1, length - keyLength - 1, out, capacity) ? QueryValue::Found
                                                                                                  : QueryValue::Invalid;
        if (length == keyLength && memcmp(pair, key, keyLength) == 0) return QueryValue::Invalid;   // "path" without a value
        if (!end) break;
        pair = end + 1;
    }
    return QueryValue::Missing;
}

}  // namespace rctl::net
