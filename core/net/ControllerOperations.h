#pragma once
// Bridge side of the native controller operations channel
// (protocol/controller-operations-v1.md). The owner is the relay-created
// session id and the scopes are the protected open envelope's device scopes;
// neither comes from the controller's RPC payload. A controller's screen and
// camera PeerConnections are separate sessions with separate leases; with a
// relay-attested identity they share one principal for exclusive resources.
#include <stddef.h>
#include <stdbool.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

// True while the session exists, is a lease-bound scoped controller session
// with an operations channel, and its authorization lease is current.
bool rctl_webrtc_controller_operations_current(const char *owner);

// Controller identity v1 (protocol/signaling-v1.md). Copies the session's
// relay-attested controller principal into `out` (NUL-terminated). The screen
// and camera sessions one controller opened under one grant revision, through
// one relay connection, share it, and it owns their camera control and
// recordings. False when the open
// carried no identity (the session then owns them alone), the session is
// unknown, or `size` is too small. Known from the session's start until its
// end is confirmed.
bool rctl_webrtc_controller_principal(const char *owner, char *out, size_t size);
// False while another published, lease-current session shares the owner's
// principal; the ending session then leaves the principal's resources to it.
// True for a session without a principal.
bool rctl_webrtc_controller_principal_last(const char *owner);
// True while another published, lease-current camera session shares the
// owner's principal. Camera control lasts only while the principal watches
// the camera; recordings stay with the principal until its last session.
bool rctl_webrtc_controller_principal_camera_live(const char *owner);

// Request/reply buffers are borrowed for the call. `reply` must be invoked
// exactly once per request, also on failure; ctx stays owned by the bridge.
typedef void (*rctl_controller_reply)(void *ctx, const char *json);
typedef void (*rctl_controller_request)(const char *owner, const char *scopes,
    const char *request, size_t len, rctl_controller_reply reply, void *ctx);
// `end` drains the session's admitted work and releases what it owns. False
// keeps retirement pending; the bridge retries and withholds its `closed` ACK.
void rctl_webrtc_set_controller_operations(rctl_controller_request request, bool (*end)(const char *owner));

// The session's controller-transfer and controller-terminal channels. They
// exist only on a lease-bound scoped controller screen session, and only once
// the dispatcher has installed these callbacks; controller-terminal also needs
// the `terminal` scope. Payloads are borrowed for the call.
enum { RCTL_CONTROLLER_TRANSFER = 0, RCTL_CONTROLLER_TERMINAL = 1 };
// Media channels a session may carry: only for rctl_webrtc_controller_channels().
enum { RCTL_CONTROLLER_AUDIO = 2, RCTL_CONTROLLER_ROOM_MIC = 3 };
typedef void (*rctl_controller_channel_message)(const char *owner, int channel,
    const uint8_t *data, size_t len, bool binary);
// The channel opened or drained below its buffered-amount threshold.
typedef void (*rctl_controller_channel_writable)(const char *owner, int channel);
void rctl_webrtc_set_controller_channels(rctl_controller_channel_message message,
    rctl_controller_channel_writable writable, size_t low_water);
// The controller closed the session's controller-transfer or
// controller-terminal channel. Called on a libdatachannel thread, possibly
// under its transport locks: it must only schedule work, never block or take
// the bridge's lock. Not called once the session's teardown has started.
typedef void (*rctl_controller_channel_closed)(const char *owner, int channel);
void rctl_webrtc_set_controller_channel_closed(rctl_controller_channel_closed closed);
// The channels the session was created with, as a mask of 1 << RCTL_CONTROLLER_*.
// A screen session of a device whose dispatcher serves the channels has
// controller-transfer (and, with `terminal`, controller-terminal), and `audio`
// and `room-mic` with `audio.listen`; a camera session has none of them. A
// transfer or terminal channel the controller has closed is left out.
unsigned rctl_webrtc_controller_channels(const char *owner);
// Fenced like replies: false once the session is retired or expired, or the
// channel is not open. Never blocks on the peer, and refuses to queue once the
// peer stops reading (more than 1 MiB above the transport's own buffer).
bool rctl_webrtc_controller_channel_send(const char *owner, int channel,
    const void *data, size_t len, bool binary);
// Bytes queued in the channel; SIZE_MAX while it cannot send.
size_t rctl_webrtc_controller_channel_buffered(const char *owner, int channel);

// Per-session Talk route of a controller session (RCTL_TALK_*); -1 returns it
// to the device-wide route. False when the session cannot use Talk.
bool rctl_webrtc_controller_talk_route(const char *owner, int route);
int rctl_webrtc_controller_talk_route_get(const char *owner);

#ifdef __cplusplus
}
#endif
