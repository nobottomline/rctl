#include "net/HttpHeaders.h"
#include <cassert>
#include <cstdio>

int main() {
    const char *request = "POST /v1/script HTTP/1.1\r\ncontent-type: application/json\r\nCONTENT-LENGTH:\t12\r\n\r\nContent-Length: 999";
    const char *end = strstr(request, "\r\n\r\n");
    assert(!strncmp(rctl_http_header(request, end, "Content-Type"), "application/json", 16));
    assert(!strncmp(rctl_http_header(request, end, "Content-Length"), "12", 2));
    assert(!rctl_http_header(request, end, "Length"));
    assert(!rctl_http_header(request, NULL, "Content-Length"));
    const char *bodyOnly = "POST /Content-Length:23 HTTP/1.1\r\nX-Content-Length: 8\r\n\r\nContent-Length: 9";
    assert(!rctl_http_header(bodyOnly, strstr(bodyOnly, "\r\n\r\n"), "Content-Length"));
    const char *duplicate = "POST / HTTP/1.1\r\nContent-Length: 4\r\ncontent-length: 9\r\n\r\n";
    assert(!rctl_http_header(duplicate, strstr(duplicate, "\r\n\r\n"), "Content-Length"));
    // Field-syntax validation shares the lookup's CRLF boundaries: the last
    // field line ends at the block terminator's own CRLF, and a bare-LF line
    // is not a field boundary.
    assert(rctl_http_fields_valid(request, end));
    const char *lastBad = "POST / HTTP/1.1\r\nX-Ok: 1\r\nContent-Length : 5\r\n\r\n";
    assert(!rctl_http_fields_valid(lastBad, strstr(lastBad, "\r\n\r\n")));
    const char *loneBad = "POST / HTTP/1.1\r\nContent-Length : 5\r\n\r\n";
    assert(!rctl_http_fields_valid(loneBad, strstr(loneBad, "\r\n\r\n")));
    const char *emptyName = "POST / HTTP/1.1\r\n: 5\r\n\r\n";
    assert(!rctl_http_fields_valid(emptyName, strstr(emptyName, "\r\n\r\n")));
    const char *leadingSpaceName = "POST / HTTP/1.1\r\n Content-Length: 5\r\n\r\n";
    assert(!rctl_http_fields_valid(leadingSpaceName, strstr(leadingSpaceName, "\r\n\r\n")));
    const char *innerSpaceName = "POST / HTTP/1.1\r\nContent Length: 5\r\n\r\n";
    assert(!rctl_http_fields_valid(innerSpaceName, strstr(innerSpaceName, "\r\n\r\n")));
    const char *noFields = "POST / HTTP/1.1\r\n\r\n";
    assert(rctl_http_fields_valid(noFields, strstr(noFields, "\r\n\r\n")));
    // Bare CR or LF anywhere in the block (including the request line) is
    // rejected: a mangled line must never change what the CRLF-based lookup
    // reads as a Content-Length.
    const char *mixedLF = "POST / HTTP/1.1\r\nX-Ok: 1\nContent-Length: 5\r\n\r\n";
    assert(!rctl_http_fields_valid(mixedLF, strstr(mixedLF, "\r\n\r\n")));
    const char *loneLF = "POST / HTTP/1.1\nContent-Length: 5\r\n\r\n";
    assert(!rctl_http_fields_valid(loneLF, strstr(loneLF, "\r\n\r\n")));
    const char *bareCR = "POST / HTTP/1.1\r\nX-Ok: 1\rContent-Length: 5\r\n\r\n";
    assert(!rctl_http_fields_valid(bareCR, strstr(bareCR, "\r\n\r\n")));
    const char *leadingLF = "\nPOST / HTTP/1.1\r\n\r\n";
    assert(!rctl_http_fields_valid(leadingLF, strstr(leadingLF, "\r\n\r\n")));
    assert(rctl_http_header_count(request, end, "Content-Length") == 1);
    assert(rctl_http_header_count(duplicate, strstr(duplicate, "\r\n\r\n"), "Content-Length") == 2);
    assert(rctl_http_header_count(bodyOnly, strstr(bodyOnly, "\r\n\r\n"), "Content-Length") == 0);
    assert(rctl_http_header_count(request, end, "Missing") == 0);
    // WebSocket Origin gate: browsers must name the authority they addressed;
    // Origin-less native and CLI clients stay allowed.
    assert(rctl_http_origin_matches_host("http://192.168.1.5:8080", "192.168.1.5:8080"));
    assert(rctl_http_origin_matches_host("http://iPad.Local:8080", "ipad.local:8080"));
    assert(rctl_http_origin_matches_host("http://localhost", "localhost:80"));
    assert(rctl_http_origin_matches_host("http://localhost:80", "localhost"));
    assert(rctl_http_origin_matches_host("https://device.example", "device.example"));
    assert(rctl_http_origin_matches_host("https://device.example:443", "device.example"));
    assert(rctl_http_origin_matches_host("http://[::1]:8080", "[::1]:8080"));
    assert(rctl_http_origin_matches_host("http://[FE80::1]", "[fe80::1]:80"));
    assert(!rctl_http_origin_matches_host("http://localhost:8080", "127.0.0.1:8080"));
    assert(!rctl_http_origin_matches_host("http://device:8080", "device:8081"));
    assert(!rctl_http_origin_matches_host("http://device", "device:8080"));
    assert(!rctl_http_origin_matches_host("https://device", "device:80"));
    assert(!rctl_http_origin_matches_host("http://attacker.example:8080", "device:8080"));
    assert(!rctl_http_origin_matches_host("http://device.attacker.example:8080", "device:8080"));
    assert(!rctl_http_origin_matches_host("null", "device:8080"));
    assert(!rctl_http_origin_matches_host("file://", "device:8080"));
    assert(!rctl_http_origin_matches_host("ws://device:8080", "device:8080"));
    assert(!rctl_http_origin_matches_host("http://device:8080/", "device:8080"));
    assert(!rctl_http_origin_matches_host("http://user@device:8080", "device:8080"));
    assert(!rctl_http_origin_matches_host("http://[::1]:8080", "::1:8080"));
    assert(!rctl_http_origin_matches_host("http://[::1]:8080", "[::2]:8080"));
    assert(!rctl_http_origin_matches_host("http://device:", "device:80"));
    assert(!rctl_http_origin_matches_host("http://device:0", "device:0"));
    assert(!rctl_http_origin_matches_host("http://device:99999", "device:99999"));
    assert(!rctl_http_origin_matches_host("http://", ""));
    assert(!rctl_http_origin_matches_host("http://[::1", "[::1"));
    const char *wsSame = "GET /ws/term HTTP/1.1\r\nHost: 10.0.0.2:8080\r\nOrigin: http://10.0.0.2:8080\r\nUpgrade: websocket\r\n\r\n";
    assert(rctl_http_ws_origin_allowed(wsSame, strstr(wsSame, "\r\n\r\n")));
    const char *wsNoOrigin = "GET /ws/term HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nUpgrade: websocket\r\n\r\n";
    assert(rctl_http_ws_origin_allowed(wsNoOrigin, strstr(wsNoOrigin, "\r\n\r\n")));
    const char *wsCross = "GET /ws/signal HTTP/1.1\r\nHost: 10.0.0.2:8080\r\nOrigin: https://attacker.example\r\n\r\n";
    assert(!rctl_http_ws_origin_allowed(wsCross, strstr(wsCross, "\r\n\r\n")));
    const char *wsNull = "GET /ws/signal HTTP/1.1\r\nHost: 10.0.0.2:8080\r\nOrigin: null\r\n\r\n";
    assert(!rctl_http_ws_origin_allowed(wsNull, strstr(wsNull, "\r\n\r\n")));
    const char *wsEmpty = "GET /ws/term HTTP/1.1\r\nHost: 10.0.0.2:8080\r\nOrigin: \r\n\r\n";
    assert(!rctl_http_ws_origin_allowed(wsEmpty, strstr(wsEmpty, "\r\n\r\n")));
    const char *wsTwoOrigins = "GET /ws/term HTTP/1.1\r\nHost: d:8080\r\nOrigin: http://d:8080\r\nOrigin: http://e\r\n\r\n";
    assert(!rctl_http_ws_origin_allowed(wsTwoOrigins, strstr(wsTwoOrigins, "\r\n\r\n")));
    const char *wsNoHost = "GET /ws/term HTTP/1.1\r\nOrigin: http://d:8080\r\n\r\n";
    assert(!rctl_http_ws_origin_allowed(wsNoHost, strstr(wsNoHost, "\r\n\r\n")));
    const char *wsTwoHosts = "GET /ws/term HTTP/1.1\r\nHost: d:8080\r\nHost: e:8080\r\nOrigin: http://d:8080\r\n\r\n";
    assert(!rctl_http_ws_origin_allowed(wsTwoHosts, strstr(wsTwoHosts, "\r\n\r\n")));
    const char *wsTrailing = "GET /ws/term HTTP/1.1\r\nHost: D:8080 \r\nOrigin: http://d:8080\t\r\n\r\n";
    assert(rctl_http_ws_origin_allowed(wsTrailing, strstr(wsTrailing, "\r\n\r\n")));
    // The origin in the body or request target never counts.
    const char *wsBodyOrigin = "GET /ws/term?Origin:x HTTP/1.1\r\nHost: d:8080\r\n\r\nOrigin: http://evil\r\n";
    assert(rctl_http_ws_origin_allowed(wsBodyOrigin, strstr(wsBodyOrigin, "\r\n\r\n")));
    assert(!rctl_http_ws_origin_allowed(NULL, end));
    assert(!rctl_http_ws_origin_allowed(wsSame, NULL));

    // rctl_http_next_crlf: finds CRLF inside [p, end], stops at end's CRLF,
    // skips bare CR, and rejects non-CRLF terminators without over-reading.
    const char *crlfReq = "A\rB\r\nC: 1\r\n\r\nBODY\r\n";
    const char *crlfEnd = strstr(crlfReq, "\r\n\r\n");
    const char *firstCrlf = rctl_http_next_crlf(crlfReq, crlfEnd);
    assert(firstCrlf == crlfReq + 3);
    const char *lastCrlf = rctl_http_next_crlf(firstCrlf + 2, crlfEnd);
    assert(lastCrlf == crlfEnd);
    const char badTerm[] = "A: 1XX";
    assert(rctl_http_next_crlf(badTerm, badTerm + 4) == NULL);

    // rctl_http_parse_post_headers: single-pass framing validation + extraction.
    rctl_http_post_headers ph;
    assert(!rctl_http_parse_post_headers(NULL, end, &ph));
    assert(!rctl_http_parse_post_headers(request, NULL, &ph));
    assert(!rctl_http_parse_post_headers(request, end, NULL));

    assert(rctl_http_parse_post_headers(request, end, &ph));
    assert(ph.valid == 1);
    assert(ph.content_type_count == 1 && ph.content_type_len == 16 &&
           !memcmp(ph.content_type, "application/json", 16));
    assert(ph.content_length_count == 1 && ph.content_length_len == 2 &&
           !memcmp(ph.content_length, "12", 2));
    assert(ph.transfer_encoding_count == 0);

    // Request with no header fields is valid with zero counts.
    assert(rctl_http_parse_post_headers(noFields, strstr(noFields, "\r\n\r\n"), &ph));
    assert(ph.valid == 1 && ph.content_type_count == 0 &&
           ph.content_length_count == 0 && ph.transfer_encoding_count == 0);

    // Duplicate Content-Length / Content-Type clears pointer and reports count > 1.
    const char *dupPost = "POST /v1/push HTTP/1.1\r\nContent-Type: a/b\r\ncontent-type: c/d\r\n"
                          "Content-Length: 4\r\nCONTENT-LENGTH: 9\r\nTransfer-Encoding: chunked\r\n\r\n";
    assert(rctl_http_parse_post_headers(dupPost, strstr(dupPost, "\r\n\r\n"), &ph));
    assert(ph.valid == 1);
    assert(ph.content_type_count == 2 && ph.content_type == NULL && ph.content_type_len == 0);
    assert(ph.content_length_count == 2 && ph.content_length == NULL && ph.content_length_len == 0);
    assert(ph.transfer_encoding_count == 1);

    // Malformed field syntax, bare CR/LF, and embedded NUL bytes fail closed.
    assert(!rctl_http_parse_post_headers(lastBad, strstr(lastBad, "\r\n\r\n"), &ph));
    assert(!rctl_http_parse_post_headers(emptyName, strstr(emptyName, "\r\n\r\n"), &ph));
    assert(!rctl_http_parse_post_headers(mixedLF, strstr(mixedLF, "\r\n\r\n"), &ph));
    assert(!rctl_http_parse_post_headers(bareCR, strstr(bareCR, "\r\n\r\n"), &ph));
    assert(!rctl_http_parse_post_headers(loneLF, strstr(loneLF, "\r\n\r\n"), &ph));
    const char nulReqLine[] = "POST /v1/x\0 HTTP/1.1\r\nContent-Length: 1\r\n\r\n";
    assert(!rctl_http_parse_post_headers(nulReqLine, nulReqLine + sizeof(nulReqLine) - 5, &ph));
    const char nulName[] = "POST /v1/x HTTP/1.1\r\nX-A\0B: 1\r\n\r\n";
    assert(!rctl_http_parse_post_headers(nulName, nulName + sizeof(nulName) - 5, &ph));
    const char nulVal[] = "POST /v1/x HTTP/1.1\r\nContent-Length: 1\0\r\n\r\n";
    assert(!rctl_http_parse_post_headers(nulVal, nulVal + sizeof(nulVal) - 5, &ph));
    assert(!rctl_http_fields_valid(nulVal, nulVal + sizeof(nulVal) - 5));

    puts("HTTP header tests passed");
}
