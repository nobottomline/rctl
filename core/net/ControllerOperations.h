#pragma once
// Bridge side of the native controller operations channel
// (protocol/controller-operations-v1.md). The owner is the relay-created
// session id and the scopes are the protected open envelope's device scopes;
// neither comes from the controller's RPC payload.
#include <stddef.h>
#include <stdbool.h>
#ifdef __cplusplus
extern "C" {
#endif

// True while the session exists, is a lease-bound scoped controller session
// with an operations channel, and its authorization lease is current.
bool rctl_webrtc_controller_operations_current(const char *owner);

// Request/reply buffers are borrowed for the call. `reply` must be invoked
// exactly once per request, also on failure; ctx stays owned by the bridge.
typedef void (*rctl_controller_reply)(void *ctx, const char *json);
typedef void (*rctl_controller_request)(const char *owner, const char *scopes,
    const char *request, size_t len, rctl_controller_reply reply, void *ctx);
// `end` drains the session's admitted work and releases what it owns. False
// keeps retirement pending; the bridge retries and withholds its `closed` ACK.
void rctl_webrtc_set_controller_operations(rctl_controller_request request, bool (*end)(const char *owner));

// Per-session Talk route of a controller session (RCTL_TALK_*); -1 returns it
// to the device-wide route. False when the session cannot use Talk.
bool rctl_webrtc_controller_talk_route(const char *owner, int route);
int rctl_webrtc_controller_talk_route_get(const char *owner);

#ifdef __cplusplus
}
#endif
