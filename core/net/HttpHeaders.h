#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <string.h>
#include <strings.h>

// Fast inline ASCII case-insensitive fixed-length equality (avoids libc locale/call overhead).
static inline bool rctl_http_ieq(const char *a, const char *b, size_t n) {
    for (size_t i = 0; i < n; i++) {
        unsigned char ca = (unsigned char)a[i];
        unsigned char cb = (unsigned char)b[i];
        if (ca != cb) {
            if (ca >= 'A' && ca <= 'Z') ca = (unsigned char)(ca + ('a' - 'A'));
            if (cb >= 'A' && cb <= 'Z') cb = (unsigned char)(cb + ('a' - 'A'));
            if (ca != cb) return false;
        }
    }
    return true;
}

// Find the next CRLF at or before `end` without scanning past `end` into any body.
// `end` points to the "\r\n\r\n" header-block terminator, whose first CRLF closes
// the final field line.
static inline const char *rctl_http_next_crlf(const char *p, const char *end) {
    while (p < end) {
        const char *cr = (const char *)memchr(p, '\r', (size_t)(end - p));
        if (!cr) break;
        if (cr + 1 < end && cr[1] == '\n') return cr;
        p = cr + 1;
    }
    if (end[0] == '\r' && end[1] == '\n') return end;
    return NULL;
}

// Return a value only from complete header lines, never the request target or
// body. Duplicate fields fail closed; callers must not guess a body length.
static inline const char *rctl_http_header(const char *request, const char *end, const char *name) {
    if (!request || !end || end < request || !name) return NULL;
    const size_t length = strlen(name);
    const char *found = NULL;
    const char *line = rctl_http_next_crlf(request, end);
    while (line && line < end) {
        line += 2;
        const char *next = rctl_http_next_crlf(line, end);
        if (!next || next > end) return NULL;
        if ((size_t)(next - line) > length && line[length] == ':' && rctl_http_ieq(line, name, length)) {
            if (found) return NULL;
            found = line + length + 1;
            while (found < next && (*found == ' ' || *found == '\t')) ++found;
        }
        line = next;
    }
    return found;
}

// Count complete header lines with the given field name, so callers can
// distinguish "absent" (0) from "duplicated" (>1) — rctl_http_header returns
// NULL for both and fails closed on duplicates.
static inline int rctl_http_header_count(const char *request, const char *end, const char *name) {
    if (!request || !end || end < request || !name) return 0;
    const size_t length = strlen(name);
    int count = 0;
    const char *line = rctl_http_next_crlf(request, end);
    while (line && line < end) {
        line += 2;
        const char *next = rctl_http_next_crlf(line, end);
        if (!next || next > end) return count;
        if ((size_t)(next - line) > length && line[length] == ':' && rctl_http_ieq(line, name, length)) count++;
        line = next;
    }
    return count;
}

// Validate field syntax over the complete header block (RFC 9112 §5.1) in a
// single pass: every field line must contain a colon with no whitespace before
// it, and bare CR or LF anywhere in the block is rejected (rctl deliberately
// requires CRLF so a mangled field can never split into something the
// CRLF-based lookup below would read differently). The last field line is
// terminated by the block terminator's own first CRLF.
static inline int rctl_http_fields_valid(const char *request, const char *end) {
    if (!request || !end || end < request) return 0;
    // Scan the request line up to its CRLF (or `end` when there are no fields).
    const char *p = request;
    const char *line = NULL;
    while (p < end) {
        unsigned char c = (unsigned char)*p;
        if (__builtin_expect(c == '\0', 0)) return 0;
        if (__builtin_expect(c == '\r' || c == '\n', 0)) {
            if (c == '\n' || p + 1 >= end || p[1] != '\n') return 0;
            line = p + 2;
            break;
        }
        ++p;
    }
    if (!line || line >= end) return 1; // no field lines
    while (line < end) {
        // Field name: non-empty, terminated by ':', no NUL/spaces/tabs/CR/LF.
        p = line;
        while (p < end) {
            unsigned char c = (unsigned char)*p;
            if (c == ':') break;
            if (__builtin_expect(c == '\0' || c == ' ' || c == '\t' || c == '\r' || c == '\n', 0)) return 0;
            ++p;
        }
        if (p >= end || p == line) return 0; // missing colon or empty field name
        // Field value: scan up to CRLF (or `end` for the final line), rejecting NUL and bare CR/LF.
        ++p;
        const char *next = NULL;
        while (p < end) {
            unsigned char c = (unsigned char)*p;
            if (__builtin_expect(c == '\0', 0)) return 0;
            if (__builtin_expect(c == '\r' || c == '\n', 0)) {
                if (c == '\n' || p + 1 >= end || p[1] != '\n') return 0;
                next = p;
                break;
            }
            ++p;
        }
        if (!next) {
            // Reached `end`; final line must be closed by the terminator's CRLF.
            return (end[0] == '\r' && end[1] == '\n') ? 1 : 0;
        }
        line = next + 2;
    }
    return 1;
}

// Single-pass validation and extraction of framing headers needed by POST /v1/*
// (replaces 5 separate scans in HttpStreamServer.mm).
typedef struct {
    int valid;
    const char *content_type;
    size_t content_type_len;
    int content_type_count;
    const char *content_length;
    size_t content_length_len;
    int content_length_count;
    int transfer_encoding_count;
} rctl_http_post_headers;

static inline bool rctl_http_parse_post_headers(const char *request, const char *end,
                                                rctl_http_post_headers *out) {
    if (!out) return false;
    memset(out, 0, sizeof(*out));
    if (!request || !end || end < request) return false;
    const char *p = request;
    const char *line = NULL;
    while (p < end) {
        unsigned char c = (unsigned char)*p;
        if (__builtin_expect(c == '\0', 0)) return false;
        if (__builtin_expect(c == '\r' || c == '\n', 0)) {
            if (c == '\n' || p + 1 >= end || p[1] != '\n') return false;
            line = p + 2;
            break;
        }
        ++p;
    }
    if (!line || line >= end) {
        out->valid = 1;
        return true;
    }
    while (line < end) {
        p = line;
        while (p < end) {
            unsigned char c = (unsigned char)*p;
            if (c == ':') break;
            if (__builtin_expect(c == '\0' || c == ' ' || c == '\t' || c == '\r' || c == '\n', 0)) return false;
            ++p;
        }
        if (p >= end || p == line) return false;
        const size_t name_len = (size_t)(p - line);
        const char *val = p + 1;
        const char *next = NULL;
        p = val;
        while (p < end) {
            unsigned char c = (unsigned char)*p;
            if (__builtin_expect(c == '\0', 0)) return false;
            if (__builtin_expect(c == '\r' || c == '\n', 0)) {
                if (c == '\n' || p + 1 >= end || p[1] != '\n') return false;
                next = p;
                break;
            }
            ++p;
        }
        if (!next) {
            if (end[0] != '\r' || end[1] != '\n') return false;
            next = end;
        }
        if (name_len == 12 && rctl_http_ieq(line, "Content-Type", 12)) {
            out->content_type_count++;
            if (out->content_type_count == 1) {
                while (val < next && (*val == ' ' || *val == '\t')) ++val;
                out->content_type = val;
                out->content_type_len = (size_t)(next - val);
            } else {
                out->content_type = NULL;
                out->content_type_len = 0;
            }
        } else if (name_len == 14 && rctl_http_ieq(line, "Content-Length", 14)) {
            out->content_length_count++;
            if (out->content_length_count == 1) {
                while (val < next && (*val == ' ' || *val == '\t')) ++val;
                out->content_length = val;
                out->content_length_len = (size_t)(next - val);
            } else {
                out->content_length = NULL;
                out->content_length_len = 0;
            }
        } else if (name_len == 17 && rctl_http_ieq(line, "Transfer-Encoding", 17)) {
            out->transfer_encoding_count++;
        }
        if (next == end) break;
        line = next + 2;
    }
    out->valid = 1;
    return true;
}

// Copy one header value (up to its line's CRLF, trailing whitespace trimmed)
// into a NUL-terminated buffer. Fails when the field is absent, duplicated,
// empty, or longer than the buffer.
static inline bool rctl_http_header_copy(const char *request, const char *end, const char *name,
                                         char *out, size_t cap) {
    const char *value = rctl_http_header(request, end, name);
    if (!value || !out || cap == 0) return false;
    const char *stop = rctl_http_next_crlf(value, end);
    if (!stop) return false;
    while (stop > value && (stop[-1] == ' ' || stop[-1] == '\t')) --stop;
    const size_t length = (size_t)(stop - value);
    if (length == 0 || length >= cap) return false;
    memcpy(out, value, length);
    out[length] = 0;
    return true;
}

// Parse an authority "host[:port]" or "[ipv6]:port" from [a, a + length).
// The host is lowercased with IPv6 brackets removed; an omitted port yields
// -1. Userinfo, bare IPv6, empty hosts or ports, and ports outside 1..65535
// are rejected.
static inline bool rctl_http_parse_authority(const char *a, size_t length, char *host, size_t cap, int *port) {
    if (!a || !host || cap == 0 || !port || length == 0) return false;
    const char *end = a + length;
    const char *host_begin = a, *host_end = NULL, *rest = NULL;
    bool bracketed = a[0] == '[';
    if (bracketed) {
        const void *raw_close = memchr(a, ']', length);
        const char *close = (const char *)raw_close;
        if (!close) return false;
        host_begin = a + 1;
        host_end = close;
        rest = close + 1;
    } else {
        const void *raw_colon = memchr(a, ':', length);
        const char *colon = (const char *)raw_colon;
        host_end = colon ? colon : end;
        rest = host_end;
    }
    const size_t host_length = (size_t)(host_end - host_begin);
    if (host_length == 0 || host_length >= cap) return false;
    for (size_t i = 0; i < host_length; i++) {
        char c = host_begin[i];
        if (c >= 'A' && c <= 'Z') c = (char)(c + ('a' - 'A'));
        const bool alnum = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z');
        const bool ok = bracketed ? (alnum || c == ':' || c == '.')
                                  : (alnum || c == '.' || c == '-' || c == '_');
        if (!ok) return false;
        host[i] = c;
    }
    host[host_length] = 0;
    *port = -1;
    if (rest == end) return true;
    if (*rest != ':' || rest + 1 == end) return false;
    int value = 0;
    for (const char *p = rest + 1; p < end; p++) {
        if (*p < '0' || *p > '9') return false;
        value = value * 10 + (*p - '0');
        if (value > 65535) return false;
    }
    if (value == 0) return false;
    *port = value;
    return true;
}

// Whether a browser Origin ("http(s)://authority") names the same host and
// port as the request's Host header. Hosts compare case-insensitively; an
// omitted port on either side is the Origin scheme's default (80 or 443).
// "null", other schemes, and origins with a path, query, or fragment never
// match.
static inline bool rctl_http_origin_matches_host_n(const char *origin, size_t origin_len,
                                                   const char *host_header, size_t host_len) {
    if (!origin || !host_header || origin_len == 0 || host_len == 0) return false;
    int default_port;
    const char *authority;
    size_t auth_len;
    if (origin_len > 7 && rctl_http_ieq(origin, "http://", 7)) {
        default_port = 80;
        authority = origin + 7;
        auth_len = origin_len - 7;
    } else if (origin_len > 8 && rctl_http_ieq(origin, "https://", 8)) {
        default_port = 443;
        authority = origin + 8;
        auth_len = origin_len - 8;
    } else {
        return false;
    }
    for (size_t i = 0; i < auth_len; i++) {
        char c = authority[i];
        if (c == '/' || c == '?' || c == '#' || c == '@' || c == ' ' || c == '\t') return false;
    }
    char origin_host[256], request_host[256];
    int origin_port = 0, request_port = 0;
    if (!rctl_http_parse_authority(authority, auth_len, origin_host, sizeof(origin_host), &origin_port) ||
        !rctl_http_parse_authority(host_header, host_len, request_host, sizeof(request_host), &request_port))
        return false;
    if (origin_port < 0) origin_port = default_port;
    if (request_port < 0) request_port = default_port;
    return origin_port == request_port && !strcmp(origin_host, request_host);
}

static inline bool rctl_http_origin_matches_host(const char *origin, const char *host_header) {
    if (!origin || !host_header) return false;
    return rctl_http_origin_matches_host_n(origin, strlen(origin), host_header, strlen(host_header));
}

// Cross-origin gate for WebSocket upgrades. Single-pass scan over header lines
// to collect Origin and Host without rescanning the block four times.
// Requests without Origin (curl, native controllers, the relay's loopback hop)
// are not browser-borne and stay allowed. A present Origin must be single,
// valid, and name the authority in the single Host header.
static inline bool rctl_http_ws_origin_allowed(const char *request, const char *end) {
    if (!request || !end || end < request) return false;
    int origins = 0, hosts = 0;
    const char *origin_val = NULL, *origin_end = NULL;
    const char *host_val = NULL, *host_end = NULL;
    const char *line = rctl_http_next_crlf(request, end);
    while (line && line < end) {
        line += 2;
        const char *next = rctl_http_next_crlf(line, end);
        if (!next || next > end) break;
        const size_t line_len = (size_t)(next - line);
        if (line_len > 6 && line[6] == ':' && rctl_http_ieq(line, "Origin", 6)) {
            if (++origins > 1) return false;
            const char *v = line + 7;
            const char *e = next;
            while (v < e && (*v == ' ' || *v == '\t')) ++v;
            while (e > v && (e[-1] == ' ' || e[-1] == '\t')) --e;
            origin_val = v;
            origin_end = e;
        } else if (line_len > 4 && line[4] == ':' && rctl_http_ieq(line, "Host", 4)) {
            hosts++;
            const char *v = line + 5;
            const char *e = next;
            while (v < e && (*v == ' ' || *v == '\t')) ++v;
            while (e > v && (e[-1] == ' ' || e[-1] == '\t')) --e;
            host_val = v;
            host_end = e;
        }
        line = next;
    }
    if (origins == 0) return true;
    if (hosts != 1 || !origin_val || !host_val) return false;
    const size_t olen = (size_t)(origin_end - origin_val);
    const size_t hlen = (size_t)(host_end - host_val);
    if (olen == 0 || olen >= 512 || hlen == 0 || hlen >= 512) return false;
    return rctl_http_origin_matches_host_n(origin_val, olen, host_val, hlen);
}
