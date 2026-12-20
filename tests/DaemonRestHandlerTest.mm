// The daemon's own REST handler (daemon/main.mm rest_handler), compiled on the
// host: LAN file routes are tested through the code rctld runs, not a stub.
// The WebRTC bridge and the relay client are iOS builds (libdatachannel,
// NSURLSession websockets); the routes under test never reach them, so they
// are replaced by inert definitions checked against their headers. Nothing
// starts: main() of the daemon is renamed and not called. Every file this
// writes lives in a private temporary directory.
#undef NDEBUG
#include "net/WebRTCBridge.h"
#include "net/ControllerOperations.h"
#include "net/GuestOperations.h"
#include "net/RelayClient.h"
#include <cstdint>
#include <cstdlib>
#include <cstring>

extern "C" {
void rctl_relay_start(void) {}
char *rctl_relay_status_json(void) { return strdup("{}"); }
void rctl_webrtc_close_owner(void *) {}
size_t rctl_webrtc_controller_channel_buffered(const char *, int) { return SIZE_MAX; }
bool rctl_webrtc_controller_channel_send(const char *, int, const void *, size_t, bool) { return false; }
unsigned rctl_webrtc_controller_channels(const char *) { return 0; }
bool rctl_webrtc_controller_operations_current(const char *) { return false; }
bool rctl_webrtc_controller_principal(const char *, char *, size_t) { return false; }
bool rctl_webrtc_controller_principal_last(const char *) { return true; }
bool rctl_webrtc_controller_principal_camera_live(const char *) { return false; }
bool rctl_webrtc_controller_talk_route(const char *, int) { return false; }
int rctl_webrtc_controller_talk_route_get(const char *) { return -1; }
uint64_t rctl_webrtc_files_buffered_for(void *) { return 0; }
bool rctl_webrtc_files_channel_alive(void *) { return false; }
void rctl_webrtc_files_send_binary_to(void *, const uint8_t *, size_t) {}
void rctl_webrtc_files_send_text_to(void *, const char *) {}
void rctl_webrtc_guest_input_unavailable(void) {}
bool rctl_webrtc_guest_operations_current(const char *) { return false; }
bool rctl_webrtc_guest_talk_route(const char *, int) { return false; }
bool rctl_webrtc_guest_text_key(const char *, int, int) { return false; }
void rctl_webrtc_handle_local_signal(const char *, const char *) {}
void rctl_webrtc_handle_signal(const char *) {}
void rctl_webrtc_owner_input_event(int, int, int, int) {}
void rctl_webrtc_owner_input_emit_touch(int phase, int finger, double x, double y,
                                        bool (*emit)(void *, int, int, double, double), void *ctx) {
    if (emit) (void)emit(ctx, phase, finger, x, y);
}
void rctl_webrtc_owner_input_emit_key(int page, int usage, int down,
                                      bool (*emit)(void *, int, int, int), void *ctx) {
    if (emit) (void)emit(ctx, page, usage, down);
}
void rctl_webrtc_owner_input_override(void) {}
void rctl_webrtc_push_au(const uint8_t *, size_t, bool, uint64_t) {}
void rctl_webrtc_push_audio(const int16_t *, int, int, int, uint64_t) {}
void rctl_webrtc_push_camera_au(const uint8_t *, size_t, bool, uint64_t) {}
void rctl_webrtc_push_mic(const int16_t *, int, int, int) {}
void rctl_webrtc_route_session(const char *, void (*)(void *, const char *), void *) {}
void rctl_webrtc_set_camera_keyframe_cb(void (*)(void)) {}
void rctl_webrtc_set_camera_viewer_cb(void (*)(bool)) {}
void rctl_webrtc_set_controller_channels(rctl_controller_channel_message, rctl_controller_channel_writable, size_t) {}
void rctl_webrtc_set_controller_channel_closed(rctl_controller_channel_closed) {}
void rctl_webrtc_set_controller_operations(rctl_controller_request, bool (*)(const char *)) {}
void rctl_webrtc_set_files_cb(void (*)(const uint8_t *, size_t, int, void *)) {}
void rctl_webrtc_set_guest_input_cb(void (*)(const char *, double, int, int, int, int, double, double), bool (*)(const char *, bool)) {}
void rctl_webrtc_set_guest_operations(rctl_guest_request, bool (*)(const char *), void (*)(const char *, double)) {}
void rctl_webrtc_set_input_cb(bool (*)(int, int, double, double), bool (*)(int, int, int)) {}
void rctl_webrtc_set_keyframe_cb(void (*)(void)) {}
void rctl_webrtc_set_orientation(uint8_t) {}
void rctl_webrtc_set_pointer_cb(rctl_pointer_request) {}
void rctl_webrtc_set_quality(int, double, int) {}
void rctl_webrtc_set_viewer_cb(void (*)(bool)) {}
void rctl_webrtc_unroute_session(const char *) {}
}

// iOS-only RemoteIO subtype; macOS uses the same value under a different name.
#define kAudioUnitSubType_RemoteIO 'rioc'
#define main rctld_main
#include "../daemon/main.mm"
#undef main

#include <cassert>
#include <string>

namespace {
std::string sandbox;

struct Reply {
    int status = 0;
    std::string body;
};
Reply call(const char *method, const char *path, const std::string &query, const std::string &body = {}) {
    Reply reply;
    int length = 0;
    const char *type = nullptr;
    char *out = rest_handler(nullptr, method, "application/octet-stream", path, query.c_str(), body.data(), (int)body.size(),
                             &reply.status, &length, &type);
    assert(out);
    reply.body = length > 0 ? std::string(out, (size_t)length) : std::string(out);
    free(out);
    return reply;
}
std::string contents(const std::string &path) {
    FILE *file = fopen(path.c_str(), "rb");
    if (!file) return "<missing>";
    std::string data;
    char buffer[256];
    size_t n;
    while ((n = fread(buffer, 1, sizeof buffer, file)) > 0) data.append(buffer, n);
    fclose(file);
    return data;
}
bool exists(const std::string &path) { struct stat st; return lstat(path.c_str(), &st) == 0; }
std::string encoded(const std::string &path) {   // what encodeURIComponent sends for these names
    std::string out;
    for (unsigned char c : path) {
        if (isalnum(c) || strchr("-_.!~*'()", c)) out.push_back((char)c);
        else { char hex[4]; snprintf(hex, sizeof hex, "%%%02X", c); out += hex; }
    }
    return out;
}

void testPush() {
    const std::string target = sandbox + "/target.txt";
    // A valid encoded path, '/' as %2F, lands exactly there.
    Reply ok = call("POST", "/v1/push", "path=" + encoded(target), "first");
    assert(ok.status == 200 && contents(target) == "first");

    // Invalid escapes used to become a NUL through strtol, cutting the path
    // short (here: "<sandbox>/target.txt" for "...target.txt%zz-x"). Each is
    // refused with 400 and nothing is written anywhere.
    for (const char *suffix : {"%zz", "%0g", "% 0", "%0", "%", "%00", "%2", "%G1"}) {
        const std::string query = "path=" + encoded(target) + suffix + "-x";
        Reply refused = call("POST", "/v1/push", query, "second");
        if (refused.status != 400) { fprintf(stderr, "%s -> %d %s\n", query.c_str(), refused.status, refused.body.c_str()); assert(false); }
    }
    assert(contents(target) == "first");
    assert(call("POST", "/v1/push", "path=", "x").status == 400);
    assert(call("POST", "/v1/push", "path", "x").status == 400);
    assert(call("POST", "/v1/push", "other=1", "x").status == 400);
    // A value too long for the handler's buffer is refused, never truncated
    // into a shorter (different) path.
    std::string longName = target + "-" + std::string(1100, 'a');
    assert(call("POST", "/v1/push", "path=" + encoded(longName), "x").status == 400);
    assert(contents(target) == "first");

    // '+' is a literal plus, as in /v1/pull: the same encoded path names the
    // same file in both directions (a space arrives as %20).
    const std::string plus = sandbox + "/a+b.txt", space = sandbox + "/a b.txt";
    assert(call("POST", "/v1/push", "path=" + sandbox + "/a+b.txt", "plus").status == 200);
    assert(contents(plus) == "plus" && !exists(space));
    assert(call("POST", "/v1/push", "path=" + encoded(space), "space").status == 200);
    assert(contents(space) == "space");
    char pulled[1024];
    assert(rctl::net::decodeQueryValue("a+b%20c", 7, pulled, sizeof pulled) && !strcmp(pulled, "a+b c"));

    // Only POST writes.
    for (const char *method : {"GET", "PUT", "DELETE"}) {
        Reply wrong = call(method, "/v1/push", "path=" + encoded(target), "nope");
        assert(wrong.status == 405);
    }
    assert(contents(target) == "first");
    puts("/v1/push through rctld's handler: strict escapes, NUL and overlong paths refused with 400, '+' like /v1/pull, 405 for non-POST");
}
}  // namespace

int main() {
    @autoreleasepool {
        char base[] = "/tmp/rctl-daemon-rest.XXXXXX";
        assert(mkdtemp(base));
        char resolved[PATH_MAX];
        assert(realpath(base, resolved));
        sandbox = resolved;
        testPush();
        std::string command = "rm -rf '" + sandbox + "'";
        (void)system(command.c_str());
    }
    return 0;
}
