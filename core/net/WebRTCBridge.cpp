// Device-side WebRTC bridge for rctld. Streams the capture pipeline's Annex-B
// H.264 over a real WebRTC RTP media track (not a DataChannel), so the browser
// decodes it natively in <video> with a jitter buffer + NACK. This replaces the
// earlier DataChannel video path: the H.264 RTP packetizer fragments each access
// unit into MTU-sized RTP packets, so there is no SCTP message-size limit and no
// manual chunking, and loss is repaired by NACK instead of waiting for the next
// keyframe.
//
// The device is the offerer: for every signaling session it offers one send-only
// H.264 track, then streams access units through the packetizer. RelayClient.mm
// feeds inbound `webrtc_signal` envelopes to handle_signal() and registers a
// sender for outbound offer/ICE; main.mm calls push_au() for every encoded AU.
// One libdatachannel PeerConnection per signaling session.

#include "net/WebRTCBridge.h"
#include "net/WebRTCPermissions.h"
#include "net/ControllerAuthorizationLease.h"
#include "net/GuestInputState.h"
#include "net/GuestOperations.h"
#include "net/ControllerOperations.h"
#include "net/OperationDispatch.h"
#include "protocol/ControllerOperations.generated.h"
#include <mach/mach_time.h>
#include <cstdlib>
#include "net/VirtualMicServer.h"
#include "rtc/rtc.hpp"
#include <streambuf>
#include "nlohmann/json.hpp"
#include <opus/opus.h>
#include <AudioToolbox/AudioToolbox.h>
#include <cstring>
#include <thread>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <ctime>
#include <fcntl.h>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <vector>
#include <unistd.h>

using nlohmann::json;
using std::chrono::duration;

static std::atomic<void (*)(const char *)> g_send{nullptr};
// Per-session outbound signaling override: local /ws/signal sessions route their
// offer/ICE to their own WebSocket via (fn,ctx) instead of the global relay
// sender g_send. Guarded by g_mtx.
// `relay` marks a route a relay client installed for its protected
// envelopes. Local /ws/signal routes carry only owner-trust LAN sessions:
// scoped, guest, controller-identity and authorization messages are refused
// on them, so a local peer can never hold a leased session or a principal.
struct SessionSender { void (*fn)(void *ctx, const char *json); void *ctx; bool relay = false; };
static std::map<std::string, SessionSender> g_session_send;
// An opaque number per live route owner (a relay client), so a controller
// principal is scoped to the relay connection that attested it: two relays
// that happen to use the same controller id and revision never share. A
// number is never reused, also when a new owner gets a freed address.
static std::map<void *, uint64_t> g_routeOwners;
static uint64_t g_nextRouteOwner = 1;
static std::atomic<void (*)(bool)> g_viewer_cb{nullptr};
static std::atomic<void (*)(bool)> g_camera_viewer_cb{nullptr};
static std::atomic<void (*)(void)> g_keyframe_cb{nullptr};
static std::atomic<void (*)(void)> g_camera_keyframe_cb{nullptr};
static std::atomic<bool (*)(int, int, double, double)> g_touch_cb{nullptr};
static std::atomic<bool (*)(int, int, int)> g_key_cb{nullptr};
static std::atomic<void (*)(const char *, double, int, int, int, int, double, double)> g_guest_event_cb{nullptr};
static std::atomic<bool (*)(const char *, bool)> g_guest_end_cb{nullptr};
static std::atomic<rctl_pointer_request> g_pointer_cb{nullptr};
static std::atomic<rctl_guest_request> g_guest_request_cb{nullptr};
static std::atomic<bool (*)(const char *)> g_guest_operations_end{nullptr};
static std::atomic<void (*)(const char *, double)> g_guest_operations_renew{nullptr};
extern "C" void rctl_webrtc_set_guest_operations(rctl_guest_request request,
    bool (*end)(const char *), void (*renew)(const char *, double)) {
    g_guest_request_cb.store(request, std::memory_order_release);
    g_guest_operations_end.store(end, std::memory_order_release);
    g_guest_operations_renew.store(renew, std::memory_order_release);
}
static std::atomic<rctl_controller_request> g_controller_request_cb{nullptr};
static std::atomic<bool (*)(const char *)> g_controller_operations_end{nullptr};
extern "C" void rctl_webrtc_set_controller_operations(rctl_controller_request request, bool (*end)(const char *)) {
    g_controller_request_cb.store(request, std::memory_order_release);
    g_controller_operations_end.store(end, std::memory_order_release);
}
static std::atomic<rctl_controller_channel_message> g_controller_channel_message{nullptr};
static std::atomic<rctl_controller_channel_writable> g_controller_channel_writable{nullptr};
static std::atomic<rctl_controller_channel_closed> g_controller_channel_closed{nullptr};
extern "C" void rctl_webrtc_set_controller_channel_closed(rctl_controller_channel_closed closed) {
    g_controller_channel_closed.store(closed, std::memory_order_release);
}
static std::atomic<size_t> g_controller_channel_low_water{64 * 1024};
extern "C" void rctl_webrtc_set_controller_channels(rctl_controller_channel_message message,
    rctl_controller_channel_writable writable, size_t low_water) {
    g_controller_channel_low_water.store(low_water, std::memory_order_release);
    g_controller_channel_writable.store(writable, std::memory_order_release);
    g_controller_channel_message.store(message, std::memory_order_release);
}
static std::mutex g_mtx;
static std::condition_variable g_authWatchCv;

static double authorization_now() {
    static const mach_timebase_info_data_t base = [] { mach_timebase_info_data_t v; mach_timebase_info(&v); return v; }();
    return (double)mach_continuous_time() * base.numer / base.denom / 1e9;
}
struct AuthorizedOpen {
    std::shared_ptr<rctl::ControllerAuthorizationLease> lease;
    json payload;
    bool guest = false;
    // Controller identity v1: the relay-attested principal of a native
    // controller open, or empty (the session owns its resources alone).
    std::string principal;
    bool opened = false;
};
static std::map<std::string, AuthorizedOpen> g_authorizations;
static void authorization_tick(double now);

static bool authorized(const std::shared_ptr<rctl::ControllerAuthorizationLease> &lease) {
    if (!lease) return true; // LAN and the authenticated admin browser.
    std::lock_guard<std::mutex> lk(g_mtx);
    return lease->authorized(authorization_now());
}

struct Session {
    // Drains in-flight media sends before retirement is acknowledged. Never
    // take this gate while holding g_mtx or while detaching callbacks.
    std::mutex sendGate;
    // libdatachannel hands the offer out before setLocalDescription() has
    // started ICE gathering, and libjuice must not take a remote description
    // while gathering starts. The offer holds this until setLocalDescription()
    // returns; the answer and candidates take it, whatever thread they arrive on.
    std::mutex negotiation;
    std::shared_ptr<rctl::ControllerAuthorizationLease> lease;
    std::shared_ptr<rtc::PeerConnection> pc;
    std::shared_ptr<rtc::Track> track;
    bool camera = false;
    std::shared_ptr<rctl::GuestInputState> guestInput;
    std::string id;
    std::shared_ptr<rtc::DataChannel> audioDc;
    std::shared_ptr<rtc::DataChannel> control;
    std::shared_ptr<rtc::DataChannel> pointer;
    std::shared_ptr<rtc::DataChannel> pointerMotion;
    std::shared_ptr<rtc::DataChannel> filesDc;
    // Generation id of the files channel, handed to the daemon as its opaque
    // sender token. An id that is retired on close cannot be confused with a
    // later channel, unlike a pointer whose address may be reused.
    uint64_t filesId = 0;
    std::shared_ptr<rtc::DataChannel> guestOperations;
    // Scoped native controller operations (controller-operations v1). Lease-bound
    // controller screen and camera sessions have one; its scopes come from the
    // protected open envelope.
    std::shared_ptr<rtc::DataChannel> controllerOperations;
    // controller-transfer v2 and, with the terminal scope, controller-terminal
    // v1. Set before the session is published and never replaced.
    std::shared_ptr<rtc::DataChannel> controllerTransfer;
    std::shared_ptr<rtc::DataChannel> controllerTerminal;
    // Bits (1 << RCTL_CONTROLLER_*) set from onClosed/onError without taking
    // g_mtx: libdatachannel's isClosed() does not cover onError.
    std::atomic<unsigned> controllerClosedChannels{0};
    std::string controllerScopes;
    // The relay-attested controller principal shared with the same
    // controller's other session (screen or camera), or empty. Set before the
    // session is published and never changed.
    std::string controllerPrincipal;
    // -1 follows the device-wide Talk route; a controller may choose its own.
    std::atomic<int> controllerTalkRoute{-1};
    // Audio sends are fenced separately from sendGate: the room microphone is
    // pushed from a realtime render callback that must not wait behind Talk
    // playback. destroy_session sets mediaRetired (under g_mtx) and then takes
    // audioGate, so no audio packet leaves after retirement is confirmed.
    std::mutex audioGate;
    std::atomic<bool> mediaRetired{false};
    bool guest = false;
    std::atomic<int> talkRoute{0};
    bool talkSpeaker = false, talkVirtualMic = false;
    bool inputText = false;
    std::shared_ptr<rtc::DataChannel> micIn;
    std::shared_ptr<rtc::DataChannel> roomMic;
    // Non-guest held contacts/keys on this session's `control` channel
    // (guarded by g_mtx), released on control-channel close or teardown so
    // disconnect/revocation never leaves touches or keys stuck in SpringBoard.
    std::map<int, std::pair<double, double>> ownerContacts;
    std::set<std::pair<int, int>> ownerKeys;
    bool ownerInputReleaseQueued = false;
    std::shared_ptr<rtc::DataChannel> stateDc;
};
static std::map<std::string, std::shared_ptr<Session>> g_sessions;
static std::vector<std::weak_ptr<Session>> g_ownerInputReleasePending;
static std::condition_variable g_ownerInputReleaseCv;
// Serializes non-guest touch/key ownership checks + callback emission across
// `control->onMessage` and `release_owner_input`, so a delayed release from a
// closing session can never reorder after a new `down` from another session.
// Lock order: always acquire g_ownerInputEmitMtx BEFORE g_mtx.
static std::mutex g_ownerInputEmitMtx;
static std::string g_guestInputOwner;
static std::set<std::string> g_guestRetiring;
static std::set<std::string> g_guestOperationsRetiring;
// Controller operations whose drain or resource release is unconfirmed. Like
// guest operations, a session listed here cannot be acknowledged as closed.
static std::set<std::string> g_controllerOperationsRetiring;
static std::map<std::string, unsigned> g_operationsDestroying;
// The relay asked to close these ids and was answered `close`: teardown was
// still running or unconfirmed. The watchdog sends `closed` once it is done.
static std::set<std::string> g_closedOwed;
// The device retired these ids on its own (expiry, terminal PeerConnection,
// SpringBoard loss) while cleanup was still running or unconfirmed. Because
// the relay treats a device-initiated `close` as confirmed cleanup, the device
// withholds `close` until teardown, operations cleanup and any guest-input
// fence have succeeded (unless the relay sends `close` first, which moves the
// id to `g_closedOwed`, or the transport drops).
static std::set<std::string> g_closePending;
// The relay unrouted these ids while their `closed` (or deferred `close`) was
// still pending. Their route stays until it is sent (or the transport drops).
static std::set<std::string> g_unrouteAfterClosed;
static bool has_pending_cleanup_locked(const std::string &id) {
    return g_operationsDestroying.count(id) || g_sessions.count(id) ||
           g_guestRetiring.count(id) || g_guestOperationsRetiring.count(id) ||
           g_controllerOperationsRetiring.count(id);
}
// Controller principals of published controller sessions, kept until the
// session's end is confirmed: the device adapter resolves an ending session's
// principal to release what it owns, or leave it to the principal's other live
// session.
static std::map<std::string, std::string> g_controllerPrincipals;
// After a confirmed controller end. A successor published under the same id
// keeps its own entry.
static void forget_controller_principal_locked(const std::string &id) {
    if (!g_sessions.count(id)) g_controllerPrincipals.erase(id);
}
// Bytes a controller-transfer/-terminal send may find queued above the
// transport's own buffer; beyond it the message is dropped, never queued.
static constexpr size_t kControllerChannelQueueBytes = 1u << 20;
extern "C" bool rctl_webrtc_guest_operations_current(const char *owner) {
    std::lock_guard<std::mutex> lock(g_mtx);
    auto it=g_sessions.find(owner?owner:"");
    return it!=g_sessions.end() && it->second->guest && it->second->lease && it->second->lease->authorized(authorization_now());
}
extern "C" bool rctl_webrtc_controller_operations_current(const char *owner) {
    std::lock_guard<std::mutex> lock(g_mtx);
    auto it = g_sessions.find(owner ? owner : "");
    return it != g_sessions.end() && !it->second->guest && it->second->controllerOperations &&
           it->second->lease && it->second->lease->authorized(authorization_now());
}
extern "C" bool rctl_webrtc_controller_principal(const char *owner, char *out, size_t size) {
    if (!owner || !out || !size) return false;
    std::lock_guard<std::mutex> lock(g_mtx);
    auto it = g_controllerPrincipals.find(owner);
    if (it == g_controllerPrincipals.end() || it->second.size() >= size) return false;
    memcpy(out, it->second.c_str(), it->second.size() + 1);
    return true;
}
// Every ending session is out of g_sessions or lease-retired before its end
// runs, so of two sessions of one principal that end together, the later end
// sees no live sibling and releases.
extern "C" bool rctl_webrtc_controller_principal_last(const char *owner) {
    std::lock_guard<std::mutex> lock(g_mtx);
    auto it = g_controllerPrincipals.find(owner ? owner : "");
    if (it == g_controllerPrincipals.end()) return true;
    const double now = authorization_now();
    for (const auto &entry : g_sessions) {
        const Session &other = *entry.second;
        if (entry.first != it->first && other.controllerPrincipal == it->second && other.lease && other.lease->authorized(now))
            return false;
    }
    return true;
}
// Another live session of this session's principal is a camera session: the
// principal still watches the camera it may control.
extern "C" bool rctl_webrtc_controller_principal_camera_live(const char *owner) {
    std::lock_guard<std::mutex> lock(g_mtx);
    auto it = g_controllerPrincipals.find(owner ? owner : "");
    if (it == g_controllerPrincipals.end()) return false;
    const double now = authorization_now();
    for (const auto &entry : g_sessions) {
        const Session &other = *entry.second;
        if (entry.first != it->first && other.camera && other.controllerPrincipal == it->second && other.lease &&
            other.lease->authorized(now))
            return true;
    }
    return false;
}
static double g_ownerInputBusyUntil = 0;
static std::set<int> g_ownerContacts;
static std::set<std::pair<int,int>> g_ownerKeys;
// Contacts and HID keys currently held by non-WebRTC (HTTP/REST) owner input,
// guarded by g_mtx, so a closing WebRTC session never emits `up` for an input
// still held by an HTTP/LAN client.
static std::set<int> g_externalOwnerContacts;
static std::set<std::pair<int,int>> g_externalOwnerKeys;
// Permanent retirement during real session teardown: fences SpringBoard via
// RCTL_MSG_GUEST_END / RCTL_Q_GUEST_END and marks the session retiring so
// `closed` is acknowledged only after held input is confirmed released.
static void release_guest_input_locked(const std::shared_ptr<Session> &session) {
    if (!session || !session->guestInput) return;
    g_guestRetiring.insert(session->id);
    g_authWatchCv.notify_one();
    if (auto endCb = g_guest_end_cb.load(std::memory_order_acquire)) (void)endCb(session->id.c_str(), false);
    session->guestInput->release([](int,int,double,double){}, [](int,int,int){});
    if (g_guestInputOwner == session->id) g_guestInputOwner.clear();
}
// Temporary preemption when owner input takes priority over a live guest
// session: releases only this guest's held touches/keys through the normal
// guest-input IPC stream without retiring, tombstoning, or closing the session.
static void preempt_guest_input_locked(const std::shared_ptr<Session> &session, double now) {
    if (!session || !session->guestInput) return;
    auto eventCb = g_guest_event_cb.load(std::memory_order_acquire);
    const bool forward = eventCb && session->lease && session->lease->authorized(now);
    const double deadline = forward ? session->lease->expiresAt : 0;
    const std::string &id = session->id;
    session->guestInput->releaseHeld(
        [&](int phase, int finger, double x, double y) {
            if (forward) eventCb(id.c_str(), deadline, 0, phase, finger, 0, x, y);
        },
        [&](int page, int usage, int down) {
            if (forward) eventCb(id.c_str(), deadline, 1, page, usage, down, 0, 0);
        });
    session->guestInput->feedbackAt = now;
    if (g_guestInputOwner == id) g_guestInputOwner.clear();
}
// A successful exact-generation IPC fence also proves earlier queued guest
// releases. Snapshot before issuing it: concurrent later retirements remain pending.
static bool guest_input_fence(const std::string &id) {
    std::vector<std::string> pending;
    { std::lock_guard<std::mutex> lk(g_mtx); pending.assign(g_guestRetiring.begin(), g_guestRetiring.end()); }
    auto endCb = g_guest_end_cb.load(std::memory_order_acquire);
    if (!endCb || !endCb(id.c_str(), true)) return false;
    { std::lock_guard<std::mutex> lk(g_mtx); for (const auto &owner : pending) g_guestRetiring.erase(owner); }
    return true;
}
extern "C" void rctl_webrtc_owner_input_override(void) {
    std::shared_ptr<Session> preempted;
    {
        std::lock_guard<std::mutex> lk(g_mtx);
        const double now = authorization_now();
        g_ownerInputBusyUntil = now + 2;
        auto it = g_sessions.find(g_guestInputOwner);
        if (it != g_sessions.end() && it->second && it->second->guestInput) {
            preempt_guest_input_locked(it->second, now);
            if (it->second->stateDc) preempted = it->second;
        }
    }
    if (preempted) {
        std::lock_guard<std::mutex> gate(preempted->sendGate);
        if (authorized(preempted->lease) && preempted->stateDc) {
            try {
                if (preempted->stateDc->isOpen() && preempted->stateDc->bufferedAmount() < 4096) {
                    preempted->stateDc->send(std::string("{\"input_busy\":true}"));
                }
            } catch (...) {}
        }
    }
}
extern "C" void rctl_webrtc_owner_input_event(int kind, int a, int b, int c) {
    rctl_webrtc_owner_input_override();
    std::lock_guard<std::mutex> lk(g_mtx);
    if (kind == 0 && b >= 0 && b <= 10) {
        if (a == 0 || a == 1) {
            g_ownerContacts.insert(b);
        } else if (a == 2) {
            bool held = g_externalOwnerContacts.count(b) != 0;
            for (const auto &other : g_sessions) {
                if (held) break;
                if (other.second && other.second->ownerContacts.count(b)) held = true;
            }
            if (!held) g_ownerContacts.erase(b);
        }
    } else if (kind == 1 && a >= 0 && a <= 0xFFFF && b >= 0 && b <= 0xFFFF &&
               a != 0xF0 && a != 0xF1 && a != 0xF2) {
        const std::pair<int, int> key{a, b};
        if (c == 1) {
            if (g_ownerKeys.size() < 256) g_ownerKeys.insert(key);
        } else if (c == 0) {
            bool held = g_externalOwnerKeys.count(key) != 0;
            for (const auto &other : g_sessions) {
                if (held) break;
                if (other.second && other.second->ownerKeys.count(key)) held = true;
            }
            if (!held) g_ownerKeys.erase(key);
        }
    }
}

extern "C" void rctl_webrtc_owner_input_emit_touch(int phase, int finger, double x, double y,
                                                   bool (*emit)(void *ctx, int phase, int finger, double x, double y),
                                                   void *ctx) {
    rctl_webrtc_owner_input_override();
    std::lock_guard<std::mutex> emitLk(g_ownerInputEmitMtx);
    if (phase == 2) {
        bool heldBySession = false;
        if (finger >= 0 && finger <= 10) {
            std::lock_guard<std::mutex> lk(g_mtx);
            g_externalOwnerContacts.erase(finger);
            for (const auto &other : g_sessions) {
                if (other.second && other.second->ownerContacts.count(finger)) {
                    heldBySession = true;
                    break;
                }
            }
            if (!heldBySession) g_ownerContacts.erase(finger);
        }
        if (!heldBySession && emit) (void)emit(ctx, phase, finger, x, y);
        return;
    }
    const bool sent = emit ? emit(ctx, phase, finger, x, y) : true;
    if (sent && finger >= 0 && finger <= 10 && (phase == 0 || phase == 1)) {
        std::lock_guard<std::mutex> lk(g_mtx);
        g_externalOwnerContacts.insert(finger);
        g_ownerContacts.insert(finger);
    }
}

extern "C" void rctl_webrtc_owner_input_emit_key(int page, int usage, int down,
                                                 bool (*emit)(void *ctx, int page, int usage, int down),
                                                 void *ctx) {
    rctl_webrtc_owner_input_override();
    std::lock_guard<std::mutex> emitLk(g_ownerInputEmitMtx);
    const bool releasable = (page >= 0 && page <= 0xFFFF && usage >= 0 && usage <= 0xFFFF &&
                             page != 0xF0 && page != 0xF1 && page != 0xF2);
    if (releasable && down == 0) {
        bool heldBySession = false;
        {
            std::lock_guard<std::mutex> lk(g_mtx);
            const std::pair<int, int> key{page, usage};
            g_externalOwnerKeys.erase(key);
            for (const auto &other : g_sessions) {
                if (other.second && other.second->ownerKeys.count(key)) {
                    heldBySession = true;
                    break;
                }
            }
            if (!heldBySession) g_ownerKeys.erase(key);
        }
        if (!heldBySession && emit) (void)emit(ctx, page, usage, down);
        return;
    }
    if (releasable && down == 2) {
        bool heldByAnyone = false;
        {
            std::lock_guard<std::mutex> lk(g_mtx);
            const std::pair<int, int> key{page, usage};
            heldByAnyone = g_externalOwnerKeys.count(key) != 0;
            for (const auto &other : g_sessions) {
                if (heldByAnyone) break;
                if (other.second && other.second->ownerKeys.count(key)) heldByAnyone = true;
            }
        }
        if (!heldByAnyone && emit) (void)emit(ctx, page, usage, down);
        return;
    }
    const bool sent = emit ? emit(ctx, page, usage, down) : true;
    if (sent && releasable && down == 1) {
        std::lock_guard<std::mutex> lk(g_mtx);
        const std::pair<int, int> key{page, usage};
        if (g_externalOwnerKeys.size() < 256) g_externalOwnerKeys.insert(key);
        if (g_ownerKeys.size() < 256) g_ownerKeys.insert(key);
    }
}

// Open send tracks across all sessions (one browser may watch per session).
static std::vector<std::shared_ptr<rtc::Track>> g_tracks;
static std::vector<std::shared_ptr<rtc::Track>> g_camera_tracks;
// An audio target pairs an open channel with its session, so every packet is
// checked against that session's lease and retirement fence.
struct AudioTarget {
    std::shared_ptr<Session> session;
    std::shared_ptr<rtc::DataChannel> channel;
};
static std::vector<AudioTarget> g_audio_dcs;
// Room-mic (listen to the iPad mic): device->browser over its own channel + its own
// Opus encoder, kept separate from the system-output "audio" path.
static std::vector<AudioTarget> g_microom_dcs;
static std::vector<std::shared_ptr<rtc::DataChannel>> g_state_dcs;
// Atomic mirror counts updated under g_mtx so hot media paths return lock-free
// with zero allocations when no WebRTC subscriber is attached.
static std::atomic<size_t> g_screen_track_count{0};
static std::atomic<size_t> g_camera_track_count{0};
static std::atomic<size_t> g_audio_dc_count{0};
static std::atomic<size_t> g_microom_dc_count{0};
static uint8_t g_orientation = 1;
// Shared screen encoder profile, published on the state channel once known.
struct QualityState { bool known = false; int fps = 0; double scale = 0; int bitrate = 0; };
static QualityState g_quality;
// Complete state message; the iOS decoder bounds it to 256 bytes. Under g_mtx.
static std::string state_message_locked() {
    json message = {{"v", 1}, {"orientation", g_orientation}};
    if (g_quality.known)
        message["quality"] = {{"scale", g_quality.scale}, {"fps", g_quality.fps}, {"bitrate", g_quality.bitrate}};
    return message.dump();
}
static OpusEncoder *g_micEnc = nullptr;
static std::vector<int16_t> g_micPcm;
static size_t g_micPcm_off = 0;
// File transfer rides its own reliable+ordered "files" DataChannel (P2P, so it
// bypasses the relay's body cap and streams any size). Each session's channel is
// registered under a generation id; the daemon replies to the id that sent the
// request, so a second session can never receive another session's bytes.
// The registry has its own lock: the daemon polls it for backpressure while
// streaming, and must not contend with g_mtx on the media path.
static std::mutex g_files_mtx;
static std::map<uint64_t, std::weak_ptr<rtc::DataChannel>> g_files_channels;  // guarded by g_files_mtx
static uint64_t g_next_files_id = 1;  // 0 is never a valid token; guarded by g_files_mtx
static std::atomic<void (*)(const uint8_t *, size_t, int, void *)> g_files_cb{nullptr};
static std::chrono::steady_clock::time_point g_lastPli{};
static std::chrono::steady_clock::time_point g_lastCameraPli{};

// Opus encoder for the captured 48kHz PCM. Single-threaded (only push_audio
// touches it), so it needs no lock; only g_audio_dcs (the open audio channels)
// is shared and guarded by g_mtx.
static OpusEncoder *g_opus = nullptr;
static int g_opus_channels = 0;
static std::vector<int16_t> g_pcm;     // interleaved s16 accumulator
static size_t g_pcm_off = 0;

static void wlog(const std::string &m) {
    int fd = open("/tmp/rctld.log", O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
    if (fd < 0) return;
    char buf[512];
    int n = snprintf(buf, sizeof(buf), "[%ld pid=%d] [webrtc] %.*s\n",
                     (long)time(NULL), (int)getpid(), 440, m.c_str());
    if (n > 0) {
        size_t len = (size_t)n < sizeof(buf) ? (size_t)n : sizeof(buf) - 1;
        ssize_t ignored = write(fd, buf, len);
        (void)ignored;
    }
    close(fd);
}

static SessionSender take_sender_locked(const std::string &id) {
    auto it = g_session_send.find(id);
    if (it != g_session_send.end()) return it->second;
    return SessionSender{nullptr, nullptr, false};
}

static void dispatch_signal(const SessionSender &sender, const std::string &id, const std::string &kind, const json &payload) {
    json m = {{"type", "webrtc_signal"}, {"id", id}, {"kind", kind}};
    if (!payload.is_null()) m["payload"] = payload;
    std::string s = m.dump();
    if (sender.fn) sender.fn(sender.ctx, s.c_str());
    else if (auto sendCb = g_send.load(std::memory_order_acquire)) sendCb(s.c_str());
}

static void send_signal(const std::string &id, const std::string &kind, const json &payload) {
    // Route to the session's own sender (local /ws/signal) if registered, else the
    // global relay sender. Copy the target under the lock, then call it unlocked
    // (the sender may block on a socket write).
    SessionSender sender;
    {
        std::lock_guard<std::mutex> lk(g_mtx);
        sender = take_sender_locked(id);
    }
    dispatch_signal(sender, id, kind, payload);
}

// A PLI/FIR from the browser asks for an intra frame (it lost reference frames
// it can't recover via NACK). Force the encoder to emit a keyframe via the
// daemon. Debounced hard (1s): browsers send PLI in bursts until a keyframe
// arrives, and -- critically -- the single shared encoder broadcasts every
// keyframe to ALL tracks, so a lossy viewer (e.g. a relayed iPhone) requesting
// keyframes would otherwise storm huge intra frames onto every other viewer
// (collapsing the healthy LAN Mac too). NACK still repairs ordinary loss fast;
// PLI is only the unrecoverable-loss fallback, so a long window is cheap.
static void request_keyframe(bool camera) {
    void (*cb)(void) = camera ? g_camera_keyframe_cb.load(std::memory_order_acquire)
                              : g_keyframe_cb.load(std::memory_order_acquire);
    if (!cb) return;
    auto now = std::chrono::steady_clock::now();
    {
        std::lock_guard<std::mutex> lk(g_mtx);
        auto &last = camera ? g_lastCameraPli : g_lastPli;
        if (now - last < std::chrono::milliseconds(1000)) return;
        last = now;
    }
    wlog(std::string(camera ? "camera" : "screen") + " PLI -> force keyframe");
    cb();
}

// Drop a session's track from the active send list when its connection dies (ICE
// disconnected/failed/closed). Otherwise a viewer that vanishes without a clean
// "close" leaves a zombie track that push_au keeps feeding, and -- worse -- the
// track list never empties, so a fresh viewer isn't seen as the "first" and the
// daemon never re-applies the remote encode profile. Idempotent with onClosed.
static void retire_track(const std::string &id) {
    bool lastGone = false;
    bool camera = false;
    {
        std::lock_guard<std::mutex> lk(g_mtx);
        auto it = g_sessions.find(id);
        if (it == g_sessions.end() || !it->second->track) return;
        camera = it->second->camera;
        rtc::Track *tptr = it->second->track.get();
        auto &tracks = camera ? g_camera_tracks : g_tracks;
        size_t before = tracks.size();
        tracks.erase(std::remove_if(tracks.begin(), tracks.end(),
                          [tptr](const std::shared_ptr<rtc::Track> &t) { return t.get() == tptr; }),
                       tracks.end());
        (camera ? g_camera_track_count : g_screen_track_count).store(tracks.size(), std::memory_order_release);
        lastGone = (before > 0 && tracks.empty());
    }
    auto viewerCb = camera ? g_camera_viewer_cb.load(std::memory_order_acquire)
                           : g_viewer_cb.load(std::memory_order_acquire);
    if (lastGone && viewerCb) viewerCb(false);
}

// Build the libdatachannel ICE config from the RTCIceServer list the relay mints
// (STUN + short-lived TURN creds). STUN URLs go through the url parser; TURN URLs
// can't (our username is "<expiry>:<session>", and the colon breaks the
// user:pass@host url form), so parse host/port/transport and pass the credential
// explicitly. Without this the device only has host candidates (same-LAN reach).
static void add_ice_servers(rtc::Configuration &config, const json &arr) {
    if (!arr.is_array()) return;
    for (const auto &entry : arr) {
        if (!entry.contains("urls") || !entry["urls"].is_array()) continue;
        std::string user = entry.value("username", "");
        std::string cred = entry.value("credential", "");
        for (const auto &u : entry["urls"]) {
            std::string url = u.get<std::string>();
            try {
                if (url.rfind("stun:", 0) == 0) {
                    config.iceServers.emplace_back(url);
                } else if (url.rfind("turn:", 0) == 0 || url.rfind("turns:", 0) == 0) {
                    bool tls = url.rfind("turns:", 0) == 0;
                    std::string rest = url.substr(url.find(':') + 1);  // host:port[?transport=x]
                    std::string transport = "udp";
                    auto q = rest.find('?');
                    if (q != std::string::npos) {
                        std::string query = rest.substr(q + 1);
                        rest = rest.substr(0, q);
                        auto tp = query.find("transport=");
                        if (tp != std::string::npos) transport = query.substr(tp + 10);
                    }
                    auto colon = rest.rfind(':');
                    if (colon == std::string::npos) continue;
                    std::string host = rest.substr(0, colon);
                    uint16_t port = (uint16_t)std::stoi(rest.substr(colon + 1));
                    auto rt = tls ? rtc::IceServer::RelayType::TurnTls
                            : (transport == "tcp" ? rtc::IceServer::RelayType::TurnTcp
                                                  : rtc::IceServer::RelayType::TurnUdp);
                    config.iceServers.emplace_back(host, port, user, cred, rt);
                }
            } catch (...) {}
        }
    }
    wlog("ice servers configured: " + std::to_string(config.iceServers.size()));
}

// Tear a WebRTC session down WITHOUT racing its own callbacks. libdatachannel
// fires track/channel/PC onClosed handlers from its worker threads; if we drop
// the last shared_ptr (destroying the Track) while such a handler is mid-flight,
// the handler's captured state (e.g. the std::string `id`) is freed under it ->
// use-after-free. That SIGSEGV crash-looped rctld and wedged the whole device on
// viewer disconnect. resetCallbacks() blocks until any in-flight handler returns
// and detaches all of them, so the destruction that follows can't race a handler
// (and the Track destructor's own triggerClosed() then invokes an empty callback).
// MUST be called WITHOUT g_mtx held: an in-flight onClosed takes g_mtx, so holding
// it here would deadlock resetCallbacks().
[[maybe_unused]] static void mic_teardown();
static void mic_teardown_owner(const std::string &owner);
// Removes a published session and claims its destroying slot in the same
// g_mtx critical section, so a `close` that arrives before destroy_session()
// starts already sees the id as being torn down. Pass the result to
// destroy_session(..., true), which releases the slot after pc->close().
static std::shared_ptr<Session> take_session_locked(std::map<std::string, std::shared_ptr<Session>>::iterator it) {
    ++g_operationsDestroying[it->first];
    auto session = std::move(it->second);
    g_sessions.erase(it);
    return session;
}
// Releases held non-guest touches and HID keys owned by `session`. Idempotent
// across deferred control-channel close and full session teardown. MUST be
// called WITHOUT g_mtx held.
static void release_owner_input(const std::shared_ptr<Session> &session) {
    if (!session || session->guest) return;
    std::lock_guard<std::mutex> emitLk(g_ownerInputEmitMtx);
    struct ReleasedContact { int finger; double x, y; };
    std::vector<ReleasedContact> releaseContacts;
    std::vector<std::pair<int, int>> releaseKeys;
    {
        std::lock_guard<std::mutex> lk(g_mtx);
        if (session->ownerContacts.empty() && session->ownerKeys.empty()) return;
        for (const auto &entry : session->ownerContacts) {
            bool heldElsewhere = g_externalOwnerContacts.count(entry.first) != 0;
            for (const auto &other : g_sessions) {
                if (heldElsewhere) break;
                if (other.second && other.second.get() != session.get() &&
                    other.second->ownerContacts.count(entry.first)) {
                    heldElsewhere = true;
                    break;
                }
            }
            if (!heldElsewhere) {
                g_ownerContacts.erase(entry.first);
                releaseContacts.push_back({entry.first, entry.second.first, entry.second.second});
            }
        }
        session->ownerContacts.clear();
        for (const auto &key : session->ownerKeys) {
            bool heldElsewhere = g_externalOwnerKeys.count(key) != 0;
            for (const auto &other : g_sessions) {
                if (heldElsewhere) break;
                if (other.second && other.second.get() != session.get() &&
                    other.second->ownerKeys.count(key)) {
                    heldElsewhere = true;
                    break;
                }
            }
            if (!heldElsewhere) {
                g_ownerKeys.erase(key);
                releaseKeys.push_back(key);
            }
        }
        session->ownerKeys.clear();
    }
    if (!releaseContacts.empty()) {
        if (auto touchCb = g_touch_cb.load(std::memory_order_acquire)) {
            for (const auto &c : releaseContacts) touchCb(2, c.finger, c.x, c.y);
        }
    }
    if (!releaseKeys.empty()) {
        if (auto keyCb = g_key_cb.load(std::memory_order_acquire)) {
            for (const auto &k : releaseKeys) keyCb(k.first, k.second, 0);
        }
    }
}

// Dedicated worker for deferred owner-input release when only `control` closes.
// Runs independently of `rctl_webrtc_set_sender` so LAN-only sessions without a
// configured relay also release held touches/keys immediately without waiting
// for full session teardown.
static void ensure_owner_input_release_worker() {
    static std::once_flag started;
    std::call_once(started, [] {
        std::thread([] {
            for (;;) {
                std::vector<std::shared_ptr<Session>> batch;
                {
                    std::unique_lock<std::mutex> lk(g_mtx);
                    g_ownerInputReleaseCv.wait(lk, [] { return !g_ownerInputReleasePending.empty(); });
                    for (const auto &weak : g_ownerInputReleasePending) {
                        if (auto s = weak.lock()) {
                            s->ownerInputReleaseQueued = false;
                            batch.push_back(std::move(s));
                        }
                    }
                    g_ownerInputReleasePending.clear();
                }
                for (const auto &s : batch) release_owner_input(s);
            }
        }).detach();
    });
}

static void destroy_session(std::shared_ptr<Session> dead, bool claimed = false) {
    if (!dead) return;
    auto opsEnd = g_guest_operations_end.load(std::memory_order_acquire);
    const bool needsOpsEnd = (dead->guest && opsEnd != nullptr);
    auto controllerEnd = g_controller_operations_end.load(std::memory_order_acquire);
    const bool needsControllerEnd = (dead->controllerOperations && controllerEnd != nullptr);
    struct DestroyingGuard {
        const std::string &id;
        bool active = false;
        bool guestDrained = true;
        bool controllerDrained = true;
        void finish() {
            if (!active) return;
            active = false;
            std::lock_guard<std::mutex> lk(g_mtx);
            auto dit = g_operationsDestroying.find(id);
            if (dit != g_operationsDestroying.end() && --dit->second == 0) g_operationsDestroying.erase(dit);
            if (guestDrained) g_guestOperationsRetiring.erase(id);
            if (controllerDrained) {
                g_controllerOperationsRetiring.erase(id);
                forget_controller_principal_locked(id);
            }
            if (!guestDrained || !controllerDrained || g_guestRetiring.count(id) || g_closedOwed.count(id) || g_closePending.count(id)) {
                g_authWatchCv.notify_one();
            }
        }
        ~DestroyingGuard() { finish(); }
    } destroyingGuard{dead->id};
    {
        std::lock_guard<std::mutex> lk(g_mtx);
        // Every teardown holds a destroying slot until pc->close(), whether or
        // not it has operations to end. Callers that unpublished the session
        // claimed it together with the removal (take_session_locked); mark
        // operations retiring BEFORE releasing guest input (which wakes
        // g_authWatchCv), so authorization_tick() cannot emit a premature
        // "closed" ack before resetCallbacks() and the end callbacks finish.
        if (needsOpsEnd) g_guestOperationsRetiring.insert(dead->id);
        if (needsControllerEnd) g_controllerOperationsRetiring.insert(dead->id);
        if (!claimed) ++g_operationsDestroying[dead->id];
        destroyingGuard.active = true;
        release_guest_input_locked(dead);
    }
    if (dead->guestOperations) dead->guestOperations->resetCallbacks();
    // No request or frame can enter the controller dispatcher once these return.
    if (dead->controllerOperations) dead->controllerOperations->resetCallbacks();
    if (dead->controllerTransfer) dead->controllerTransfer->resetCallbacks();
    if (dead->controllerTerminal) dead->controllerTerminal->resetCallbacks();
    if (needsOpsEnd) destroyingGuard.guestDrained = opsEnd(dead->id.c_str());
    if (needsControllerEnd) destroyingGuard.controllerDrained = controllerEnd(dead->id.c_str());
    // The destroying mark stays until the end of teardown: `closed` must not
    // be acknowledged while media is still retiring or the PeerConnection open.
    if (dead->control) dead->control->resetCallbacks();
    release_owner_input(dead);
    if (dead->pointer) dead->pointer->resetCallbacks();
    if (dead->pointerMotion) dead->pointerMotion->resetCallbacks();
    if (dead->filesDc) dead->filesDc->resetCallbacks();
    if (dead->filesId) {
        std::lock_guard<std::mutex> lk(g_files_mtx);
        g_files_channels.erase(dead->filesId);
    }
    if (dead->audioDc) dead->audioDc->resetCallbacks();
    if (dead->micIn)   dead->micIn->resetCallbacks();
    if (dead->roomMic) dead->roomMic->resetCallbacks();
    if (dead->stateDc) dead->stateDc->resetCallbacks();
    if (dead->track)   dead->track->resetCallbacks();
    if (dead->pc)      dead->pc->resetCallbacks();
    // Purge from the global send lists; the onClosed that normally does this is
    // now detached. Recompute the viewer count so capture stops only if this was
    // the last viewer.
    bool lastGone = false;
    {
        std::lock_guard<std::mutex> lk(g_mtx);
        if (dead->track) {
            rtc::Track *tp = dead->track.get();
            auto &tracks = dead->camera ? g_camera_tracks : g_tracks;
            size_t before = tracks.size();
            tracks.erase(std::remove_if(tracks.begin(), tracks.end(),
                              [tp](const std::shared_ptr<rtc::Track> &t) { return t.get() == tp; }),
                           tracks.end());
            (dead->camera ? g_camera_track_count : g_screen_track_count).store(tracks.size(), std::memory_order_release);
            lastGone = (before > 0 && tracks.empty());
        }
        dead->mediaRetired = true;
        Session *sp = dead.get();
        auto ownedBy = [sp](const AudioTarget &target) { return target.session.get() == sp; };
        g_audio_dcs.erase(std::remove_if(g_audio_dcs.begin(), g_audio_dcs.end(), ownedBy), g_audio_dcs.end());
        g_audio_dc_count.store(g_audio_dcs.size(), std::memory_order_release);
        g_microom_dcs.erase(std::remove_if(g_microom_dcs.begin(), g_microom_dcs.end(), ownedBy), g_microom_dcs.end());
        g_microom_dc_count.store(g_microom_dcs.size(), std::memory_order_release);
        if (dead->stateDc) {
            rtc::DataChannel *sp = dead->stateDc.get();
            g_state_dcs.erase(std::remove_if(g_state_dcs.begin(), g_state_dcs.end(),
                                  [sp](const std::shared_ptr<rtc::DataChannel> &d) { return d.get() == sp; }),
                              g_state_dcs.end());
        }
    }
    auto viewerCb = dead->camera ? g_camera_viewer_cb.load(std::memory_order_acquire)
                                 : g_viewer_cb.load(std::memory_order_acquire);
    if (lastGone && viewerCb) viewerCb(false);
    if (dead->micIn) mic_teardown_owner(dead->id);   // its onClosed is detached above
    { std::lock_guard<std::mutex> audioDrain(dead->audioGate); }  // in-flight audio sends finish
    {
        std::lock_guard<std::mutex> drain(dead->sendGate);
        // An offer being made (publish_and_offer) finishes first, then sees
        // the retired session and makes none afterwards.
        std::lock_guard<std::mutex> negotiation(dead->negotiation);
        if (dead->pc) dead->pc->close();  // revoke even while another worker holds a shared_ptr
    }
    destroyingGuard.finish();
    // `dead` drops at the caller: callbacks detached + none in flight -> safe.
}

static void owe_closed(const std::string &id) {
    std::lock_guard<std::mutex> lk(g_mtx);
    g_closePending.erase(id);
    g_closedOwed.insert(id);
    g_authWatchCv.notify_one();
}

extern "C" void rctl_webrtc_guest_input_unavailable(void) {
    std::vector<std::pair<std::string, std::shared_ptr<Session>>> closing;
    {
        std::lock_guard<std::mutex> emitLk(g_ownerInputEmitMtx);
        std::lock_guard<std::mutex> lk(g_mtx);
        g_ownerContacts.clear();
        g_ownerKeys.clear();
        g_externalOwnerContacts.clear();
        g_externalOwnerKeys.clear();
        g_ownerInputBusyUntil = 0;
        for (auto &entry : g_sessions) {
            if (entry.second && !entry.second->guest) {
                entry.second->ownerContacts.clear();
                entry.second->ownerKeys.clear();
            }
        }
        for (auto it = g_authorizations.begin(); it != g_authorizations.end();) {
            if (!it->second.guest) { ++it; continue; }
            it->second.lease->retired = true;
            auto session = g_sessions.find(it->first);
            std::shared_ptr<Session> dead;
            if (session != g_sessions.end()) dead = take_session_locked(session);
            if (g_session_send.count(it->first) && !g_closedOwed.count(it->first)) {
                g_closePending.insert(it->first);
                g_authWatchCv.notify_one();
            }
            closing.emplace_back(it->first, std::move(dead));
            it = g_authorizations.erase(it);
        }
    }
    for (auto &entry : closing) {
        destroy_session(std::move(entry.second), true);
        // The relay treats a device-initiated `close` as confirmed cleanup.
        // Emit it now only when every cleanup step is already confirmed (for
        // example a view-only guest with no SpringBoard input or pending
        // operations) and no relay `close` has already claimed `g_closedOwed`.
        // Otherwise keep the id in `g_closePending` so the watchdog retries
        // until SpringBoard and operations cleanup succeed.
        SessionSender sender;
        bool emitClose = false;
        {
            std::lock_guard<std::mutex> lk(g_mtx);
            if (!has_pending_cleanup_locked(entry.first) && !g_closedOwed.count(entry.first) &&
                g_closePending.erase(entry.first)) {
                sender = take_sender_locked(entry.first);
                if (g_unrouteAfterClosed.erase(entry.first)) g_session_send.erase(entry.first);
                emitClose = true;
            }
        }
        if (emitClose) dispatch_signal(sender, entry.first, "close", nullptr);
    }
}

// ---- Mic intercom (Phase B.5) -------------------------------------------------
// Browser mic -> Opus over the "mic-in" DataChannel -> decode once, then route to
// the iPad speaker, the foreground app's virtual microphone, or both. Mono 48k
// matches the browser encoder and the loopback PCM bus.
extern "C" bool rctl_audio_session_activate(void);  // defined in main.mm
extern "C" void rctl_audio_boost_begin(void);       // defined in main.mm
extern "C" void rctl_audio_boost_end(void);         // defined in main.mm
static std::mutex g_micMtx;
static std::condition_variable g_micWatchCv;
static OpusDecoder *g_micDec = nullptr;
static AudioQueueRef g_micAQ = nullptr;       // created once per process, never disposed
static std::string g_micOwner;
static bool g_micBoosted = false;             // inside a talk burst (volume raised)
static bool g_micWatchStarted = false;
static bool g_micSpeakerFailed = false;       // retry only after the next idle gap
static std::atomic<unsigned> g_micQueuedFrames{0};
static std::atomic<unsigned> g_micReturnedBuffers{0};
static unsigned g_micEnqueuedBuffers = 0;
static unsigned g_micProgressReturned = 0;
static unsigned g_micDroppedPackets = 0;
static std::chrono::steady_clock::time_point g_micProgressAt{};
static std::chrono::steady_clock::time_point g_micLast{};
static const int kMicRate = 48000;

static void mic_aq_done(void *user, AudioQueueRef aq, AudioQueueBufferRef buf) {
    (void)user;
    g_micQueuedFrames.fetch_sub(buf->mAudioDataByteSize / 2);
    g_micReturnedBuffers.fetch_add(1); // Reset also returns buffers: not proof of sound.
    AudioQueueFreeBuffer(aq, buf);
}

static void mic_reset_queue() {
    if (!g_micAQ) return;
    OSStatus status = AudioQueueReset(g_micAQ);
    if (status != noErr) wlog("mic intercom: reset failed status=" + std::to_string(status));
}

static void mic_speaker_failed(const char *operation, OSStatus status) {
    wlog(std::string("mic intercom: ") + operation + " failed status=" + std::to_string(status));
    g_micSpeakerFailed = true;
    if (g_micBoosted) rctl_audio_boost_end();
    g_micBoosted = false;
    g_micWatchCv.notify_one();
    mic_reset_queue();
}

// Preserve the queue between bursts: the original iOS 14 qualification found
// silence after dispose/recreate. A persistent queue can still stop after an
// interruption, even while IsRunning remains true. Explicitly pause/restart it
// at a new user-driven burst, after enqueueing the first new buffer.
static void mic_watchdog() {
    std::unique_lock<std::mutex> lk(g_micMtx);
    for (;;) {
        if (!g_micBoosted) {
            g_micWatchCv.wait(lk, [] { return g_micBoosted; });
            continue;
        }
        auto deadline = g_micLast + std::chrono::milliseconds(700);
        auto now = std::chrono::steady_clock::now();
        if (now < deadline) {
            g_micWatchCv.wait_until(lk, deadline);
            continue;
        }
        rctl_audio_boost_end();
        wlog("mic intercom: idle enqueued=" + std::to_string(g_micEnqueuedBuffers) +
             " returned=" + std::to_string(g_micReturnedBuffers.load()) +
             " queued_frames=" + std::to_string(g_micQueuedFrames.load()) +
             " dropped_packets=" + std::to_string(g_micDroppedPackets));
        mic_reset_queue();
        if (g_micDec) opus_decoder_ctl(g_micDec, OPUS_RESET_STATE);
        g_micBoosted = false;
        wlog("mic intercom: talk idle -> volume restored");
    }
}

static void mic_play_opus(const uint8_t *opus, size_t len, int routeOverride = -1, const std::string &owner = "", bool guest = false) {
    std::lock_guard<std::mutex> lk(g_micMtx);
    if (!g_micDec) {
        int err = 0;
        g_micDec = opus_decoder_create(kMicRate, 1, &err);
        if (err != OPUS_OK) { g_micDec = nullptr; return; }
    }
    auto now = std::chrono::steady_clock::now();
    bool newBurst = g_micLast.time_since_epoch().count() == 0 ||
                    std::chrono::duration_cast<std::chrono::milliseconds>(now - g_micLast).count() > 700;
    if (newBurst) {
        opus_decoder_ctl(g_micDec, OPUS_RESET_STATE);
        g_micSpeakerFailed = false;
    }
    if (guest && !g_micOwner.empty() && g_micOwner != owner && !newBurst) return;
    if (g_micOwner != owner) {mic_reset_queue();rctl_vmic_clear();}
    g_micOwner = owner;
    g_micLast = now;
    int16_t pcm[5760];   // up to 120ms @ 48k mono
    int frames = opus_decode(g_micDec, opus, (opus_int32)len, pcm, 5760, 0);
    if (frames <= 0) return;

    int route = routeOverride < 0 ? rctl_vmic_route() : routeOverride;
    if (route == RCTL_TALK_VIRTUAL_MIC || route == RCTL_TALK_BOTH) rctl_vmic_push_routed(pcm, frames);
    if (route == RCTL_TALK_VIRTUAL_MIC) {
        if (g_micBoosted) {
            rctl_audio_boost_end();
            mic_reset_queue();
            g_micBoosted = false;
            g_micWatchCv.notify_one();
        }
        return;
    }

    if (g_micSpeakerFailed) return;
    bool starting = !g_micBoosted;
    if (starting && !rctl_audio_session_activate()) {
        mic_speaker_failed("session activation", -1);
        return;
    }
    if (!g_micAQ) {
        AudioStreamBasicDescription a = {};
        a.mSampleRate = kMicRate;
        a.mFormatID = kAudioFormatLinearPCM;
        a.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
        a.mChannelsPerFrame = 1;
        a.mBitsPerChannel = 16;
        a.mBytesPerFrame = 2;
        a.mFramesPerPacket = 1;
        a.mBytesPerPacket = 2;
        OSStatus status = AudioQueueNewOutput(&a, mic_aq_done, nullptr, nullptr, nullptr, 0, &g_micAQ);
        if (status != noErr) {
            g_micAQ = nullptr;
            mic_speaker_failed("create", status);
            return;
        }
        if (!g_micWatchStarted) { std::thread(mic_watchdog).detach(); g_micWatchStarted = true; }
    }
    if (starting) {
        UInt32 running = 0, size = sizeof(running);
        OSStatus status = AudioQueueGetProperty(g_micAQ, kAudioQueueProperty_IsRunning, &running, &size);
        if (status != noErr) { mic_speaker_failed("running query", status); return; }
        if (running) {
            status = AudioQueuePause(g_micAQ);
            if (status != noErr) { mic_speaker_failed("pause", status); return; }
        }
        status = AudioQueueSetParameter(g_micAQ, kAudioQueueParam_Volume, 1.0f);
        if (status != noErr) { mic_speaker_failed("volume", status); return; }
        status = AudioQueueReset(g_micAQ);
        if (status != noErr) { mic_speaker_failed("burst reset", status); return; }
        rctl_audio_boost_begin();
        g_micBoosted = true;
        g_micWatchCv.notify_one();
        g_micDroppedPackets = 0;
        g_micProgressReturned = g_micReturnedBuffers.load();
        g_micProgressAt = std::chrono::steady_clock::now();
    }
    unsigned returned = g_micReturnedBuffers.load();
    if (returned != g_micProgressReturned) {
        g_micProgressReturned = returned;
        g_micProgressAt = std::chrono::steady_clock::now();
    }
    // Capacity pressure during asynchronous startup or a network burst is not a
    // queue failure. Drop excess PCM while retaining the same bounded allocation;
    // only sustained lack of consumption fails the speaker attempt.
    if (g_micQueuedFrames.load() + (unsigned)frames > kMicRate / 2) {
        if (std::chrono::steady_clock::now() - g_micProgressAt > std::chrono::seconds(2)) {
            mic_speaker_failed("playback stalled", -1);
        } else if (++g_micDroppedPackets == 1) {
            wlog("mic intercom: queue full; dropping excess PCM while waiting for progress");
        }
        return;
    }
    UInt32 bytes = (UInt32)frames * 2;
    AudioQueueBufferRef buf = nullptr;
    OSStatus status = AudioQueueAllocateBuffer(g_micAQ, bytes, &buf);
    if (status != noErr) { mic_speaker_failed("allocate", status); return; }
    memcpy(buf->mAudioData, pcm, bytes);
    buf->mAudioDataByteSize = bytes;
    g_micQueuedFrames.fetch_add((unsigned)frames);
    status = AudioQueueEnqueueBuffer(g_micAQ, buf, 0, nullptr);
    if (status != noErr) {
        g_micQueuedFrames.fetch_sub((unsigned)frames);
        AudioQueueFreeBuffer(g_micAQ, buf); // Queue never took ownership.
        mic_speaker_failed("enqueue", status);
        return;
    }
    ++g_micEnqueuedBuffers;
    if (starting) {
        status = AudioQueueStart(g_micAQ, nullptr);
        if (status != noErr) { mic_speaker_failed("start", status); return; }
        g_micProgressAt = std::chrono::steady_clock::now();
        wlog("mic intercom: talk burst queued and explicitly started");
    }
}

// Session/channel gone: restore the user's volume promptly and reset, but KEEP the
// queue alive (disposing + recreating it later goes silent on iOS).
[[maybe_unused]] static void mic_teardown() {
    std::lock_guard<std::mutex> lk(g_micMtx);
    if (g_micBoosted) {
        rctl_audio_boost_end();
        mic_reset_queue();
        if (g_micDec) opus_decoder_ctl(g_micDec, OPUS_RESET_STATE);
        g_micBoosted = false;
        g_micWatchCv.notify_one();
    }
}

static void mic_teardown_owner(const std::string &owner) {
    std::lock_guard<std::mutex> lk(g_micMtx);
    if (g_micOwner != owner) return;
    if (g_micBoosted) { rctl_audio_boost_end(); mic_reset_queue(); g_micBoosted = false; g_micWatchCv.notify_one(); }
    if (g_micDec) opus_decoder_ctl(g_micDec, OPUS_RESET_STATE);
    rctl_vmic_clear();g_micOwner.clear();
}
extern "C" bool rctl_webrtc_guest_text_key(const char *owner, int usage, int down) {
    std::lock_guard<std::mutex> lk(g_mtx);
    auto it=g_sessions.find(owner ? owner : "");
    if(it==g_sessions.end() || !it->second->guest || !it->second->inputText || !it->second->guestInput) return false;
    auto session=it->second;
    if(!session->lease->authorized(authorization_now()) || g_ownerInputBusyUntil>authorization_now() ||
       !g_ownerContacts.empty() || !g_ownerKeys.empty() || (!g_guestInputOwner.empty()&&g_guestInputOwner!=owner))return false;
    if(!session->guestInput->key(7,usage,down,true,false))return false;
    g_guestInputOwner=owner;
    if(auto eventCb = g_guest_event_cb.load(std::memory_order_acquire)) eventCb(owner,session->lease->expiresAt,1,7,usage,down,0,0);
    return true;
}
extern "C" bool rctl_webrtc_guest_talk_route(const char *owner, int route) {
    std::lock_guard<std::mutex> lk(g_mtx);
    auto it = g_sessions.find(owner ? owner : "");
    if (it == g_sessions.end() || !it->second->guest || !it->second->lease->authorized(authorization_now())) return false;
    auto &session = it->second;
    if ((route != RCTL_TALK_SPEAKER && route != RCTL_TALK_VIRTUAL_MIC && route != RCTL_TALK_BOTH) ||
        (route != RCTL_TALK_VIRTUAL_MIC && !session->talkSpeaker) || (route != RCTL_TALK_SPEAKER && !session->talkVirtualMic)) return false;
    if(session->talkRoute.exchange(route)!=route) {
        std::lock_guard<std::mutex> lock(g_micMtx);
        if(g_micOwner==owner){mic_reset_queue();rctl_vmic_clear();}
    }
    return true;
}

extern "C" bool rctl_webrtc_controller_talk_route(const char *owner, int route) {
    std::lock_guard<std::mutex> lk(g_mtx);
    auto it = g_sessions.find(owner ? owner : "");
    if (it == g_sessions.end() || it->second->guest || !it->second->controllerOperations || !it->second->micIn ||
        !it->second->lease || !it->second->lease->authorized(authorization_now())) return false;
    if (route != -1 && route != RCTL_TALK_SPEAKER && route != RCTL_TALK_VIRTUAL_MIC && route != RCTL_TALK_BOTH) return false;
    auto &session = it->second;
    if (session->controllerTalkRoute.exchange(route) != route) {
        // A changed destination must not play PCM already queued for the old one.
        std::lock_guard<std::mutex> lock(g_micMtx);
        if (g_micOwner == session->id) { mic_reset_queue(); rctl_vmic_clear(); }
    }
    return true;
}
extern "C" int rctl_webrtc_controller_talk_route_get(const char *owner) {
    std::lock_guard<std::mutex> lk(g_mtx);
    auto it = g_sessions.find(owner ? owner : "");
    return it == g_sessions.end() ? -1 : it->second->controllerTalkRoute.load();
}

// Controller replies are fenced like media: a retired or expired session never
// sends one, and the dispatcher's bound is enforced again before the send.
struct ControllerReply { std::weak_ptr<Session> session; };
static void send_controller_reply(const std::shared_ptr<Session> &session, const char *body) {
    std::lock_guard<std::mutex> gate(session->sendGate);
    if (!body || !authorized(session->lease) || !session->controllerOperations) return;
    const size_t length = strnlen(body, rctl::controller::replyBytes + 1);
    if (length > rctl::controller::replyBytes) return;
    try {
        auto &channel = session->controllerOperations;
        // Six in-flight replies of at most 64 KiB stay far below this bound; a
        // peer that stops reading loses replies instead of growing a queue.
        if (channel->isOpen() && channel->bufferedAmount() < (1u << 20)) channel->send(std::string(body, length));
    } catch (...) {}
}
static void controller_reply(void *raw, const char *body) {
    std::unique_ptr<ControllerReply> reply(static_cast<ControllerReply *>(raw));
    if (auto session = reply->session.lock()) send_controller_reply(session, body);
}

static std::shared_ptr<rtc::DataChannel> controller_channel(const Session &session, int which) {
    if (which != RCTL_CONTROLLER_TRANSFER && which != RCTL_CONTROLLER_TERMINAL) return nullptr;
    if (session.controllerClosedChannels.load(std::memory_order_acquire) & (1u << which)) return nullptr;
    return which == RCTL_CONTROLLER_TRANSFER ? session.controllerTransfer : session.controllerTerminal;
}
// Shared handler for controller-transfer / controller-terminal onClosed and
// onError. Runs on a libdatachannel thread, possibly under transport locks:
// never takes g_mtx and never blocks.
static void controller_channel_closed(const std::weak_ptr<Session> &weakSession, const std::string &id, int which) {
    const unsigned bit = 1u << which;
    if (auto session = weakSession.lock()) {
        if (session->controllerClosedChannels.fetch_or(bit, std::memory_order_acq_rel) & bit) return;
    }
    if (auto closedCb = g_controller_channel_closed.load(std::memory_order_acquire)) closedCb(id.c_str(), which);
}
static std::shared_ptr<Session> current_controller_session(const char *owner) {
    std::lock_guard<std::mutex> lk(g_mtx);
    auto it = g_sessions.find(owner ? owner : "");
    if (it == g_sessions.end() || it->second->guest || !it->second->lease || !it->second->lease->authorized(authorization_now())) return nullptr;
    return it->second;
}
// Transfer and terminal bytes are fenced like replies: nothing leaves a retired
// or expired session, and destroy_session's sendGate drain waits for a send in
// progress. libdatachannel queues instead of blocking; callers bound the queue.
extern "C" unsigned rctl_webrtc_controller_channels(const char *owner) {
    std::lock_guard<std::mutex> lk(g_mtx);
    auto it = g_sessions.find(owner ? owner : "");
    if (it == g_sessions.end() || it->second->guest) return 0;
    const Session &session = *it->second;
    const unsigned closedMask = session.controllerClosedChannels.load(std::memory_order_acquire);
    // A channel the controller already closed or that errored is not reported:
    // a session the dispatcher creates afterwards must not start what it would
    // carry.
    return (session.controllerTransfer && !(closedMask & (1u << RCTL_CONTROLLER_TRANSFER)) && !session.controllerTransfer->isClosed() ? 1u << RCTL_CONTROLLER_TRANSFER : 0) |
           (session.controllerTerminal && !(closedMask & (1u << RCTL_CONTROLLER_TERMINAL)) && !session.controllerTerminal->isClosed() ? 1u << RCTL_CONTROLLER_TERMINAL : 0) |
           (session.audioDc ? 1u << RCTL_CONTROLLER_AUDIO : 0) | (session.roomMic ? 1u << RCTL_CONTROLLER_ROOM_MIC : 0);
}
extern "C" bool rctl_webrtc_controller_channel_send(const char *owner, int which, const void *data, size_t len, bool binary) {
    auto session = current_controller_session(owner);
    if (!session || !data) return false;
    std::lock_guard<std::mutex> gate(session->sendGate);
    if (session->mediaRetired.load() || !authorized(session->lease)) return false;
    auto channel = controller_channel(*session, which);
    if (!channel) return false;
    try {
        // Data frames wait for an empty queue; this bounds everything else a
        // peer can provoke (acks, error frames) when it stops reading.
        if (!channel->isOpen() || channel->bufferedAmount() > kControllerChannelQueueBytes) return false;
        if (binary) channel->send(reinterpret_cast<const rtc::byte *>(data), len);
        else channel->send(std::string(static_cast<const char *>(data), len));
        return true;
    } catch (...) {
        return false;
    }
}
extern "C" size_t rctl_webrtc_controller_channel_buffered(const char *owner, int which) {
    auto session = current_controller_session(owner);
    if (!session) return SIZE_MAX;
    auto channel = controller_channel(*session, which);
    try {
        return channel && channel->isOpen() ? channel->bufferedAmount() : SIZE_MAX;
    } catch (...) {
        return SIZE_MAX;
    }
}

// The last step of start_session(). The lease is re-checked, the fully built
// session replaces any stale one under the same id, and only then does the
// device make its single offer, which also starts ICE gathering. So nothing of
// a rejected session reaches the controller, and an answer that comes back at
// once finds the session it belongs to.
static void publish_and_offer(const std::string &id, const std::shared_ptr<Session> &sess) {
    std::shared_ptr<Session> prior;
    bool rejected = false;
    {
        std::lock_guard<std::mutex> lk(g_mtx);
        if (sess->lease && !sess->lease->authorized(authorization_now())) {
            rejected = true;
        } else {
            auto it = g_sessions.find(id);
            if (it != g_sessions.end()) { prior = it->second; ++g_operationsDestroying[id]; }
            g_sessions[id] = sess;
            if (!sess->controllerPrincipal.empty()) g_controllerPrincipals[id] = sess->controllerPrincipal;
        }
    }
    if (rejected) {
        destroy_session(sess);
        return;
    }
    destroy_session(prior, true);   // safe teardown if a stale session reused this id
    // A teardown that has claimed the session meanwhile (retired lease,
    // retired media) gets no offer, and so no ICE gathering or candidates.
    std::lock_guard<std::mutex> negotiation(sess->negotiation);
    if (sess->mediaRetired.load() || !authorized(sess->lease)) return;
    sess->pc->setLocalDescription(rtc::Description::Type::Offer);
}

static void start_session(const std::string &id, const json &ice, bool camera,
                          const rctl::WebRTCPermissions &permissions,
                          std::shared_ptr<rctl::ControllerAuthorizationLease> lease = nullptr) {
    auto sess = std::make_shared<Session>();
    sess->lease = lease;
    sess->id = id;
    sess->guest = permissions.guest;
    sess->inputText = permissions.inputText;
    sess->talkSpeaker = std::find(permissions.guestRights.begin(), permissions.guestRights.end(), "talk.speaker") != permissions.guestRights.end();
    sess->talkVirtualMic = std::find(permissions.guestRights.begin(), permissions.guestRights.end(), "talk.virtual_microphone") != permissions.guestRights.end();
    sess->talkRoute = sess->talkSpeaker ? RCTL_TALK_SPEAKER : RCTL_TALK_VIRTUAL_MIC;
    if (permissions.guest && (permissions.inputTouch || permissions.inputKeyboard || permissions.inputText || permissions.inputButtons))
        sess->guestInput = std::make_shared<rctl::GuestInputState>();
    sess->camera = camera;
    rtc::Configuration config;
    add_ice_servers(config, ice);
    // Otherwise libdatachannel offers, and starts gathering candidates, on the
    // first createDataChannel() below: before the session is complete,
    // authorized and published. publish_and_offer() makes the only offer. This
    // also stops libdatachannel from answering a remote offer by itself; the
    // device is always the offerer (rctl_webrtc_handle_signal()).
    config.disableAutoNegotiation = true;
    if (permissions.guest) {
        std::lock_guard<std::mutex> lk(g_mtx);
        auto it=g_authorizations.find(id);
        if(it==g_authorizations.end()) return;
        if(!it->second.payload.value("allow_direct",false)) config.iceTransportPolicy=rtc::TransportPolicy::Relay;
    }
    auto pc = std::make_shared<rtc::PeerConnection>(config);
    sess->pc = pc;

    // Nothing of a retired or expired session reaches the controller.
    pc->onLocalDescription([id, lease](rtc::Description d) {
        if (authorized(lease)) send_signal(id, d.typeString(), json{{"sdp", std::string(d)}});
    });
    pc->onLocalCandidate([id, lease](rtc::Candidate c) {
        if (authorized(lease)) send_signal(id, "candidate", json{{"candidate", std::string(c)}, {"mid", c.mid()}});
    });
    pc->onStateChange([id](rtc::PeerConnection::State s) {
        wlog("session " + id + " state " + std::to_string((int)s));
        if (s == rtc::PeerConnection::State::Disconnected ||
            s == rtc::PeerConnection::State::Failed ||
            s == rtc::PeerConnection::State::Closed) {
            // The authorization tick tears down outside this callback, so
            // resetCallbacks never waits on the callback currently executing.
            { std::lock_guard<std::mutex> lk(g_mtx);
              auto it=g_sessions.find(id);
              // Guests retire on any loss. A scoped controller retires once the
              // transport is terminal (Disconnected may still recover), so its
              // operations stop and owned resources drain without waiting for
              // lease expiry.
              if(it!=g_sessions.end() && it->second->lease &&
                 (it->second->guest || s != rtc::PeerConnection::State::Disconnected)) {
                  it->second->lease->retired=true;
                  g_authWatchCv.notify_one();
              }
            }
            retire_track(id);
        }
    });

    // Offer one send-only H.264 track (device -> browser). The browser answers
    // with a recvonly video m-line and attaches the track to a <video> element.
    if (camera ? permissions.camera : permissions.screenView) {
    const rtc::SSRC ssrc = camera ? 43 : 42;
    const char *mediaName = camera ? "camera" : "video";
    const char *cname = camera ? "rctl-camera" : "rctl-video";
    const int kPlayoutDelayExtId = 1;
    rtc::Description::Video media(mediaName, rtc::Description::Direction::SendOnly);
    media.addH264Codec(96);
    media.addSSRC(ssrc, cname);
    // Ask the receiver to play out with zero added delay (min = max = 0). For
    // remote control we want the freshest frame, not a smoothing buffer; this is
    // the standard playout-delay RTP header extension, which the packetizer
    // stamps on every packet -- far more reliable than the browser-side
    // jitterBufferTarget hint (Safari ignores it, leaving ~110ms of buffer).
    media.addExtMap(rtc::Description::Media::ExtMap(
        kPlayoutDelayExtId, "http://www.webrtc.org/experiments/rtp-hdrext/playout-delay"));
    auto track = pc->addTrack(media);
    sess->track = track;

    auto rtpConfig = std::make_shared<rtc::RtpPacketizationConfig>(
        ssrc, cname, 96, rtc::H264RtpPacketizer::ClockRate);
    // min = 0 keeps latency at the floor when the link is clean; max = 6 (60ms)
    // lets the receiver's jitter buffer grow just enough to ride out an occasional
    // Wi-Fi loss/jitter burst (giving NACK retransmits time to arrive) instead of
    // freezing -- the buffer shrinks back toward 0 once the link settles.
    rtpConfig->playoutDelayId = kPlayoutDelayExtId;
    // Direct-LAN (local /ws/signal) sessions have near-zero network latency, so the
    // receiver's jitter buffer sits almost empty -> the encoder's bursty delivery
    // (keyframes, motion spikes) shows as freezes. Give the local path a small floor
    // so it rides those out; the relay path keeps the freshest-frame floor since its
    // own RTT already buffers. Units are 10ms (min 5 = 50ms, max 15 = 150ms).
    bool localSession = id.rfind("lws_", 0) == 0 || id.rfind("lcam_", 0) == 0;
    rtpConfig->playoutDelayMin = localSession ? 5 : 0;
    rtpConfig->playoutDelayMax = localSession ? 15 : 6;
    // StartSequence auto-detects 3- and 4-byte Annex-B start codes; the encoder
    // mixes them (SPS/PPS vs SEI/IDR), and LongStartSequence would mis-parse the
    // keyframe's NALs so the browser could never assemble a frame.
    // The upstream payload default excludes our RTP extension, SRTP tag and
    // TURN envelope. Reserve those bytes as well as IPv6/UDP within 1280 bytes:
    // 1100 payload + 20 RTP + 16 SRTP + 64 TURN + 48 IP/UDP = 1248.
    // Avoid relying on IP fragmentation on either LAN or relayed paths.
    constexpr size_t kVideoFragmentBytes = 1100;
    auto packetizer = std::make_shared<rtc::H264RtpPacketizer>(
        rtc::NalUnit::Separator::StartSequence, rtpConfig, kVideoFragmentBytes);
    packetizer->addToChain(std::make_shared<rtc::RtcpSrReporter>(rtpConfig));
    packetizer->addToChain(std::make_shared<rtc::RtcpNackResponder>());
    // Let the browser pull a fresh intra frame on demand (PLI): a late-joining
    // second viewer, or loss that NACK can't repair, gets a keyframe right away
    // instead of waiting up to the encoder's GOP for the next periodic IDR.
    packetizer->addToChain(std::make_shared<rtc::PliHandler>([camera]() { request_keyframe(camera); }));
    track->setMediaHandler(packetizer);

    rtc::Track *tptr = track.get();
    // Capture the raw pointer, not the shared_ptr: a track that owns a callback
    // which owns the track is a reference cycle that never frees. Re-fetch the
    // shared_ptr from the session when the track opens.
    track->onOpen([id, tptr]() {
        bool firstViewer = false;
        bool camera = false;
        {
            std::lock_guard<std::mutex> lk(g_mtx);
            auto it = g_sessions.find(id);
            if (it == g_sessions.end() || !it->second->track || it->second->track.get() != tptr) return;
            camera = it->second->camera;
            auto &tracks = camera ? g_camera_tracks : g_tracks;
            firstViewer = tracks.empty();
            tracks.push_back(it->second->track);
            (camera ? g_camera_track_count : g_screen_track_count).store(tracks.size(), std::memory_order_release);
        }
        auto viewerCb = camera ? g_camera_viewer_cb.load(std::memory_order_acquire)
                               : g_viewer_cb.load(std::memory_order_acquire);
        if (firstViewer && viewerCb) viewerCb(true);
        wlog("session " + id + (camera ? " camera" : " screen") + " track open");
    });
    track->onClosed([id, tptr, camera]() {
        bool lastGone = false;
        {
            std::lock_guard<std::mutex> lk(g_mtx);
            auto &tracks = camera ? g_camera_tracks : g_tracks;
            size_t before = tracks.size();
            tracks.erase(std::remove_if(tracks.begin(), tracks.end(),
                              [tptr](const std::shared_ptr<rtc::Track> &t) {
                                  return t.get() == tptr;
                              }),
                          tracks.end());
            (camera ? g_camera_track_count : g_screen_track_count).store(tracks.size(), std::memory_order_release);
            lastGone = before > 0 && tracks.empty();
        }
        auto viewerCb = camera ? g_camera_viewer_cb.load(std::memory_order_acquire)
                               : g_viewer_cb.load(std::memory_order_acquire);
        if (lastGone && viewerCb) viewerCb(false);
        wlog("session " + id + (camera ? " camera" : " screen") + " track closed");
    });

    }
    if (permissions.guest && !camera) {
        auto operations = pc->createDataChannel("guest-operations");
        sess->guestOperations = operations;
        std::weak_ptr<Session> weakSession = sess;
        auto inFlight = std::make_shared<std::atomic<unsigned>>(0);
        const auto rights = json(permissions.guestRights).dump();
        operations->onMessage([weakSession, inFlight, rights, id, lease](rtc::message_variant message) {
            auto reqCb = g_guest_request_cb.load(std::memory_order_acquire);
            if (!authorized(lease) || !reqCb || !std::holds_alternative<std::string>(message)) return;
            const auto &body = std::get<std::string>(message);
            if (body.empty() || body.size() > 49152 || inFlight->fetch_add(1) >= 2) {
                if (!body.empty() && body.size() <= 49152) inFlight->fetch_sub(1);
                return;
            }
            struct Reply { std::weak_ptr<Session> session; std::shared_ptr<std::atomic<unsigned>> inFlight; };
            auto *reply = new Reply{weakSession, inFlight};
            double deadline;
            { std::lock_guard<std::mutex> lk(g_mtx); deadline = lease->expiresAt; }
            reqCb(id.c_str(), deadline, rights.c_str(), body.data(), body.size(), [](void *raw, const char *body) {
                std::unique_ptr<Reply> reply((Reply *)raw); reply->inFlight->fetch_sub(1);
                auto session = reply->session.lock();
                if (!session) return;
                std::lock_guard<std::mutex> gate(session->sendGate);
                if (!authorized(session->lease) || !session->guestOperations || !body) return;
                size_t blen = strnlen(body, 65537);
                if (blen > 65536) return;
                try { if (session->guestOperations->isOpen() && session->guestOperations->bufferedAmount() < 131072) session->guestOperations->send(std::string(body, blen)); } catch (...) {}
            }, reply);
        });
    }
    // Native controller operations exist only for a lease-bound scoped
    // controller session (screen or camera PeerConnection, each with its own
    // lease) once the dispatcher is installed; legacy scoped opens from relays
    // without leases do not get them. Old controllers close this unknown label
    // without affecting the session.
    if (permissions.scoped && !permissions.guest && lease && g_controller_request_cb.load(std::memory_order_acquire)) {
        auto operations = pc->createDataChannel(std::string(rctl::controller::operationsChannel));
        sess->controllerOperations = operations;
        sess->controllerScopes = json(permissions.controllerScopes).dump();
        {
            std::lock_guard<std::mutex> lk(g_mtx);
            auto open = g_authorizations.find(id);
            if (open != g_authorizations.end() && open->second.lease == lease) sess->controllerPrincipal = open->second.principal;
        }
        std::weak_ptr<Session> weakSession = sess;
        const auto scopes = sess->controllerScopes;
        operations->onMessage([weakSession, scopes, id, lease](rtc::message_variant message) {
            auto requestCb = g_controller_request_cb.load(std::memory_order_acquire);
            if (!authorized(lease) || !requestCb) return;
            auto session = weakSession.lock();
            if (!session) return;
            if (!std::holds_alternative<std::string>(message)) {
                send_controller_reply(session, R"({"error":"invalid_request"})");
                return;
            }
            const auto &body = std::get<std::string>(message);
            requestCb(id.c_str(), scopes.c_str(), body.data(), body.size(), controller_reply, new ControllerReply{weakSession});
        });
        // Bulk bytes and the root terminal, once the dispatcher serves them,
        // on the screen PeerConnection only. controller-terminal exists only
        // for a session holding `terminal`.
        if (!camera && g_controller_channel_message.load(std::memory_order_acquire)) {
            auto open = [&](std::string_view label, int which) {
                auto channel = pc->createDataChannel(std::string(label));
                channel->setBufferedAmountLowThreshold(g_controller_channel_low_water.load(std::memory_order_acquire));
                channel->onMessage([weakSession, id, lease, which](rtc::message_variant message) {
                    auto messageCb = g_controller_channel_message.load(std::memory_order_acquire);
                    if (!authorized(lease) || !messageCb) return;
                    auto session = weakSession.lock();
                    if (!session || (session->controllerClosedChannels.load(std::memory_order_acquire) & (1u << which))) return;
                    if (const auto *bytes = std::get_if<rtc::binary>(&message))
                        messageCb(id.c_str(), which, reinterpret_cast<const uint8_t *>(bytes->data()), bytes->size(), true);
                    else if (const auto *text = std::get_if<std::string>(&message))
                        messageCb(id.c_str(), which, reinterpret_cast<const uint8_t *>(text->data()), text->size(), false);
                });
                // libdatachannel calls the low-water callback synchronously
                // under its transport send lock, so this must not take g_mtx
                // (a thread holding g_mtx may be sending on the same
                // transport). The dispatcher only reschedules; every send it
                // then makes is fenced by the lease.
                auto writable = [weakSession, id, which]() {
                    auto session = weakSession.lock();
                    if (!session || (session->controllerClosedChannels.load(std::memory_order_acquire) & (1u << which))) return;
                    if (auto writableCb = g_controller_channel_writable.load(std::memory_order_acquire)) writableCb(id.c_str(), which);
                };
                channel->onOpen(writable);
                channel->onBufferedAmountLow(writable);
                // The controller closed the channel (an SCTP stream reset, on
                // a transport thread, possibly under its locks) or it errored:
                // mark it closed atomically without taking g_mtx before
                // notifying the dispatcher, so rctl_webrtc_controller_channels
                // covers onError as well as onClosed and duplicate callbacks
                // fire once. destroy_session() detaches this before closing
                // the PeerConnection, so teardown never reaches it.
                auto closed = [weakSession, id, which]() { controller_channel_closed(weakSession, id, which); };
                channel->onClosed(closed);
                channel->onError([closed](std::string) { closed(); });
                return channel;
            };
            sess->controllerTransfer = open(rctl::controller::transferChannel, RCTL_CONTROLLER_TRANSFER);
            if (permissions.terminal) sess->controllerTerminal = open(rctl::controller::terminalChannel, RCTL_CONTROLLER_TERMINAL);
        }
    }
    // Runtime state is separate from encoded media because this H.264 sender
    // works with fixed portrait buffers and RTP therefore reports rotation=0.
    // A small ordered channel makes orientation explicit for native clients and
    // avoids granting them the relay's broad HTTP proxy surface.
    auto stateDc = pc->createDataChannel("state");
    sess->stateDc = stateDc;
    rtc::DataChannel *sptr = stateDc.get();
    stateDc->onOpen([id, sptr]() {
        std::shared_ptr<rtc::DataChannel> dc;
        std::string state;
        {
            std::lock_guard<std::mutex> lk(g_mtx);
            auto it = g_sessions.find(id);
            if (it == g_sessions.end() || !it->second->stateDc || it->second->stateDc.get() != sptr) return;
            dc = it->second->stateDc;
            g_state_dcs.push_back(dc);
            state = state_message_locked();
        }
        try { dc->send(state); } catch (...) {}
        wlog("session " + id + " state channel open");
    });
    stateDc->onClosed([sptr]() {
        std::lock_guard<std::mutex> lk(g_mtx);
        g_state_dcs.erase(std::remove_if(g_state_dcs.begin(), g_state_dcs.end(),
                              [sptr](const std::shared_ptr<rtc::DataChannel> &d) { return d.get() == sptr; }),
                          g_state_dcs.end());
    });

    // Camera gets a dedicated PeerConnection. The iOS libsrtp/mbedtls build has
    // proven unreliable with a second media SSRC on the screen connection; one
    // H.264 track per connection keeps native RTP/NACK/PLI without that failure.
    if (camera) {
        publish_and_offer(id, sess);
        return;
    }

    // Audio: Opus over a dedicated DataChannel (NOT a media track). The iOS
    // libsrtp/mbedtls backend drops ALL media RTP the moment a 2nd SRTP stream
    // (an audio SSRC) is added -- works on the macOS OpenSSL build, fails on iOS.
    // So audio rides SCTP (the DataChannel) instead: no 2nd media SSRC, no SRTP,
    // no risk to the video transport. The browser decodes the Opus frames with
    // WebCodecs and plays them. Reliable+ordered (default) -- audio needs order.
    if (permissions.audioListen) {
        auto audioDc = pc->createDataChannel("audio");
        sess->audioDc = audioDc;
        rtc::DataChannel *adptr = audioDc.get();
        audioDc->onOpen([id, adptr]() {
            std::lock_guard<std::mutex> lk(g_mtx);
            auto it = g_sessions.find(id);
            if (it == g_sessions.end() || !it->second->audioDc || it->second->audioDc.get() != adptr) return;
            g_audio_dcs.push_back(AudioTarget{it->second, it->second->audioDc});
            g_audio_dc_count.store(g_audio_dcs.size(), std::memory_order_release);
            wlog("session " + id + " audio channel open");
        });
        audioDc->onClosed([adptr]() {
            std::lock_guard<std::mutex> lk(g_mtx);
            g_audio_dcs.erase(std::remove_if(g_audio_dcs.begin(), g_audio_dcs.end(),
                                  [adptr](const AudioTarget &t) { return t.channel.get() == adptr; }),
                              g_audio_dcs.end());
            g_audio_dc_count.store(g_audio_dcs.size(), std::memory_order_release);
        });
    }

    // Room-mic channel (device -> browser): the iPad's own microphone, Opus over a
    // dedicated channel (separate encoder from the system-audio path so the two
    // sources don't share Opus state).
    if (permissions.guest ? permissions.roomMicListen : permissions.audioListen) {
        auto roomMic = pc->createDataChannel("room-mic");
        sess->roomMic = roomMic;
        rtc::DataChannel *rmptr = roomMic.get();
        roomMic->onOpen([id, rmptr]() {
            std::lock_guard<std::mutex> lk(g_mtx);
            auto it = g_sessions.find(id);
            if (it == g_sessions.end() || !it->second->roomMic || it->second->roomMic.get() != rmptr) return;
            g_microom_dcs.push_back(AudioTarget{it->second, it->second->roomMic});
            g_microom_dc_count.store(g_microom_dcs.size(), std::memory_order_release);
            wlog("session " + id + " room-mic channel open");
        });
        roomMic->onClosed([rmptr]() {
            std::lock_guard<std::mutex> lk(g_mtx);
            g_microom_dcs.erase(std::remove_if(g_microom_dcs.begin(), g_microom_dcs.end(),
                                  [rmptr](const AudioTarget &t) { return t.channel.get() == rmptr; }),
                              g_microom_dcs.end());
            g_microom_dc_count.store(g_microom_dcs.size(), std::memory_order_release);
        });
    }

    // Control channel: the browser sends input (touch/keys) over this reliable,
    // ordered DataChannel instead of an HTTP round-trip per event -- low-latency
    // remote control on the same PeerConnection as the video. The device, as the
    // offerer, creates it so the data m-line is in the offer.
    if (permissions.deviceControl) {
        rtc::DataChannelInit motionInit;
        motionInit.reliability.unordered = true;
        motionInit.reliability.maxRetransmits = 0;
        auto motion = pc->createDataChannel("pointer-motion", motionInit);
        sess->pointerMotion = motion;
        auto motionPending = std::make_shared<std::atomic<bool>>(false);
        motion->onMessage([motionPending, lease](rtc::message_variant msg) {
            if (!authorized(lease)) return;
            auto pointerCb = g_pointer_cb.load(std::memory_order_acquire);
            if (!pointerCb || !std::holds_alternative<std::string>(msg)) return;
            const auto &body = std::get<std::string>(msg);
            if (body.empty() || body.size() > 1024) return;
            try {
                const auto request = json::parse(body);
                // This lane cannot acquire, change buttons or renew ownership.
                if (request.value("action", "") != "move") return;
            } catch (...) { return; }
            if (motionPending->exchange(true)) return;
            auto *context = new std::shared_ptr<std::atomic<bool>>(motionPending);
            pointerCb(body.data(), body.size(), [](void *raw, const char *) {
                std::unique_ptr<std::shared_ptr<std::atomic<bool>>> pending((std::shared_ptr<std::atomic<bool>> *)raw);
                (*pending)->store(false);
            }, context);
        });
        auto pointer = pc->createDataChannel("pointer");
        sess->pointer = pointer;
        auto pending = std::make_shared<std::atomic<unsigned>>(0);
        std::weak_ptr<Session> weakSession = sess;
        std::weak_ptr<rtc::DataChannel> weakPointer = pointer;
        pointer->onMessage([weakSession, weakPointer, pending, lease](rtc::message_variant msg) {
            if (!authorized(lease)) return;
            auto channel = weakPointer.lock();
            if (!channel || !std::holds_alternative<std::string>(msg)) return;
            const auto &body = std::get<std::string>(msg);
            auto pointerCb = g_pointer_cb.load(std::memory_order_acquire);
            if (body.empty() || body.size() > 1024 || !pointerCb) return;
            // Bound both this peer and daemon work. A legitimate controller has
            // at most two states in flight; a release may overlap them.
            if (pending->fetch_add(1) >= 3) { pending->fetch_sub(1); return; }
            struct ReplyContext {
                std::weak_ptr<Session> session;
                std::weak_ptr<rtc::DataChannel> channel;
                std::shared_ptr<std::atomic<unsigned>> pending;
            };
            auto *context = new ReplyContext{weakSession, weakPointer, pending};
            pointerCb(body.data(), body.size(), [](void *raw, const char *reply) {
                std::unique_ptr<ReplyContext> context((ReplyContext *)raw);
                context->pending->fetch_sub(1);
                auto session = context->session.lock();
                auto channel = context->channel.lock();
                if (!session || !channel) return;
                std::lock_guard<std::mutex> gate(session->sendGate);
                if (session->mediaRetired.load(std::memory_order_acquire) || !authorized(session->lease)) return;
                try {
                    if (channel->isOpen() && channel->bufferedAmount() < 4096) channel->send(std::string(reply));
                } catch (...) {}
            }, context);
        });
    }
    if (permissions.deviceControl || permissions.inputTouch || permissions.inputKeyboard || permissions.inputButtons) {
        auto control = pc->createDataChannel("control");
        sess->control = control;
        std::weak_ptr<Session> weakControlSession = sess;
        control->onMessage([lease, permissions, id, input=sess->guestInput, weakControlSession](rtc::message_variant msg) {
            if (!authorized(lease)) return;
            if (!std::holds_alternative<std::string>(msg) || std::get<std::string>(msg).size()>1024) return;
            try {
                json e = json::parse(std::get<std::string>(msg));
                const std::string t = e.value("t", "");
                if(permissions.guest) {
                    std::unique_lock<std::mutex> lk(g_mtx);
                    const double now = authorization_now();
                    if (!lease || !lease->authorized(now) || !input || !g_sessions.count(id)) return;
                    auto number=[&e](const char *key)->bool {return e.contains(key)&&e[key].is_number_integer()&&e[key]>=0&&e[key]<=1024;};
                    // A motion flood must not strand a held key/contact. Valid
                    // releases consume already bounded held state exactly once.
                    const bool ownedRelease =
                        (t == "t" && number("p") && number("i") && e["p"] == 2 && input->contacts.count(e["i"].get<int>())) ||
                        (t == "k" && number("pg") && number("u") && number("d") && e["d"] == 0 &&
                         input->keys.count({e["pg"].get<int>(), e["u"].get<int>()}));
                    if (!input->admit(now) && !ownedRelease) return;
                    if (now < g_ownerInputBusyUntil || !g_ownerContacts.empty() || !g_ownerKeys.empty() ||
                        (!g_guestInputOwner.empty() && g_guestInputOwner != id)) {
                        auto feedback = g_sessions.at(id)->stateDc;
                        const bool notify = now - input->feedbackAt >= 1;
                        if (notify) input->feedbackAt = now;
                        lk.unlock();
                        if (notify && feedback) {
                            try { if (feedback->isOpen() && feedback->bufferedAmount() < 4096) feedback->send(std::string("{\"input_busy\":true}")); } catch (...) {}
                        }
                        return;
                    }
                    bool injected = false;
                    if(t=="t" && permissions.inputTouch && number("p") && number("i") && e.contains("x") && e["x"].is_number() && e.contains("y") && e["y"].is_number()) {
                        int p=e["p"].get<int>(),f=e["i"].get<int>();double x=e["x"].get<double>(),y=e["y"].get<double>();
                        if(input->touch(p,f,x,y)) {injected=true;g_guestInputOwner=id;if(auto eventCb = g_guest_event_cb.load(std::memory_order_acquire)) eventCb(id.c_str(),lease->expiresAt,0,p,f,0,x,y);}
                    } else if(t=="k" && number("pg") && number("u") && number("d")) {
                        int pg=e["pg"].get<int>(),u=e["u"].get<int>(),d=e["d"].get<int>();
                        if(input->key(pg,u,d,permissions.inputKeyboard,permissions.inputButtons,permissions.buttonMask)) {injected=true;g_guestInputOwner=id;if(auto eventCb = g_guest_event_cb.load(std::memory_order_acquire)) eventCb(id.c_str(),lease->expiresAt,1,pg,u,d,0,0);}
                    }
                    if (injected && input->feedbackAt > 0) {
                        input->feedbackAt = 0;
                        auto feedback = g_sessions.at(id)->stateDc;
                        lk.unlock();
                        try { if (feedback && feedback->isOpen()) feedback->send(std::string("{\"input_busy\":false}")); } catch (...) {}
                    }
                    return;
                }
                rctl_webrtc_owner_input_override();
                if (t == "t") {
                    if (!e.contains("p") || !e["p"].is_number_integer() ||
                        !e.contains("i") || !e["i"].is_number_integer() ||
                        !e.contains("x") || !e["x"].is_number() ||
                        !e.contains("y") || !e["y"].is_number()) return;
                    const int phase = e["p"].get<int>();
                    const int finger = e["i"].get<int>();
                    const double x = e["x"].get<double>();
                    const double y = e["y"].get<double>();
                    if (phase < 0 || phase > 2 || finger < 0 || finger > 10 ||
                        !std::isfinite(x) || !std::isfinite(y)) return;
                    std::lock_guard<std::mutex> emitLk(g_ownerInputEmitMtx);
                    auto s = weakControlSession.lock();
                    if (!s) return;
                    if (phase == 2) {
                        bool heldElsewhere = false;
                        {
                            std::lock_guard<std::mutex> lk(g_mtx);
                            auto sit = g_sessions.find(s->id);
                            if (sit == g_sessions.end() || sit->second.get() != s.get() ||
                                s->mediaRetired.load(std::memory_order_acquire)) return;
                            s->ownerContacts.erase(finger);
                            heldElsewhere = g_externalOwnerContacts.count(finger) != 0;
                            for (const auto &other : g_sessions) {
                                if (heldElsewhere) break;
                                if (other.second && other.second.get() != s.get() &&
                                    other.second->ownerContacts.count(finger)) {
                                    heldElsewhere = true;
                                }
                            }
                            if (!heldElsewhere) g_ownerContacts.erase(finger);
                        }
                        if (!heldElsewhere) {
                            if (auto touchCb = g_touch_cb.load(std::memory_order_acquire))
                                (void)touchCb(phase, finger, x, y);
                        }
                        return;
                    }
                    {
                        std::lock_guard<std::mutex> lk(g_mtx);
                        auto sit = g_sessions.find(s->id);
                        if (sit == g_sessions.end() || sit->second.get() != s.get() ||
                            s->mediaRetired.load(std::memory_order_acquire)) return;
                    }
                    auto touchCb = g_touch_cb.load(std::memory_order_acquire);
                    if (!touchCb || !touchCb(phase, finger, x, y)) return;
                    {
                        // Always record a delivered hold on `s` even if teardown
                        // just removed `s` from `g_sessions`: destroy_session()
                        // waits for control->resetCallbacks() before running
                        // release_owner_input(dead) under g_ownerInputEmitMtx.
                        std::lock_guard<std::mutex> lk(g_mtx);
                        s->ownerContacts[finger] = {x, y};
                        g_ownerContacts.insert(finger);
                    }
                } else if (t == "k") {
                    if (!e.contains("pg") || !e["pg"].is_number_integer() ||
                        !e.contains("u") || !e["u"].is_number_integer() ||
                        !e.contains("d") || !e["d"].is_number_integer()) return;
                    const int page = e["pg"].get<int>();
                    const int usage = e["u"].get<int>();
                    const int down = e["d"].get<int>();
                    if (page < 0 || page > 0xFFFF || usage < 0 || usage > 0xFFFF || down < 0 || down > 2) return;
                    const bool releasable = (page != 0xF0 && page != 0xF1 && page != 0xF2);
                    const std::pair<int, int> key{page, usage};
                    std::lock_guard<std::mutex> emitLk(g_ownerInputEmitMtx);
                    auto s = weakControlSession.lock();
                    if (!s) return;
                    if (releasable && down == 0) {
                        bool heldElsewhere = false;
                        {
                            std::lock_guard<std::mutex> lk(g_mtx);
                            auto sit = g_sessions.find(s->id);
                            if (sit == g_sessions.end() || sit->second.get() != s.get() ||
                                s->mediaRetired.load(std::memory_order_acquire)) return;
                            s->ownerKeys.erase(key);
                            heldElsewhere = g_externalOwnerKeys.count(key) != 0;
                            for (const auto &other : g_sessions) {
                                if (heldElsewhere) break;
                                if (other.second && other.second.get() != s.get() &&
                                    other.second->ownerKeys.count(key)) {
                                    heldElsewhere = true;
                                }
                            }
                            if (!heldElsewhere) g_ownerKeys.erase(key);
                        }
                        if (!heldElsewhere) {
                            if (auto keyCb = g_key_cb.load(std::memory_order_acquire))
                                (void)keyCb(page, usage, down);
                        }
                        return;
                    }
                    if (releasable && down == 2) {
                        bool heldByAnyone = false;
                        {
                            std::lock_guard<std::mutex> lk(g_mtx);
                            auto sit = g_sessions.find(s->id);
                            if (sit == g_sessions.end() || sit->second.get() != s.get() ||
                                s->mediaRetired.load(std::memory_order_acquire)) return;
                            heldByAnyone = g_externalOwnerKeys.count(key) != 0;
                            for (const auto &other : g_sessions) {
                                if (heldByAnyone) break;
                                if (other.second && other.second->ownerKeys.count(key)) heldByAnyone = true;
                            }
                        }
                        if (!heldByAnyone) {
                            if (auto keyCb = g_key_cb.load(std::memory_order_acquire))
                                (void)keyCb(page, usage, down);
                        }
                        return;
                    }
                    {
                        std::lock_guard<std::mutex> lk(g_mtx);
                        auto sit = g_sessions.find(s->id);
                        if (sit == g_sessions.end() || sit->second.get() != s.get() ||
                            s->mediaRetired.load(std::memory_order_acquire)) return;
                        if (releasable && down == 1 && !s->ownerKeys.count(key) && s->ownerKeys.size() >= 64) return;
                    }
                    auto keyCb = g_key_cb.load(std::memory_order_acquire);
                    if (!keyCb || !keyCb(page, usage, down)) return;
                    if (releasable && down == 1) {
                        // Always record a delivered hold on `s` so teardown's
                        // release_owner_input(dead) releases it even if `s` was
                        // removed from `g_sessions` mid-callback.
                        std::lock_guard<std::mutex> lk(g_mtx);
                        s->ownerKeys.insert(key);
                        if (g_ownerKeys.size() < 256) g_ownerKeys.insert(key);
                    }
                }
            } catch (...) {}
        });
        ensure_owner_input_release_worker();
        auto releaseOnClose = [weakControlSession]() {
            auto s = weakControlSession.lock();
            if (!s || s->guest) return;
            std::lock_guard<std::mutex> lk(g_mtx);
            if ((s->ownerContacts.empty() && s->ownerKeys.empty()) || s->ownerInputReleaseQueued) return;
            s->ownerInputReleaseQueued = true;
            g_ownerInputReleasePending.push_back(weakControlSession);
            g_ownerInputReleaseCv.notify_one();
        };
        control->onClosed(releaseOnClose);
        control->onError([releaseOnClose](const std::string &) { releaseOnClose(); });
    }

    // File transfer channel: the browser sends JSON control (get/put) + raw binary
    // chunks; we reply with JSON + raw binary chunks, all P2P. Reliable+ordered
    // (default) so bytes cannot drop or reorder.
    // Replies are routed to the requesting channel, but v1 still has one
    // process-global upload slot in the daemon and no transfer ids. Do not expose
    // it to independently scoped native controllers; native files stay
    // fail-closed until the v2 channel is session-owned end to end.
    // Admin-browser and LAN sessions remain unchanged.
    if (!permissions.scoped && (permissions.filesRead || permissions.filesWrite)) {
        auto filesDc = pc->createDataChannel("files");
        sess->filesDc = filesDc;
        uint64_t filesId = 0;
        {
            std::lock_guard<std::mutex> lk(g_files_mtx);
            filesId = g_next_files_id++;
            g_files_channels[filesId] = filesDc;
        }
        sess->filesId = filesId;
        void *token = reinterpret_cast<void *>(static_cast<uintptr_t>(filesId));
        filesDc->onOpen([id]() {
            wlog("session " + id + " files channel open");
        });
        filesDc->onMessage([permissions, token](rtc::message_variant msg) {
            auto filesCb = g_files_cb.load(std::memory_order_acquire);
            if (!filesCb) return;
            if (std::holds_alternative<std::string>(msg)) {
                const std::string &s = std::get<std::string>(msg);
                std::string operation;
                try {
                    const auto event = json::parse(s);
                    operation = event.value("op", "");
                } catch (...) {
                    return;
                }
                if (!rctl::webRTCFilesMessageAllowed(permissions, false, operation)) return;
                filesCb(reinterpret_cast<const uint8_t *>(s.data()), s.size(), 0, token);
            } else {
                if (!rctl::webRTCFilesMessageAllowed(permissions, true, "")) return;
                const auto &b = std::get<rtc::binary>(msg);
                filesCb(reinterpret_cast<const uint8_t *>(b.data()), b.size(), 1, token);
            }
        });
        filesDc->onClosed([filesId]() {
            std::lock_guard<std::mutex> lk(g_files_mtx);
            g_files_channels.erase(filesId);
        });
    }

    // The browser sends Opus microphone frames on mic-in. Decode once and route
    // PCM to the device speaker, app microphone input, or both. Reliable+ordered
    // matches the other audio channels and preserves simple burst semantics.
    if (permissions.microphoneTalk) {
        auto micIn = pc->createDataChannel("mic-in");
        sess->micIn = micIn;
        std::weak_ptr<Session> weakMic = sess;
        micIn->onMessage([lease, weakMic, id](rtc::message_variant msg) {
            if (!authorized(lease)) return;
            if (!std::holds_alternative<rtc::binary>(msg)) return;
            const auto &b = std::get<rtc::binary>(msg);
            auto session = weakMic.lock(); if (!session) return;
            std::lock_guard<std::mutex> gate(session->sendGate);
            if (!authorized(lease)) return;
            mic_play_opus(reinterpret_cast<const uint8_t *>(b.data()), b.size(),
                          session->guest ? session->talkRoute.load() : session->controllerTalkRoute.load(), id, session->guest);
        });
        micIn->onClosed([id]() { mic_teardown_owner(id); });
    }

    publish_and_offer(id, sess);
}

static void route_session(const char *id, void (*send)(void *ctx, const char *json), void *ctx, bool relay) {
    if (!id || !send) return;
    std::lock_guard<std::mutex> lk(g_mtx);
    g_session_send[std::string(id)] = SessionSender{send, ctx, relay};
    if (relay && ctx && !g_routeOwners.count(ctx)) g_routeOwners[ctx] = g_nextRouteOwner++;
}
extern "C" void rctl_webrtc_route_session(const char *id, void (*send)(void *ctx, const char *json), void *ctx) {
    route_session(id, send, ctx, false);
}
extern "C" void rctl_webrtc_route_relay_session(const char *id, void (*send)(void *ctx, const char *json), void *ctx) {
    route_session(id, send, ctx, true);
}
// The route owner's number for a relay-routed id, or 0 (none, or a local route).
static uint64_t relay_route_owner_locked(const std::string &id) {
    auto route = g_session_send.find(id);
    if (route == g_session_send.end() || !route->second.relay) return 0;
    auto owner = g_routeOwners.find(route->second.ctx);
    return owner == g_routeOwners.end() ? 0 : owner->second;
}

extern "C" void rctl_webrtc_unroute_session(const char *id) {
    if (!id) return;
    std::lock_guard<std::mutex> lk(g_mtx);
    auto auth = g_authorizations.find(id);
    if (auth != g_authorizations.end()) {
        auth->second.lease->retired = true;
        g_authorizations.erase(auth);
    }
    // A retirement that is still running or unconfirmed keeps its route, so
    // the `closed` it owes reaches the relay. The owner's disconnect
    // (rctl_webrtc_close_owner) still removes it unconditionally.
    const std::string key(id);
    const bool awaitingClosed = g_closedOwed.count(key) || g_closePending.count(key) || g_operationsDestroying.count(key) ||
                                g_guestRetiring.count(key) || g_guestOperationsRetiring.count(key) ||
                                g_controllerOperationsRetiring.count(key);
    if (awaitingClosed && g_session_send.count(key)) g_unrouteAfterClosed.insert(key);
    else g_session_send.erase(key);
}

extern "C" void rctl_webrtc_close_owner(void *ctx) {
    if (!ctx) return;
    std::vector<std::shared_ptr<Session>> closing;
    {
        std::lock_guard<std::mutex> lk(g_mtx);
        for (auto it = g_session_send.begin(); it != g_session_send.end();) {
            if (it->second.ctx != ctx) { ++it; continue; }
            auto auth = g_authorizations.find(it->first);
            if (auth != g_authorizations.end()) {
                auth->second.lease->retired = true;
                g_authorizations.erase(auth);
            }
            auto session = g_sessions.find(it->first);
            if (session != g_sessions.end()) closing.push_back(take_session_locked(session));
            // Nothing can reach this transport any more.
            g_closedOwed.erase(it->first);
            g_closePending.erase(it->first);
            g_unrouteAfterClosed.erase(it->first);
            it = g_session_send.erase(it);
        }
        // A later owner, even at the same address, gets a new number.
        g_routeOwners.erase(ctx);
    }
    // Callback draining and PeerConnection destruction must run outside g_mtx.
    for (auto &session : closing) destroy_session(std::move(session), true);
}

// The local browser sends {kind, payload}; wrap it with the session id into the
// {type, id, kind, payload} envelope handle_signal expects, and dispatch. The
// local socket opened and owns its session itself (core/net/Term.mm), so only
// the browser's answer and candidates are forwarded: never an open, close,
// authorization reply or offer, with which a LAN peer (or a local process
// without an Origin in Relay-only mode) could replace its session by a scoped
// one under another controller's identity.
extern "C" void rctl_webrtc_handle_local_signal(const char *id, const char *browser_json) {
    if (!id || !browser_json) return;
    // Copying the payload below recurses once per nesting level.
    if (!rctl::ops::nestingWithin(browser_json, strlen(browser_json))) return;
    json b;
    try { b = json::parse(browser_json); } catch (...) { return; }
    if (!b.is_object() || !b.contains("kind") || !b["kind"].is_string()) return;
    const auto kind = b["kind"].get<std::string>();
    if (kind != "answer" && kind != "candidate") return;
    json m = {{"type", "webrtc_signal"}, {"id", std::string(id)}, {"kind", kind}};
    if (b.contains("payload")) m["payload"] = b["payload"];
    rctl_webrtc_handle_signal(m.dump().c_str());
}

extern "C" void rctl_webrtc_set_sender(void (*send)(const char *)) {
    g_send.store(send, std::memory_order_release);
    wlog("bridge ready");
    static std::once_flag watchdog;
    std::call_once(watchdog, [] {
        std::thread([] {
            for (;;) {
                {
                    std::unique_lock<std::mutex> lk(g_mtx);
                    auto idle = [] {
                        return g_authorizations.empty() && g_guestRetiring.empty() && g_guestOperationsRetiring.empty() &&
                               g_controllerOperationsRetiring.empty() && g_closedOwed.empty() && g_closePending.empty();
                    };
                    if (idle()) {
                        g_authWatchCv.wait(lk, [&] { return !idle(); });
                    } else {
                        g_authWatchCv.wait_for(lk, std::chrono::seconds(1));
                    }
                }
                authorization_tick(authorization_now());
            }
        }).detach();
    });
}

extern "C" void rctl_webrtc_set_viewer_cb(void (*cb)(bool)) {
    g_viewer_cb.store(cb, std::memory_order_release);
}

extern "C" void rctl_webrtc_set_camera_viewer_cb(void (*cb)(bool)) {
    g_camera_viewer_cb.store(cb, std::memory_order_release);
}

extern "C" void rctl_webrtc_set_keyframe_cb(void (*cb)(void)) {
    g_keyframe_cb.store(cb, std::memory_order_release);
}

extern "C" void rctl_webrtc_set_camera_keyframe_cb(void (*cb)(void)) {
    g_camera_keyframe_cb.store(cb, std::memory_order_release);
}

extern "C" void rctl_webrtc_set_guest_input_cb(
    void (*event)(const char *, double, int, int, int, int, double, double),
    bool (*end)(const char *, bool)) {
    g_guest_event_cb.store(event, std::memory_order_release);
    g_guest_end_cb.store(end, std::memory_order_release);
}

extern "C" void rctl_webrtc_set_input_cb(bool (*touch)(int, int, double, double),
                                         bool (*key)(int, int, int)) {
    g_touch_cb.store(touch, std::memory_order_release);
    g_key_cb.store(key, std::memory_order_release);
}
extern "C" void rctl_webrtc_set_pointer_cb(rctl_pointer_request cb) {
    g_pointer_cb.store(cb, std::memory_order_release);
}

extern "C" void rctl_webrtc_set_files_cb(void (*cb)(const uint8_t *, size_t, int, void *)) {
    g_files_cb.store(cb, std::memory_order_release);
}

static void broadcast_state(std::vector<std::shared_ptr<rtc::DataChannel>> channels, const std::string &message) {
    for (const auto &dc : channels) {
        if (!dc || !dc->isOpen()) continue;
        try { dc->send(message); } catch (...) {}
    }
}

extern "C" void rctl_webrtc_set_orientation(uint8_t orientation) {
    if (orientation < 1 || orientation > 4) return;
    std::vector<std::shared_ptr<rtc::DataChannel>> channels;
    std::string message;
    {
        std::lock_guard<std::mutex> lk(g_mtx);
        g_orientation = orientation;
        if (g_state_dcs.empty()) return;
        channels = g_state_dcs;
        message = state_message_locked();
    }
    broadcast_state(std::move(channels), message);
}

extern "C" void rctl_webrtc_set_quality(int fps, double scale, int bitrate) {
    if (fps <= 0 || !(scale > 0) || bitrate <= 0) return;
    std::vector<std::shared_ptr<rtc::DataChannel>> channels;
    std::string message;
    {
        std::lock_guard<std::mutex> lk(g_mtx);
        if (g_quality.known && g_quality.fps == fps && g_quality.scale == scale && g_quality.bitrate == bitrate) return;
        g_quality = QualityState{true, fps, scale, bitrate};
        if (g_state_dcs.empty()) return;
        channels = g_state_dcs;
        message = state_message_locked();
    }
    broadcast_state(std::move(channels), message);
}

// A retired or closed channel resolves to nothing. There is deliberately no
// fallback to another session's channel: a misrouted reply is worse than a
// client-side timeout.
static std::shared_ptr<rtc::DataChannel> files_channel_for(void *sender_token) {
    const auto filesId = static_cast<uint64_t>(reinterpret_cast<uintptr_t>(sender_token));
    if (!filesId) return nullptr;
    std::shared_ptr<rtc::DataChannel> dc;
    {
        std::lock_guard<std::mutex> lk(g_files_mtx);
        auto it = g_files_channels.find(filesId);
        if (it == g_files_channels.end()) return nullptr;
        dc = it->second.lock();
        if (!dc) {
            g_files_channels.erase(it);
            return nullptr;
        }
    }
    return dc->isOpen() ? dc : nullptr;
}

extern "C" void rctl_webrtc_files_send_text_to(void *sender_token, const char *s) {
    if (!s) return;
    if (auto dc = files_channel_for(sender_token)) { try { dc->send(std::string(s)); } catch (...) {} }
}

extern "C" void rctl_webrtc_files_send_binary_to(void *sender_token, const uint8_t *data, size_t len) {
    if (!data || !len) return;
    if (auto dc = files_channel_for(sender_token)) {
        rtc::binary b(reinterpret_cast<const std::byte *>(data),
                      reinterpret_cast<const std::byte *>(data + len));
        try { dc->send(std::move(b)); } catch (...) {}
    }
}

extern "C" uint64_t rctl_webrtc_files_buffered_for(void *sender_token) {
    auto dc = files_channel_for(sender_token);
    return dc ? (uint64_t)dc->bufferedAmount() : 0;
}

extern "C" bool rctl_webrtc_files_channel_alive(void *sender_token) {
    return files_channel_for(sender_token) != nullptr;
}

static void authorization_tick(double now) {
    std::vector<std::pair<std::string, json>> challenges;
    std::vector<std::pair<std::string, std::shared_ptr<Session>>> expired;
    {
        std::lock_guard<std::mutex> lk(g_mtx);
        for (auto it = g_authorizations.begin(); it != g_authorizations.end();) {
            auto &lease = *it->second.lease;
            if (lease.expired(now)) {
                lease.retired = true;
                std::shared_ptr<Session> dead;
                auto session = g_sessions.find(it->first);
                if (session != g_sessions.end()) dead = take_session_locked(session);
                if (g_session_send.count(it->first) && !g_closedOwed.count(it->first)) {
                    g_closePending.insert(it->first);
                }
                expired.emplace_back(it->first, std::move(dead));
                it = g_authorizations.erase(it);
                continue;
            }
            if (lease.challengeDue(now)) {
                unsigned char bytes[32];
                arc4random_buf(bytes, sizeof(bytes));
                static const char hex[] = "0123456789abcdef";
                char nonceBuf[64];
                for (size_t i = 0; i < sizeof(bytes); ++i) {
                    nonceBuf[i * 2] = hex[bytes[i] >> 4];
                    nonceBuf[i * 2 + 1] = hex[bytes[i] & 15];
                }
                std::string nonce(nonceBuf, sizeof(nonceBuf));
                lease.challenge(nonce, now);
                challenges.emplace_back(it->first, json{{"nonce", std::move(nonce)}, {"authorization_revision", lease.revision}});
            }
            ++it;
        }
    }
    // Tear down expired sessions first; do not emit unsolicited `close` yet
    // because the relay treats a device-initiated `close` as confirmed cleanup.
    // The retiring loop below sends `close` (or `closed` if a relay `close`
    // arrived meanwhile) only after operations cleanup and any guest-input
    // fence succeed.
    std::set<std::string> attemptedEnd;
    for (auto &entry : expired) {
        if (entry.second) attemptedEnd.insert(entry.first);
        destroy_session(std::move(entry.second), true);
    }
    for (auto &entry : challenges) send_signal(entry.first, "authorization_challenge", entry.second);
    std::set<std::string> retiring;
    {
        std::lock_guard<std::mutex> lock(g_mtx);
        retiring = g_guestRetiring;
        retiring.insert(g_guestOperationsRetiring.begin(), g_guestOperationsRetiring.end());
        retiring.insert(g_controllerOperationsRetiring.begin(), g_controllerOperationsRetiring.end());
        retiring.insert(g_closedOwed.begin(), g_closedOwed.end());
        retiring.insert(g_closePending.begin(), g_closePending.end());
    }
    for (const auto &id : retiring) {
        bool operationsPending = false, controllerPending = false, inputPending = false;
        bool destroying = false, owed = false, closePending = false, alive = false;
        {
            std::lock_guard<std::mutex> lock(g_mtx);
            destroying = g_operationsDestroying.count(id) != 0;
            alive = g_sessions.count(id) != 0;
            operationsPending = g_guestOperationsRetiring.count(id) != 0;
            controllerPending = g_controllerOperationsRetiring.count(id) != 0;
            inputPending = g_guestRetiring.count(id) != 0;
            owed = g_closedOwed.count(id) != 0;
            closePending = g_closePending.count(id) != 0;
        }
        if (destroying || alive || (!operationsPending && !controllerPending && !inputPending && !owed && !closePending)) continue;
        // destroy_session() just attempted opsEnd/controllerEnd in this tick;
        // if either is still pending, defer its retry to the next tick (or a
        // relay `close`) instead of retrying twice back-to-back.
        if (attemptedEnd.count(id) && (operationsPending || controllerPending)) continue;
        if (operationsPending) {
            auto opsEnd = g_guest_operations_end.load(std::memory_order_acquire);
            if (!opsEnd || !opsEnd(id.c_str())) continue;
            std::lock_guard<std::mutex> lock(g_mtx);
            g_guestOperationsRetiring.erase(id);
        }
        if (controllerPending) {
            auto controllerEnd = g_controller_operations_end.load(std::memory_order_acquire);
            if (!controllerEnd || !controllerEnd(id.c_str())) continue;
            std::lock_guard<std::mutex> lock(g_mtx);
            g_controllerOperationsRetiring.erase(id);
            forget_controller_principal_locked(id);
        }
        if (inputPending && !guest_input_fence(id)) continue;
        SessionSender sender;
        const char *finalKind = nullptr;
        {
            std::lock_guard<std::mutex> lock(g_mtx);
            if (has_pending_cleanup_locked(id)) continue;
            if (g_closedOwed.erase(id)) {
                finalKind = "closed";
                sender = take_sender_locked(id);
                if (g_unrouteAfterClosed.erase(id)) g_session_send.erase(id);
            } else if (g_closePending.erase(id)) {
                finalKind = "close";
                sender = take_sender_locked(id);
                if (g_unrouteAfterClosed.erase(id)) g_session_send.erase(id);
            }
        }
        if (finalKind) dispatch_signal(sender, id, finalKind, nullptr);
    }
}

extern "C" void rctl_webrtc_handle_signal(const char *jsonStr) {
    if (!jsonStr) return;
    // Payloads are copied below; a deeply nested one would recurse past the
    // relay or signaling thread's stack.
    if (!rctl::ops::nestingWithin(jsonStr, strlen(jsonStr))) return;
    json m;
    try { m = json::parse(jsonStr); } catch (...) { return; }
    if (!m.is_object() || !m.contains("id") || !m["id"].is_string() ||
        !m.contains("kind") || !m["kind"].is_string()) return;
    std::string id = m["id"].get<std::string>();
    std::string kind = m["kind"].get<std::string>();
    if (id.empty() || id.size() > 256) return;

    if (kind == "authorization_renew") {
        { std::lock_guard<std::mutex> lk(g_mtx); if (!relay_route_owner_locked(id)) return; }
        const auto p = m.value("payload", json::object());
        if (!p.is_object() || !p.contains("authorization_revision") || !p["authorization_revision"].is_number_integer() ||
            !p.contains("nonce") || !p["nonce"].is_string()) return;
        json pending;
        std::shared_ptr<rctl::ControllerAuthorizationLease> lease;
        {
            std::lock_guard<std::mutex> lk(g_mtx);
            auto it = g_authorizations.find(id);
            if (it == g_authorizations.end()) return;
            lease = it->second.lease;
            double remaining=rctl::ControllerAuthorizationLease::lifetime;
            if(it->second.guest) {
                if(!p.contains("remaining_ms") || !p["remaining_ms"].is_number_integer())return;
                int64_t ms=p["remaining_ms"].get<int64_t>();if(ms<1 || ms>20000)return;
                remaining=(double)ms/1000;
            }
            if (!lease->renew(p["authorization_revision"].get<int64_t>(), p["nonce"].get<std::string>(), authorization_now(),remaining)) return;
            if (it->second.guest) {
                if (auto renewCb = g_guest_operations_renew.load(std::memory_order_acquire))
                    renewCb(id.c_str(), lease->expiresAt);
            }
            if (it->second.guest && g_guestInputOwner == id) {
                // Held input follows only protected device-issued lease replies,
                // never a browser heartbeat or another session's renewal.
                if (auto eventCb = g_guest_event_cb.load(std::memory_order_acquire))
                    eventCb(id.c_str(), lease->expiresAt, 2, 0, 0, 0, 0, 0);
            }
            if (!it->second.opened) { pending = it->second.payload; it->second.opened = true; }
        }
        if (pending.is_object()) {
            rctl::WebRTCPermissions permissions;
            if(pending.value("access_mode",std::string())=="guest-v1") {
                if(!rctl::guestWebRTCPermissions(pending["permissions"].get<std::vector<std::string>>(),permissions))return;
            } else permissions = rctl::scopedWebRTCPermissions(pending["scopes"].get<std::vector<std::string>>());
            try {
                if (permissions.guest && (permissions.inputTouch || permissions.inputKeyboard || permissions.inputText || permissions.inputButtons) &&
                    !guest_input_fence("_guest_preflight")) {
                    throw std::runtime_error("SpringBoard guest input protocol unavailable");
                }
                start_session(id, pending.value("ice", json::array()), pending.value("role", std::string("screen")) == "camera", permissions, lease);
            } catch (...) {
                std::shared_ptr<Session> dead;
                {
                    std::lock_guard<std::mutex> lk(g_mtx);
                    auto auth = g_authorizations.find(id);
                    if (auth != g_authorizations.end()) {
                        auth->second.lease->retired = true;
                        g_authorizations.erase(auth);
                    }
                    auto it = g_sessions.find(id);
                    if (it != g_sessions.end()) dead = take_session_locked(it);
                    if (g_session_send.count(id) && !g_closedOwed.count(id)) {
                        g_closePending.insert(id);
                        g_authWatchCv.notify_one();
                    }
                }
                destroy_session(std::move(dead), true);
                SessionSender sender;
                bool emitClose = false;
                {
                    std::lock_guard<std::mutex> lk(g_mtx);
                    if (!has_pending_cleanup_locked(id) && !g_closedOwed.count(id) && g_closePending.erase(id)) {
                        sender = take_sender_locked(id);
                        emitClose = true;
                    }
                }
                if (emitClose) dispatch_signal(sender, id, "close", nullptr);
                rctl_webrtc_unroute_session(id.c_str());
                wlog("authorized session setup failed " + id);
            }
        }
        return;
    }

    if (kind == "open") {
        wlog("session open " + id);
        json payload = m.contains("payload") ? m["payload"] : json::array();
        json ice = payload;
        bool camera = false;
        rctl::WebRTCPermissions permissions = rctl::legacyWebRTCPermissions();
        // Scopes, guest grants, controller identity and leases are relay
        // assertions: an open that carries any of them is honored only on a
        // route a relay client installed, never on a local /ws/signal route.
        if (payload.is_object()) {
            static const char *const relayOnly[] = {"access_mode", "permissions", "allow_direct", "scopes",
                                                    "authorization_revision", "controller_id"};
            bool asserted = false;
            for (const char *field : relayOnly) asserted = asserted || payload.contains(field);
            if (asserted) {
                std::lock_guard<std::mutex> lk(g_mtx);
                if (!relay_route_owner_locked(id)) { wlog("session open with relay fields refused on a local route " + id); return; }
            }
        }
        if (payload.is_object()) {
            if (payload.contains("role") && (!payload["role"].is_string() || (payload["role"]!="screen" && payload["role"]!="camera" && payload["role"]!="operations"))) return;
            ice = payload.contains("ice") ? payload["ice"] : json::array();
            camera = payload.value("role", std::string("screen")) == "camera";
            if(payload.contains("access_mode")) {
                if(!payload["access_mode"].is_string() || payload["access_mode"]!="guest-v1" ||
                   !payload.contains("permissions") || !payload["permissions"].is_array() ||
                   !payload.contains("authorization_revision") || !payload.contains("allow_direct") || !payload["allow_direct"].is_boolean())return;
                std::vector<std::string> rights;
                for(const auto &right:payload["permissions"]) {if(!right.is_string())return;rights.push_back(right.get<std::string>());}
                if(!rctl::guestWebRTCPermissions(rights,permissions))return;
            } else if (payload.contains("scopes")) {
                std::vector<std::string> scopes;
                if (!payload["scopes"].is_array()) return;
                for (const auto &scope : payload["scopes"]) {
                    if (!scope.is_string()) return;
                    scopes.push_back(scope.get<std::string>());
                }
                permissions = rctl::scopedWebRTCPermissions(scopes);
            }
        }
        if (payload.is_object() && payload.value("role", std::string("screen")) == "operations" && !permissions.guest) return;
        if (permissions.guest && payload.value("role", std::string("screen")) == "screen" && !permissions.screenView) return;
        if ((camera && !permissions.camera) || (!camera && !permissions.screenView && !permissions.guest)) {
            wlog("session open rejected by scoped media permission " + id);
            return;
        }
        // Controller identity v1 exists only on a revision-bearing native
        // controller open; anywhere else the envelope is malformed.
        const bool identified = payload.is_object() && payload.contains("controller_id");
        if (identified && (!permissions.scoped || permissions.guest || !payload.contains("authorization_revision"))) return;
        if (permissions.scoped && payload.contains("authorization_revision")) {
            if (!payload["authorization_revision"].is_number_integer()) return;
            int64_t revision = payload["authorization_revision"].get<int64_t>();
            if (revision < 1 || revision > 9007199254740991LL) return;
            std::string principal;
            if (identified) {
                if (!payload["controller_id"].is_string()) return;
                principal = rctl::controllerPrincipal(payload["controller_id"].get<std::string>(), revision);
                if (principal.empty()) return;
            }
            {
                std::lock_guard<std::mutex> lk(g_mtx);
                // A principal is the relay connection's: the same controller
                // id and revision from another relay is another principal.
                const uint64_t routeOwner = relay_route_owner_locked(id);
                if (!routeOwner) return;
                if (!principal.empty()) principal = "relay-" + std::to_string(routeOwner) + "/" + principal;
                if (!g_session_send.count(id) || g_authorizations.count(id) || g_sessions.count(id) || g_guestRetiring.count(id) ||
                    g_guestOperationsRetiring.count(id) || g_controllerOperationsRetiring.count(id) ||
                    g_operationsDestroying.count(id) || g_closedOwed.count(id) || g_closePending.count(id) ||
                    g_authorizations.size() + g_guestRetiring.size() + g_guestOperationsRetiring.size() + g_controllerOperationsRetiring.size() +
                    g_closedOwed.size() + g_closePending.size() >= 512) return;
                g_authorizations.emplace(id, AuthorizedOpen{std::make_shared<rctl::ControllerAuthorizationLease>(revision, authorization_now()), payload, permissions.guest, std::move(principal)});
                g_authWatchCv.notify_one();
            }
            authorization_tick(authorization_now());
            return; // No SDP, media or input before a current-grant challenge reply.
        }
        // libdatachannel throws on setup failures; an exception must not leave
        // this extern "C" entry point and take rctld (and LAN control) down.
        try {
            start_session(id, ice, camera, permissions);
        } catch (const std::exception &e) {
            rctl_webrtc_handle_signal(json{{"id", id}, {"kind", "close"}}.dump().c_str());
            send_signal(id, "close", nullptr);
            wlog(std::string("session setup failed ") + id + ": " + e.what());
        } catch (...) {
            rctl_webrtc_handle_signal(json{{"id", id}, {"kind", "close"}}.dump().c_str());
            send_signal(id, "close", nullptr);
            wlog("session setup failed " + id);
        }
        return;
    }
    if (kind == "close") {
        // Move the session out under the lock, then tear it down OUTSIDE the lock
        // via destroy_session() (which detaches callbacks before the last ref
        // drops -- see its note; doing this under g_mtx would deadlock).
        std::shared_ptr<Session> dead;
        {
            std::lock_guard<std::mutex> lk(g_mtx);
            g_closePending.erase(id);
            auto auth = g_authorizations.find(id);
            if (auth != g_authorizations.end()) {
                auth->second.lease->retired = true;
                g_authorizations.erase(auth);
            }
            auto it = g_sessions.find(id);
            if (it != g_sessions.end()) dead = take_session_locked(it);
        }
        destroy_session(dead, true);
        bool needsFence = false, destroying = false;
        bool operationsReleased = true, controllerReleased = true;
        {
            std::lock_guard<std::mutex> lk(g_mtx);
            needsFence = g_guestRetiring.count(id) != 0;
            destroying = g_operationsDestroying.count(id) != 0;
            operationsReleased = !g_guestOperationsRetiring.count(id);
            controllerReleased = !g_controllerOperationsRetiring.count(id);
        }
        // Another thread (an expiry, a replaced session) is still tearing this
        // id down and owns its end calls. Answer `close`; the watchdog sends
        // `closed` when that teardown has finished.
        if (destroying) {
            owe_closed(id);
            send_signal(id, "close", nullptr);
            return;
        }
        auto opsEnd = g_guest_operations_end.load(std::memory_order_acquire);
        if (!operationsReleased && opsEnd && opsEnd(id.c_str())) {
            std::lock_guard<std::mutex> lk(g_mtx); g_guestOperationsRetiring.erase(id); operationsReleased = true;
        }
        auto controllerEnd = g_controller_operations_end.load(std::memory_order_acquire);
        if (!controllerReleased && controllerEnd && controllerEnd(id.c_str())) {
            std::lock_guard<std::mutex> lk(g_mtx);
            g_controllerOperationsRetiring.erase(id);
            forget_controller_principal_locked(id);
            controllerReleased = true;
        }
        const bool released = operationsReleased && controllerReleased && (!needsFence || guest_input_fence(id));
        SessionSender sender;
        bool confirmNow = false;
        {
            std::lock_guard<std::mutex> lk(g_mtx);
            g_closePending.erase(id);
            if (released && !has_pending_cleanup_locked(id)) {
                confirmNow = true;
                g_closedOwed.erase(id);
                sender = take_sender_locked(id);
                if (g_unrouteAfterClosed.erase(id)) g_session_send.erase(id);
            } else {
                g_closedOwed.insert(id);
                g_authWatchCv.notify_one();
                sender = take_sender_locked(id);
            }
        }
        dispatch_signal(sender, id, confirmNow ? "closed" : "close", nullptr);
        return;
    }

    std::shared_ptr<Session> session;
    {
        std::lock_guard<std::mutex> lk(g_mtx);
        auto it = g_sessions.find(id);
        if (it != g_sessions.end()) session = it->second;
    }
    if (!session || !session->pc) return;
    const auto &pc = session->pc;

    json p = m.contains("payload") ? m["payload"] : json::object();
    try {
        std::lock_guard<std::mutex> negotiation(session->negotiation);
        if (kind == "answer") {
            pc->setRemoteDescription(rtc::Description(p.value("sdp", std::string()), kind));
        } else if (kind == "offer") {
            // The device is the only offerer and nothing renegotiates. Applying
            // a controller offer would roll back the device's own offer, and
            // with auto-negotiation off nothing would answer it.
            wlog("session " + id + " ignored a controller offer");
        } else if (kind == "candidate") {
            pc->addRemoteCandidate(
                rtc::Candidate(p.value("candidate", std::string()), p.value("mid", std::string())));
        }
    } catch (const std::exception &e) {
        wlog(std::string("signal error: ") + e.what());
    }
}

// Feed one encoded Annex-B access unit to every open video track. The H.264 RTP
// packetizer fragments it into MTU-sized RTP packets; loss is repaired by NACK,
// and the browser's jitter buffer absorbs timing. Whole-AU send (no chunking).
static void push_video_au(const uint8_t *data, size_t len, bool keyframe, uint64_t pts_us, bool camera) {
    if (!data || len == 0) return;
    if ((camera ? g_camera_track_count : g_screen_track_count).load(std::memory_order_acquire) == 0) return;

    thread_local std::vector<std::shared_ptr<Session>> sessions;
    struct ClearGuard {
        std::vector<std::shared_ptr<Session>> &v;
        ~ClearGuard() { v.clear(); }
    } clearSessions{sessions};
    sessions.clear();
    {
        std::lock_guard<std::mutex> lk(g_mtx);
        const auto &tracks = camera ? g_camera_tracks : g_tracks;
        if (tracks.empty()) return;
        for (const auto &entry : g_sessions)
            if (entry.second->camera == camera && entry.second->track) sessions.push_back(entry.second);
    }
    if (sessions.empty()) return;

    thread_local rtc::binary au;
    au.assign(reinterpret_cast<const std::byte *>(data),
              reinterpret_cast<const std::byte *>(data + len));
    rtc::FrameInfo info(duration<double>((double)pts_us / 1e6));
    info.isKeyFrame = keyframe;

    for (auto &session : sessions) {
        auto &t = session->track;
        std::lock_guard<std::mutex> send(session->sendGate);
        if (!authorized(session->lease) || !t->isOpen()) continue;
        try { t->sendFrame(au, info); } catch (...) {}
    }

    if (au.capacity() > (2u << 20) && len <= (512u << 10)) {
        rtc::binary().swap(au);
    }

    if (keyframe) {
        wlog(std::string(camera ? "camera keyframe " : "keyframe ") +
             std::to_string(len) + "B -> " + std::to_string(sessions.size()) + " track(s)");
    }
}

extern "C" void rctl_webrtc_push_au(const uint8_t *data, size_t len, bool keyframe, uint64_t pts_us) {
    push_video_au(data, len, keyframe, pts_us, false);
}

extern "C" void rctl_webrtc_push_camera_au(const uint8_t *data, size_t len, bool keyframe, uint64_t pts_us) {
    push_video_au(data, len, keyframe, pts_us, true);
}

// Encode captured 48kHz PCM to Opus and send every open audio DataChannel. Opus
// needs fixed 20ms frames (960 samples/channel @ 48kHz), so accumulate and drain.
// Wire format per message: [1B channels][Opus frame] -- the browser configures a
// WebCodecs Opus decoder from the channel count, then decodes each frame.
// Each packet is sent under its session's audioGate after re-checking the
// retirement fence. destroy_session marks the session retired before taking
// the gate, so a send either completes before the drain or is skipped.
static void send_opus_packet(const std::vector<AudioTarget> &targets,
                             int channels, const unsigned char *out, int n,
                             size_t maxBuffered) {
    if (n <= 0 || targets.empty()) return;
    rtc::binary msg(1 + (size_t)n);
    msg[0] = static_cast<std::byte>(channels);
    std::memcpy(msg.data() + 1, out, (size_t)n);
    for (const auto &target : targets) {
        std::lock_guard<std::mutex> gate(target.session->audioGate);
        if (target.session->mediaRetired.load(std::memory_order_acquire)) continue;
        const auto &channel = target.channel;
        try {
            if (channel->isOpen() && channel->bufferedAmount() <= maxBuffered) channel->send(msg);
        } catch (...) {}
    }
}

// Copies the listeners whose lease is current. LAN sessions have no lease.
// Called with g_mtx held, so the lease fields are read consistently.
static void authorized_audio_targets_locked(const std::vector<AudioTarget> &all, std::vector<AudioTarget> &out) {
    const double now = authorization_now();
    for (const auto &target : all) {
        const auto &session = target.session;
        if (session->mediaRetired.load(std::memory_order_acquire)) continue;
        if (session->lease && !session->lease->authorized(now)) continue;
        out.push_back(target);
    }
}

extern "C" void rctl_webrtc_push_mic(const int16_t *pcm, int frames, int channels, int rate) {
    if (!pcm || frames <= 0 || channels != 1 || rate != 48000) return;
    if (g_microom_dc_count.load(std::memory_order_acquire) == 0) return;

    thread_local std::vector<AudioTarget> dcs;
    struct ClearGuard {
        std::vector<AudioTarget> &v;
        ~ClearGuard() { v.clear(); }
    } clearDcs{dcs};
    dcs.clear();
    {
        std::lock_guard<std::mutex> lk(g_mtx);
        if (g_microom_dcs.empty()) return;   // nobody listening
        authorized_audio_targets_locked(g_microom_dcs, dcs);
    }
    if (dcs.empty()) return;                 // only expired or retired listeners
    if (!g_micEnc) {
        int err = 0;
        g_micEnc = opus_encoder_create(48000, 1, OPUS_APPLICATION_VOIP, &err);
        g_micPcm.clear();
        g_micPcm_off = 0;
        if (err != 0 || !g_micEnc) { g_micEnc = nullptr; return; }
    }
    const size_t FRAME = 960;  // 20ms @ 48k mono
    const size_t MAX_BUFFERED = 256u * 1024;
    unsigned char out[4000];

    size_t in_frames = (size_t)frames;
    if (g_micPcm_off == g_micPcm.size()) {
        // Fast zero-copy path when accumulator is empty.
        g_micPcm.clear();
        g_micPcm_off = 0;
        size_t pos = 0;
        while (in_frames - pos >= FRAME) {
            int n = opus_encode(g_micEnc, pcm + pos, (int)FRAME, out, (opus_int32)sizeof out);
            send_opus_packet(dcs, 1, out, n, MAX_BUFFERED);
            pos += FRAME;
        }
        if (pos < in_frames) {
            g_micPcm.assign(pcm + pos, pcm + in_frames);
        }
        return;
    }

    if (g_micPcm.size() - g_micPcm_off > 48000) {
        g_micPcm.clear();
        g_micPcm_off = 0;
    }
    g_micPcm.insert(g_micPcm.end(), pcm, pcm + in_frames);
    while (g_micPcm.size() - g_micPcm_off >= FRAME) {
        int n = opus_encode(g_micEnc, g_micPcm.data() + g_micPcm_off, (int)FRAME, out, (opus_int32)sizeof out);
        g_micPcm_off += FRAME;
        send_opus_packet(dcs, 1, out, n, MAX_BUFFERED);
    }
    if (g_micPcm_off == g_micPcm.size()) {
        g_micPcm.clear();
        g_micPcm_off = 0;
    } else if (g_micPcm_off >= FRAME * 4) {
        g_micPcm.erase(g_micPcm.begin(), g_micPcm.begin() + (ptrdiff_t)g_micPcm_off);
        g_micPcm_off = 0;
    }
}

extern "C" void rctl_webrtc_push_audio(const int16_t *pcm, int frames, int channels,
                                       int rate, uint64_t pts_us) {
    (void)pts_us;
    if (!pcm || frames <= 0 || channels < 1 || channels > 2 || rate != 48000) return;
    if (g_audio_dc_count.load(std::memory_order_acquire) == 0) return;

    thread_local std::vector<AudioTarget> dcs;
    struct ClearGuard {
        std::vector<AudioTarget> &v;
        ~ClearGuard() { v.clear(); }
    } clearDcs{dcs};
    dcs.clear();
    {
        std::lock_guard<std::mutex> lk(g_mtx);
        if (g_audio_dcs.empty()) return;  // nobody listening
        authorized_audio_targets_locked(g_audio_dcs, dcs);
    }
    if (dcs.empty()) return;              // only expired or retired listeners

    // The encoder state is only touched here (single IPC thread) -> no lock needed.
    if (!g_opus || g_opus_channels != channels) {
        if (g_opus) opus_encoder_destroy(g_opus);
        int err = 0;
        g_opus = opus_encoder_create(48000, channels, OPUS_APPLICATION_AUDIO, &err);
        g_opus_channels = channels;
        g_pcm.clear();
        g_pcm_off = 0;
        if (err != 0 || !g_opus) { g_opus = nullptr; return; }
    }

    const size_t FRAME = 960;  // 20ms @ 48kHz, per channel
    const size_t FRAME_SAMPLES = FRAME * (size_t)channels;
    const size_t MAX_BUFFERED = 512u * 1024;  // drop if a channel falls behind
    unsigned char out[4000];

    size_t in_samples = (size_t)frames * (size_t)channels;
    if (g_pcm_off == g_pcm.size()) {
        // Fast zero-copy path when accumulator is empty.
        g_pcm.clear();
        g_pcm_off = 0;
        size_t pos = 0;
        while (in_samples - pos >= FRAME_SAMPLES) {
            int n = opus_encode(g_opus, pcm + pos, (int)FRAME, out, (opus_int32)sizeof out);
            send_opus_packet(dcs, channels, out, n, MAX_BUFFERED);
            pos += FRAME_SAMPLES;
        }
        if (pos < in_samples) {
            g_pcm.assign(pcm + pos, pcm + in_samples);
        }
        return;
    }

    if (g_pcm.size() - g_pcm_off > 48000u * (size_t)channels) {
        g_pcm.clear();
        g_pcm_off = 0;
    }
    g_pcm.insert(g_pcm.end(), pcm, pcm + in_samples);
    while (g_pcm.size() - g_pcm_off >= FRAME_SAMPLES) {
        int n = opus_encode(g_opus, g_pcm.data() + g_pcm_off, (int)FRAME, out, (opus_int32)sizeof out);
        g_pcm_off += FRAME_SAMPLES;
        send_opus_packet(dcs, channels, out, n, MAX_BUFFERED);
    }
    if (g_pcm_off == g_pcm.size()) {
        g_pcm.clear();
        g_pcm_off = 0;
    } else if (g_pcm_off >= FRAME_SAMPLES * 4) {
        g_pcm.erase(g_pcm.begin(), g_pcm.begin() + (ptrdiff_t)g_pcm_off);
        g_pcm_off = 0;
    }
}
