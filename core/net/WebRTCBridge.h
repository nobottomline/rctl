#pragma once
// Device-side WebRTC bridge C-ABI, used by RelayClient.mm (signaling) and
// main.mm (push encoded video / viewer presence). Implemented in WebRTCBridge.cpp.

#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

// RelayClient registers how to ship an outbound signaling envelope (over the
// /device websocket), and feeds every inbound `webrtc_signal` envelope here.
void rctl_webrtc_set_sender(void (*send)(const char *json));
void rctl_webrtc_handle_signal(const char *json);

// main.mm pushes each Annex-B access unit (the same one it gives /stream) to all
// open WebRTC video channels.
void rctl_webrtc_push_au(const uint8_t *data, size_t len, bool keyframe, uint64_t pts_us);
// Camera video uses a separate PeerConnection/session. The current iOS SRTP
// backend is stable with one media SSRC per connection, but not with a second
// media track on the screen connection.
void rctl_webrtc_push_camera_au(const uint8_t *data, size_t len, bool keyframe, uint64_t pts_us);
void rctl_webrtc_push_audio(const int16_t *pcm, int frames, int channels, int rate, uint64_t pts_us);
void rctl_webrtc_push_mic(const int16_t *pcm, int frames, int channels, int rate);
// Publishes UIInterfaceOrientation (1...4) to connected viewers over the
// reliable state DataChannel. The most recent value is sent when a viewer joins.
void rctl_webrtc_set_orientation(uint8_t orientation);
// Publishes the shared screen encoder profile as an additive `quality` field of
// the same state message. Unchanged values are not re-sent.
void rctl_webrtc_set_quality(int fps, double scale, int bitrate);

// Fires when the WebRTC video-viewer count crosses zero, so the daemon keeps the
// capture pipeline awake while a WebRTC viewer is watching (OR-ed with /stream).
void rctl_webrtc_set_viewer_cb(void (*cb)(bool any));
// Camera uses an independent capture pipeline and therefore has a separate
// zero-crossing callback from the screen viewer count.
void rctl_webrtc_set_camera_viewer_cb(void (*cb)(bool any));

// The browser can ask (via RTCP PLI) for an intra frame; the bridge invokes this
// so the daemon forces the encoder to emit a keyframe.
void rctl_webrtc_set_keyframe_cb(void (*cb)(void));
void rctl_webrtc_set_camera_keyframe_cb(void (*cb)(void));

// The browser sends input (touch/keys) over the WebRTC control DataChannel; the
// bridge decodes it and invokes these so the daemon injects it just like /input.
// Callbacks return true only when the event was delivered to SpringBoard.
void rctl_webrtc_set_input_cb(bool (*touch)(int phase, int finger, double x, double y),
                              bool (*key)(int page, int usage, int down));

// Guest input retains its identity/deadline across IPC into SpringBoard.
void rctl_webrtc_set_guest_input_cb(
    void (*event)(const char *owner, double deadline, int kind, int a, int b, int c, double x, double y),
    bool (*end)(const char *owner, bool wait));

// Pointer requests are bounded and asynchronous; the callback must invoke reply
// exactly once (also on failure). ctx remains owned by the bridge until reply.
typedef void (*rctl_pointer_reply)(void *ctx, const char *json);
typedef void (*rctl_pointer_request)(const char *json, size_t len, rctl_pointer_reply reply, void *ctx);
void rctl_webrtc_set_pointer_cb(rctl_pointer_request cb);

// File transfer over a dedicated reliable+ordered "files" DataChannel (P2P, so it
// bypasses the relay body cap and streams any size). The browser sends JSON control
// (get/put) + raw binary chunks; the bridge hands each message to this callback
// (is_binary distinguishes a raw chunk from a JSON string). sender_token is an
// opaque identity of the channel that sent the message; replies, backpressure,
// and liveness are addressed to it, so concurrent sessions never see each
// other's transfers. A token whose channel closed resolves to nothing: sends are
// dropped, buffered_for returns 0, and channel_alive returns false.
void rctl_webrtc_set_files_cb(void (*cb)(const uint8_t *data, size_t len, int is_binary, void *sender_token));
void rctl_webrtc_files_send_text_to(void *sender_token, const char *json);
void rctl_webrtc_files_send_binary_to(void *sender_token, const uint8_t *data, size_t len);
uint64_t rctl_webrtc_files_buffered_for(void *sender_token);
bool rctl_webrtc_files_channel_alive(void *sender_token);

// Local (non-relay) signaling: a device-served /ws/signal WebSocket drives the
// same bridge directly. route_session sends a session's outbound offer/ICE to
// (send,ctx) instead of the global relay sender (call BEFORE feeding its "open").
// handle_local_signal wraps a browser {kind,payload} message with the session id
// and dispatches it. unroute_session detaches the sender after a close; a
// session whose retirement is still running or unconfirmed keeps its route
// until its `closed` has been sent, so ctx must stay valid until the owner
// calls close_owner.
void rctl_webrtc_route_session(const char *id, void (*send)(void *ctx, const char *json), void *ctx);
// The same, for a route a relay client installs: only such routes accept
// scoped, guest, controller-identity and authorization envelopes, and the
// controller principals they attest are scoped to that owner (ctx).
void rctl_webrtc_route_relay_session(const char *id, void (*send)(void *ctx, const char *json), void *ctx);
void rctl_webrtc_unroute_session(const char *id);
// Close only sessions routed to this transport owner and drop every route it
// owns, also one still awaiting `closed`; LAN/other relays survive.
void rctl_webrtc_close_owner(void *ctx);
// Owner HTTP/legacy input preempts guest held state before its own injection.
void rctl_webrtc_owner_input_override(void);
void rctl_webrtc_owner_input_event(int kind, int a, int b, int c);
// Serializes HTTP/REST owner touch/key injection with WebRTC input and
// disconnect release so a closing session cannot cancel an active HTTP hold
// (and vice versa). `emit` returns true only if the event reached SpringBoard.
void rctl_webrtc_owner_input_emit_touch(int phase, int finger, double x, double y,
                                        bool (*emit)(void *ctx, int phase, int finger, double x, double y),
                                        void *ctx);
void rctl_webrtc_owner_input_emit_key(int page, int usage, int down,
                                      bool (*emit)(void *ctx, int page, int usage, int down),
                                      void *ctx);
// SpringBoard loss retires guest screen/input contexts; owner paths reconnect.
void rctl_webrtc_guest_input_unavailable(void);
// Forwards only a local browser's `answer` and `candidate`.
void rctl_webrtc_handle_local_signal(const char *id, const char *browser_json);

#ifdef __cplusplus
}
#endif
