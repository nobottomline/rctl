#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <string.h>
#include <strings.h>

// Return a value only from complete header lines, never the request target or
// body. Duplicate fields fail closed; callers must not guess a body length.
static inline const char *rctl_http_header(const char *request, const char *end, const char *name) {
    if (!request || !end || end < request) return NULL;
    const size_t length = strlen(name);
    const char *found = NULL;
    const char *line = strstr(request, "\r\n");
    while (line && line < end) {
        line += 2;
        const char *next = strstr(line, "\r\n");
        if (!next || next > end) return NULL;
        if ((size_t)(next - line) > length && line[length] == ':' && !strncasecmp(line, name, length)) {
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
    if (!request || !end || end < request) return 0;
    const size_t length = strlen(name);
    int count = 0;
    const char *line = strstr(request, "\r\n");
    while (line && line < end) {
        line += 2;
        const char *next = strstr(line, "\r\n");
        if (!next || next > end) return count;
        if ((size_t)(next - line) > length && line[length] == ':' && !strncasecmp(line, name, length)) count++;
        line = next;
    }
    return count;
}

// Validate field syntax over the complete header block (RFC 9112 §5.1): every
// field line must contain a colon with no whitespace before it, and bare CR
// or LF anywhere in the block (the RFC lets recipients tolerate a lone LF as
// a line terminator, but rctl deliberately requires CRLF so a mangled field
// can never split into something the CRLF-based lookup below would read
// differently). The last field line is terminated by the block terminator's
// own first CRLF.
static inline int rctl_http_fields_valid(const char *request, const char *end) {
    if (!request || !end || end < request) return 0;
    for (const char *p = request; p < end; p++) {
        if (*p == '\r' || *p == '\n') {
            // A legitimate CRLF is a line boundary; a bare CR or LF (not
            // followed/preceded by its pair) is malformed. Check pairs.
            if (*p == '\r') {
                if (p[1] != '\n') return 0;
                p++; // skip the pair
            } else {
                if (p == request || p[-1] != '\r') return 0;
            }
        }
    }
    const char *line = strstr(request, "\r\n"); // skip the request line
    if (!line || line >= end) return 1;         // no field lines
    for (;;) {
        line += 2;
        if (line >= end) return 1;              // reached the blank terminator
        const char *next = strstr(line, "\r\n");
        if (!next || next > end) return 0;      // unterminated field line
        const void *raw_colon = memchr(line, ':', (size_t)(next - line));
        const char *colon = (const char *)raw_colon;
        if (!colon || colon == line) return 0;
        for (const char *f = line; f < colon; f++) {
            if (*f == ' ' || *f == '\t') return 0;
        }
        line = next;
    }
}

// Copy one header value (up to its line's CRLF, trailing whitespace trimmed)
// into a NUL-terminated buffer. Fails when the field is absent, duplicated,
// empty, or longer than the buffer.
static inline bool rctl_http_header_copy(const char *request, const char *end, const char *name,
                                         char *out, size_t cap) {
    const char *value = rctl_http_header(request, end, name);
    if (!value || !out || cap == 0) return false;
    const char *stop = strstr(value, "\r\n");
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
static inline bool rctl_http_origin_matches_host(const char *origin, const char *host_header) {
    if (!origin || !host_header) return false;
    int default_port;
    const char *authority;
    if (!strncasecmp(origin, "http://", 7)) { default_port = 80; authority = origin + 7; }
    else if (!strncasecmp(origin, "https://", 8)) { default_port = 443; authority = origin + 8; }
    else return false;
    if (strpbrk(authority, "/?#@ \t")) return false;
    char origin_host[256], request_host[256];
    int origin_port = 0, request_port = 0;
    if (!rctl_http_parse_authority(authority, strlen(authority), origin_host, sizeof(origin_host), &origin_port) ||
        !rctl_http_parse_authority(host_header, strlen(host_header), request_host, sizeof(request_host), &request_port))
        return false;
    if (origin_port < 0) origin_port = default_port;
    if (request_port < 0) request_port = default_port;
    return origin_port == request_port && !strcmp(origin_host, request_host);
}

// Cross-origin gate for WebSocket upgrades. Browsers always send Origin on a
// WebSocket handshake, and the handshake is not subject to CORS, so a page on
// any other site could otherwise open the root terminal or signaling socket.
// Requests without Origin (curl, native controllers, the relay's loopback
// hop) are not browser-borne and stay allowed. A present Origin must be
// single, valid, and name the authority in the single Host header.
static inline bool rctl_http_ws_origin_allowed(const char *request, const char *end) {
    const int origins = rctl_http_header_count(request, end, "Origin");
    if (origins == 0) return true;
    if (origins > 1 || rctl_http_header_count(request, end, "Host") != 1) return false;
    char origin[512], host[512];
    if (!rctl_http_header_copy(request, end, "Origin", origin, sizeof(origin)) ||
        !rctl_http_header_copy(request, end, "Host", host, sizeof(host)))
        return false;
    return rctl_http_origin_matches_host(origin, host);
}
