// Exercise the production registry and teardown against real libdatachannel.
// No capture/input callbacks are installed; no device or relay is contacted.
#include "../core/net/WebRTCBridge.cpp"
#include <cassert>
#include <condition_variable>
#include <set>
#include <tuple>

extern "C" bool rctl_audio_session_activate(void) { return true; }
extern "C" void rctl_audio_boost_begin(void) {}
extern "C" void rctl_audio_boost_end(void) {}
extern "C" void rctl_vmic_clear(void) {}
extern "C" int rctl_vmic_route(void) { return RCTL_TALK_SPEAKER; }
extern "C" void rctl_vmic_push_routed(const int16_t *, int) {}

static void discard(void *, const char *) {}

static void testVideoPacketBudget() {
    int owner;
    for (bool camera : {false, true}) {
        const char *id = camera ? "packet-budget-camera" : "packet-budget-screen";
        rctl_webrtc_route_relay_session(id, discard, &owner);
        start_session(id, json::array(), camera, rctl::legacyWebRTCPermissions());
        auto handler = g_sessions.at(id)->track->getMediaHandler();
        // A large synthetic Annex-B IDR exercises every FU-A fragment, including
        // the short final fragment. No actual screen or camera data is needed.
        rtc::binary frame(128 * 1024, std::byte{0x55});
        frame[0] = frame[1] = frame[2] = std::byte{0};
        frame[3] = std::byte{1};
        frame[4] = std::byte{0x65};
        auto info = std::make_shared<rtc::FrameInfo>(std::chrono::duration<double>(0));
        info->isKeyFrame = true;
        rtc::message_vector packets{rtc::make_message(frame.begin(), frame.end(), info)};
        handler->outgoingChain(packets, [](rtc::message_ptr) {});
        assert(packets.size() > 100);
        size_t markers = 0;
        size_t payloadBytes = 0;
        for (const auto &packet : packets) {
            if (packet->type == rtc::Message::Control) continue;
            // IPv6 + UDP + TURN indication allowance + maximum negotiated SRTP
            // tag must fit the minimum IPv6 MTU, not just the H.264 payload.
            constexpr size_t transportOverhead = 40 + 8 + 64 + 16;
            assert(packet->size() + transportOverhead <= 1280);
            const auto *rtp = reinterpret_cast<const rtc::RtpHeader *>(packet->data());
            const auto *payload = reinterpret_cast<const std::byte *>(rtp->getBody());
            const size_t headerSize = payload - packet->data();
            assert(packet->size() > headerSize + 2);
            assert((std::to_integer<unsigned>(payload[0]) & 0x1f) == 28);
            markers += rtp->marker() ? 1 : 0;
            payloadBytes += packet->size() - headerSize - 2;
        }
        assert(markers == 1);
        assert(payloadBytes == frame.size() - 5);
        rctl_webrtc_close_owner(&owner);
        assert(!g_sessions.count(id));
    }
    puts("Screen/camera RTP packets fit the IPv6/TURN/SRTP budget without losing NAL bytes");
}
static std::mutex challengeMutex;
static std::string challengeNonce;
static std::string lastSignalKind;
static std::string getChallengeNonce() { std::lock_guard<std::mutex> lock(challengeMutex); return challengeNonce; }
static std::string getLastSignalKind() { std::lock_guard<std::mutex> lock(challengeMutex); return lastSignalKind; }
static void clearLastSignalKind() { std::lock_guard<std::mutex> lock(challengeMutex); lastSignalKind.clear(); }
static void captureChallenge(void *, const char *raw) {
    auto message = json::parse(raw);
    const auto kind = message.value("kind", std::string());
    std::lock_guard<std::mutex> lock(challengeMutex);
    lastSignalKind = kind;
    if (kind == "authorization_challenge") challengeNonce = message["payload"]["nonce"].get<std::string>();
}

static bool endConfirmed = true;
static unsigned fencedEnds = 0;
static bool guestEnd(const char *, bool wait) { if (wait) ++fencedEnds; return !wait || endConfirmed; }
static void testGuestPolicyAndRetirement() {
    int owner;
    // The existing raw owner API accepts arbitrary integer fields. Shadow state
    // used to avoid guest/owner conflicts must not grow from discarded IDs.
    rctl_webrtc_owner_input_event(0, 0, -1, 0);
    rctl_webrtc_owner_input_event(0, 0, 11, 0);
    rctl_webrtc_owner_input_event(1, 7, 1000000, 1);
    rctl_webrtc_owner_input_event(1, 12, 1000000, 1);
    assert(g_ownerContacts.empty() && g_ownerKeys.empty());
    rctl_webrtc_owner_input_event(0, 0, 0, 0);
    rctl_webrtc_owner_input_event(1, 7, 4, 1);
    assert(g_ownerContacts.size() == 1 && g_ownerKeys.size() == 1);
    rctl_webrtc_owner_input_event(0, 2, 0, 0);
    rctl_webrtc_owner_input_event(1, 7, 4, 0);
    assert(g_ownerContacts.empty() && g_ownerKeys.empty());
    rctl_webrtc_set_guest_input_cb(nullptr, guestEnd);
    for (bool confirm : {true, false}) {
        const std::string id = confirm ? "guest-confirmed" : "guest-unconfirmed";
        rctl_webrtc_route_relay_session(id.c_str(), captureChallenge, &owner);
        const auto open = json{{"id", id}, {"kind", "open"}, {"payload", {
            {"access_mode", "guest-v1"}, {"allow_direct", true}, {"role", "screen"},
            {"authorization_revision", 1}, {"permissions", {"screen.view", "input.keyboard"}}, {"ice", json::array()}
        }}}.dump();
        rctl_webrtc_handle_signal(open.c_str());
        assert(!g_sessions.count(id) && g_authorizations.count(id));
        auto renew = json{{"id", id}, {"kind", "authorization_renew"}, {"payload", {
            {"nonce", getChallengeNonce()}, {"authorization_revision", 1}
        }}};
        // Guest renewals cannot inherit the native controller's default budget.
        rctl_webrtc_handle_signal(renew.dump().c_str());
        assert(!g_sessions.count(id));
        renew["payload"]["remaining_ms"] = 20000;
        rctl_webrtc_handle_signal(renew.dump().c_str());
        auto session = g_sessions.at(id);
        assert(session->track && session->control && session->stateDc);
        assert(!session->audioDc && !session->roomMic && !session->micIn && !session->filesDc && !session->pointer);
        assert(!session->controllerOperations && !rctl_webrtc_controller_operations_current(id.c_str()));
        assert(session->guestInput && session->lease->authorized(authorization_now()));
        assert(session->guestInput->key(7, 4, 1, true, false));
        g_guestInputOwner = id;
        endConfirmed = confirm;
        rctl_webrtc_handle_signal(json{{"id", id}, {"kind", "close"}}.dump().c_str());
        assert(!g_sessions.count(id) && !g_authorizations.count(id));
        assert(session->pc->state() == rtc::PeerConnection::State::Closed);
        assert(session->guestInput->disabled && session->guestInput->keys.empty() && g_guestInputOwner.empty());
        assert(getLastSignalKind() == (confirm ? "closed" : "close"));
        if (!confirm) {
            assert(g_guestRetiring.count(id));
            rctl_webrtc_handle_signal(json{{"id", id}, {"kind", "close"}}.dump().c_str());
            assert(getLastSignalKind() == "close" && g_guestRetiring.count(id));
            endConfirmed = true;
            rctl_webrtc_handle_signal(json{{"id", id}, {"kind", "close"}}.dump().c_str());
            assert(getLastSignalKind() == "closed" && !g_guestRetiring.count(id));
        }
        rctl_webrtc_unroute_session(id.c_str());
    }
    assert(fencedEnds == 6);
    rctl_webrtc_set_guest_input_cb(nullptr, nullptr);
    rctl_webrtc_route_relay_session("bad-guest", captureChallenge, &owner);
    rctl_webrtc_handle_signal(R"({"id":"bad-guest","kind":"open","payload":{"role":"screen","access_mode":"guest-v1","allow_direct":false,"authorization_revision":1,"permissions":["screen.view","device.control"]}})");
    assert(!g_sessions.count("bad-guest") && !g_authorizations.count("bad-guest"));
    rctl_webrtc_unroute_session("bad-guest");
    auto ownerSession = std::make_shared<Session>();
    ownerSession->pc = std::make_shared<rtc::PeerConnection>();
    g_sessions["owner-survives"] = ownerSession;
    rctl_webrtc_route_relay_session("owner-survives", discard, &owner);
    rctl_webrtc_route_relay_session("guest-sb-loss", captureChallenge, &owner);
    rctl_webrtc_handle_signal(R"({"id":"guest-sb-loss","kind":"open","payload":{"role":"screen","access_mode":"guest-v1","allow_direct":true,"authorization_revision":1,"permissions":["screen.view"],"ice":[]}})");
    rctl_webrtc_handle_signal(json{{"id","guest-sb-loss"},{"kind","authorization_renew"},{"payload",{{"nonce",getChallengeNonce()},{"authorization_revision",1},{"remaining_ms",20000}}}}.dump().c_str());
    auto view = g_sessions.at("guest-sb-loss");
    assert(view->track && !view->control && !view->guestInput);
    rctl_webrtc_guest_input_unavailable();
    assert(!g_sessions.count("guest-sb-loss") && !g_authorizations.count("guest-sb-loss"));
    assert(view->pc->state() == rtc::PeerConnection::State::Closed);
    assert(ownerSession->pc->state() != rtc::PeerConnection::State::Closed);
    rctl_webrtc_close_owner(&owner);
    puts("Guest device policy, renewal budgets, channel isolation and confirmed/unconfirmed retirement passed");
}

static void testLeaseClock() {
    rctl::ControllerAuthorizationLease lease(3, 100);
    assert(!lease.authorized(100));
    lease.challenge("first", 100);
    assert(!lease.renew(2, "first", 101));
    assert(!lease.renew(3, "wrong", 101));
    assert(lease.renew(3, "first", 110));
    assert(lease.expiresAt == 120); // delayed response buys no extra time
    assert(!lease.renew(3, "first", 111)); // one-time challenge
    assert(lease.challengeDue(111));
    lease.challenge("next", 111);
    assert(lease.renew(3, "next", 112));
    assert(lease.expiresAt == 131);
    lease.challenge("late", 116);
    assert(!lease.renew(3, "late", 131)); // expired access cannot resurrect
    assert(!lease.authorized(131));
    lease.retired = true;
    assert(!lease.authorized(112));
}

static std::shared_ptr<rtc::PeerConnection> add(const char *id, void *owner) {
    auto session = std::make_shared<Session>();
    session->pc = std::make_shared<rtc::PeerConnection>();
    session->control = session->pc->createDataChannel("control");
    g_sessions[id] = session;
    rctl_webrtc_route_relay_session(id, discard, owner);
    return session->pc;
}

static bool operationsConfirmed=false;
static bool operationsEnd(const char*) {return operationsConfirmed;}
static bool operationsTickSawPrematureClose=false;
static bool operationsTickChecked=false;
static bool racingOperationsEnd(const char *id) {
    // Simulate the auth watchdog waking up from release_guest_input_locked()
    // while destroy_session() is still draining opsEnd(): authorization_tick()
    // must neither re-enter opsEnd() nor emit a premature "closed" ack.
    if (!operationsTickChecked) {
        operationsTickChecked = true;
        clearLastSignalKind();
        authorization_tick(authorization_now());
        if (getLastSignalKind() == "closed" || !g_guestOperationsRetiring.count(id)) {
            operationsTickSawPrematureClose = true;
        }
    }
    return operationsConfirmed;
}
static void testGuestOperationsRetirement() {
    int owner;
    rctl_webrtc_set_guest_operations(nullptr,operationsEnd,nullptr);
    const char *id="guest-data-only";
    rctl_webrtc_route_relay_session(id,captureChallenge,&owner);
    rctl_webrtc_handle_signal(R"({"id":"guest-data-only","kind":"open","payload":{"role":"operations","access_mode":"guest-v1","allow_direct":true,"authorization_revision":1,"permissions":["files.list","audio.microphone.listen"],"ice":[]}})");
    rctl_webrtc_handle_signal(json{{"id",id},{"kind","authorization_renew"},{"payload",{{"nonce",getChallengeNonce()},{"authorization_revision",1},{"remaining_ms",20000}}}}.dump().c_str());
    auto session=g_sessions.at(id);
    assert(!session->track&&!session->audioDc&&!session->control&&!session->filesDc&&!session->micIn&&session->roomMic&&session->guestOperations);
    assert(rctl_webrtc_guest_operations_current(id));
    rctl_webrtc_handle_signal(json{{"id",id},{"kind","close"}}.dump().c_str());
    assert(!rctl_webrtc_guest_operations_current(id)&&g_guestOperationsRetiring.count(id)&&getLastSignalKind()=="close");
    operationsConfirmed=true;authorization_tick(authorization_now());
    assert(!g_guestOperationsRetiring.count(id)&&getLastSignalKind()=="closed");
    rctl_webrtc_unroute_session(id);

    // Concurrent watchdog wakeup during destroy_session() opsEnd() drain must
    // never emit "closed" early even when guestInput fence is already ready.
    operationsConfirmed = false;
    operationsTickSawPrematureClose = false;
    operationsTickChecked = false;
    endConfirmed = true;
    rctl_webrtc_set_guest_input_cb(nullptr, guestEnd);
    rctl_webrtc_set_guest_operations(nullptr, racingOperationsEnd, nullptr);
    const char *raceId = "guest-ops-drain-race";
    rctl_webrtc_route_relay_session(raceId, captureChallenge, &owner);
    rctl_webrtc_handle_signal(R"({"id":"guest-ops-drain-race","kind":"open","payload":{"role":"screen","access_mode":"guest-v1","allow_direct":true,"authorization_revision":1,"permissions":["screen.view","input.keyboard","files.list"],"ice":[]}})");
    rctl_webrtc_handle_signal(json{{"id",raceId},{"kind","authorization_renew"},{"payload",{{"nonce",getChallengeNonce()},{"authorization_revision",1},{"remaining_ms",20000}}}}.dump().c_str());
    rctl_webrtc_handle_signal(json{{"id",raceId},{"kind","close"}}.dump().c_str());
    assert(operationsTickChecked && !operationsTickSawPrematureClose);
    assert(g_guestOperationsRetiring.count(raceId) && getLastSignalKind() == "close");
    operationsConfirmed = true;
    authorization_tick(authorization_now());
    assert(!g_guestOperationsRetiring.count(raceId) && !g_guestRetiring.count(raceId) && getLastSignalKind() == "closed");
    rctl_webrtc_unroute_session(raceId);
    rctl_webrtc_set_guest_input_cb(nullptr, nullptr);
    rctl_webrtc_set_guest_operations(nullptr,nullptr,nullptr);
    fencedEnds = 0;
}

static bool controllerDrained = true;
static unsigned controllerEnds = 0;
static std::string controllerScopesSeen;
static void controllerRequest(const char *, const char *scopes, const char *, size_t, rctl_controller_reply reply, void *ctx) {
    controllerScopesSeen = scopes;
    reply(ctx, "{\"id\":1,\"result\":{}}");
}
static bool controllerEnd(const char *) { ++controllerEnds; return controllerDrained; }
static std::shared_ptr<Session> openController(const char *id, void *owner, const char *scopes, bool camera = false) {
    rctl_webrtc_route_relay_session(id, captureChallenge, owner);
    auto open = json{{"id", id}, {"kind", "open"}, {"payload", {{"role", camera ? "camera" : "screen"},
        {"scopes", json::parse(scopes)}, {"authorization_revision", 4}, {"ice", json::array()}}}};
    rctl_webrtc_handle_signal(open.dump().c_str());
    rctl_webrtc_handle_signal(json{{"id", id}, {"kind", "authorization_renew"}, {"payload", {{"nonce", getChallengeNonce()}, {"authorization_revision", 4}}}}.dump().c_str());
    return g_sessions.at(id);
}

// Controller identity v1. The screen and camera sessions one controller opens
// under one grant share a principal; it stays resolvable while an end is
// pending and is forgotten once the end is confirmed. A malformed or misplaced
// identity rejects the open instead of falling back to a session-owned grant.
// Per-session record of the device's answers: ICE candidates of the other
// sessions arrive on libdatachannel threads, so a single "last kind" races.
static std::mutex principalSignalsMutex;
static std::string principalNonce;
static std::map<std::string, std::string> retirementSignal;   // id -> last close/closed
static void principalSignal(void *, const char *raw) {
    auto message = json::parse(raw);
    const auto kind = message.value("kind", std::string());
    std::lock_guard<std::mutex> lock(principalSignalsMutex);
    if (kind == "authorization_challenge") principalNonce = message["payload"]["nonce"].get<std::string>();
    if (kind == "close" || kind == "closed") retirementSignal[message["id"].get<std::string>()] = kind;
}
static std::string retirementOf(const char *id) {
    std::lock_guard<std::mutex> lock(principalSignalsMutex);
    return retirementSignal[id];
}
static std::shared_ptr<Session> openIdentified(const char *id, void *owner, const json &controller, bool camera, int64_t revision = 4) {
    rctl_webrtc_route_relay_session(id, principalSignal, owner);
    auto open = json{{"id", id}, {"kind", "open"}, {"payload", {{"role", camera ? "camera" : "screen"},
        {"scopes", {"camera", "screen.view"}}, {"authorization_revision", revision}, {"controller_id", controller}, {"ice", json::array()}}}};
    rctl_webrtc_handle_signal(open.dump().c_str());
    std::string nonce;
    {
        std::lock_guard<std::mutex> lock(g_mtx);
        if (!g_authorizations.count(id)) return nullptr;
    }
    { std::lock_guard<std::mutex> lock(principalSignalsMutex); nonce = principalNonce; }
    rctl_webrtc_handle_signal(json{{"id", id}, {"kind", "authorization_renew"}, {"payload", {{"nonce", nonce}, {"authorization_revision", revision}}}}.dump().c_str());
    std::lock_guard<std::mutex> lock(g_mtx);
    return g_sessions.count(id) ? g_sessions.at(id) : nullptr;
}
static std::string principalOf(const char *id) {
    char buffer[128];
    return rctl_webrtc_controller_principal(id, buffer, sizeof buffer) ? std::string(buffer) : std::string();
}
// What the device adapter sees when the bridge ends a session.
struct EndSeen { std::string owner, principal; bool last; };
static std::vector<EndSeen> endsSeen;
static bool principalEndsDrain = true;
static bool recordingEnd(const char *owner) {
    endsSeen.push_back({owner, principalOf(owner), rctl_webrtc_controller_principal_last(owner)});
    return principalEndsDrain;
}
static void closeSignal(const char *id) { rctl_webrtc_handle_signal(json{{"id", id}, {"kind", "close"}}.dump().c_str()); }

static void testControllerPrincipals() {
    int owner;
    rctl_webrtc_set_controller_operations(controllerRequest, recordingEnd);
    auto screen = openIdentified("principal-screen", &owner, "ctl_phone", false);
    auto camera = openIdentified("principal-camera", &owner, "ctl_phone", true);
    assert(screen && camera && screen->controllerOperations && camera->controllerOperations);
    // Principals are scoped to the relay connection that attested them.
    const std::string phone = principalOf("principal-screen");
    assert(phone.rfind("relay-", 0) == 0 && phone.size() > 26 && phone.compare(phone.size() - 26, 26, "/controller-id:ctl_phone/4") == 0);
    assert(principalOf("principal-camera") == phone);
    char tiny[8];
    assert(!rctl_webrtc_controller_principal("principal-screen", tiny, sizeof tiny));   // refused, never truncated
    assert(!rctl_webrtc_controller_principal_last("principal-screen") && !rctl_webrtc_controller_principal_last("principal-camera"));
    // Another controller, and the same controller under a changed grant, are
    // other principals; a session without an identity owns alone.
    auto other = openIdentified("principal-other", &owner, "ctl_tablet", false);
    auto regranted = openIdentified("principal-regranted", &owner, "ctl_phone", false, 5);
    auto plain = openController("principal-plain", &owner, R"(["screen.view"])");
    assert(other && regranted && plain);
    const std::string relayScope = phone.substr(0, phone.find('/') + 1);
    assert(principalOf("principal-other") == relayScope + "controller-id:ctl_tablet/4" &&
           principalOf("principal-regranted") == relayScope + "controller-id:ctl_phone/5");
    assert(principalOf("principal-plain").empty() && rctl_webrtc_controller_principal_last("principal-plain"));
    assert(rctl_webrtc_controller_principal_last("principal-other") && rctl_webrtc_controller_principal_last("principal-regranted"));

    // The camera session ends first: the adapter resolves its principal and
    // leaves the resources to the live screen session. A pending end keeps the
    // principal resolvable until the watchdog confirms it.
    principalEndsDrain = false;
    closeSignal("principal-camera");
    // Teardown ends it, and the close handler retries the pending end once.
    assert(retirementOf("principal-camera") == "close" && !endsSeen.empty());
    for (const auto &seen : endsSeen) assert(seen.owner == "principal-camera" && seen.principal == phone && !seen.last);
    assert(principalOf("principal-camera") == phone);
    principalEndsDrain = true;
    authorization_tick(authorization_now());
    assert(retirementOf("principal-camera") == "closed" && principalOf("principal-camera").empty());
    assert(endsSeen.back().owner == "principal-camera" && endsSeen.back().principal == phone);
    rctl_webrtc_unroute_session("principal-camera");
    // The last session of the principal releases, also with the same
    // controller's new grant still live.
    assert(rctl_webrtc_controller_principal_last("principal-screen"));
    closeSignal("principal-screen");
    assert(retirementOf("principal-screen") == "closed" && endsSeen.back().owner == "principal-screen" && endsSeen.back().principal == phone && endsSeen.back().last);
    assert(principalOf("principal-screen").empty());
    rctl_webrtc_unroute_session("principal-screen");
    // A lease that expires ends like a close: its principal is released when it is the last.
    authorization_tick(regranted->lease->expiresAt);
    assert(!g_sessions.count("principal-regranted") && endsSeen.back().owner == "principal-regranted" && endsSeen.back().last);
    assert(principalOf("principal-regranted").empty());

    // Misplaced or malformed identities reject the open.
    assert(!openIdentified("principal-malformed", &owner, "ctl phone", false));
    assert(!openIdentified("principal-number", &owner, 42, false));
    assert(!openIdentified("principal-long", &owner, std::string(65, 'a'), false));
    rctl_webrtc_route_relay_session("principal-legacy", discard, &owner);
    rctl_webrtc_handle_signal(R"({"id":"principal-legacy","kind":"open","payload":{"role":"screen","scopes":["screen.view"],"controller_id":"ctl_phone","ice":[]}})");
    assert(!g_sessions.count("principal-legacy") && !g_authorizations.count("principal-legacy"));
    rctl_webrtc_route_relay_session("principal-admin", discard, &owner);
    rctl_webrtc_handle_signal(R"({"id":"principal-admin","kind":"open","payload":{"role":"screen","controller_id":"ctl_phone","ice":[]}})");
    assert(!g_sessions.count("principal-admin"));
    rctl_webrtc_route_relay_session("principal-guest", discard, &owner);
    rctl_webrtc_handle_signal(R"({"id":"principal-guest","kind":"open","payload":{"role":"screen","access_mode":"guest-v1","permissions":["screen.view"],"authorization_revision":1,"allow_direct":true,"controller_id":"ctl_phone","ice":[]}})");
    assert(!g_authorizations.count("principal-guest") && !g_sessions.count("principal-guest"));

    rctl_webrtc_close_owner(&owner);
    assert(principalOf("principal-other").empty() && principalOf("principal-plain").empty());
    rctl_webrtc_set_controller_operations(controllerRequest, controllerEnd);
    endsSeen.clear();
    puts("controller identity: screen and camera share a principal released with the last session; misplaced identities rejected");
}

static void testControllerOperations() {
    int owner;
    rctl_webrtc_set_controller_operations(controllerRequest, controllerEnd);
    const char *id = "controller-ops";
    auto session = openController(id, &owner, R"(["audio.listen","microphone.talk","relay.admin","screen.view"])");
    assert(session->controllerOperations && !session->guestOperations && session->audioDc && session->micIn);
    assert(session->controllerScopes == R"(["audio.listen","microphone.talk","screen.view"])");
    // Media channels follow the scopes; transfer/terminal are not served yet.
    assert(rctl_webrtc_controller_channels(id) == ((1u << RCTL_CONTROLLER_AUDIO) | (1u << RCTL_CONTROLLER_ROOM_MIC)));
    assert(rctl_webrtc_controller_operations_current(id) && !rctl_webrtc_guest_operations_current(id));

    // Talk route belongs to this session and is validated.
    assert(rctl_webrtc_controller_talk_route_get(id) == -1);
    assert(rctl_webrtc_controller_talk_route(id, RCTL_TALK_BOTH) && rctl_webrtc_controller_talk_route_get(id) == RCTL_TALK_BOTH);
    assert(!rctl_webrtc_controller_talk_route(id, 7) && rctl_webrtc_controller_talk_route_get(id) == RCTL_TALK_BOTH);
    assert(rctl_webrtc_controller_talk_route(id, -1) && rctl_webrtc_controller_talk_route_get(id) == -1);

    // Audio packets go only to listeners whose lease is current (review finding:
    // pushes used to ignore the lease and send gate).
    {
        std::lock_guard<std::mutex> lk(g_mtx);
        g_audio_dcs.push_back(AudioTarget{session, session->audioDc});
        std::vector<AudioTarget> targets;
        authorized_audio_targets_locked(g_audio_dcs, targets);
        assert(targets.size() == 1);
        const double expiry = session->lease->expiresAt;
        session->lease->expiresAt = authorization_now() - 1;
        targets.clear();
        authorized_audio_targets_locked(g_audio_dcs, targets);
        assert(targets.empty());
        session->lease->expiresAt = expiry;
    }

    // Revocation: closed is acknowledged only after the dispatcher drained.
    controllerDrained = false;
    const unsigned endsBefore = controllerEnds;
    rctl_webrtc_handle_signal(json{{"id", id}, {"kind", "close"}}.dump().c_str());
    assert(getLastSignalKind() == "close" && g_controllerOperationsRetiring.count(id) && controllerEnds > endsBefore);
    assert(!rctl_webrtc_controller_operations_current(id) && session->mediaRetired.load());
    {
        std::lock_guard<std::mutex> lk(g_mtx);
        assert(std::none_of(g_audio_dcs.begin(), g_audio_dcs.end(), [&](const AudioTarget &t) { return t.session == session; }));
    }
    assert(session->pc->state() == rtc::PeerConnection::State::Closed);
    clearLastSignalKind();
    authorization_tick(authorization_now());
    assert(getLastSignalKind().empty() && g_controllerOperationsRetiring.count(id));
    // A retiring id cannot be reopened while its cleanup is pending.
    rctl_webrtc_handle_signal(R"({"id":"controller-ops","kind":"open","payload":{"role":"screen","scopes":["screen.view"],"authorization_revision":5,"ice":[]}})");
    assert(!g_authorizations.count(id));
    controllerDrained = true;
    authorization_tick(authorization_now());
    assert(getLastSignalKind() == "closed" && !g_controllerOperationsRetiring.count(id));
    rctl_webrtc_unroute_session(id);

    // A terminal transport state retires the controller lease without waiting
    // for expiry; the watchdog then tears the session down.
    auto failing = openController("controller-pc-closed", &owner, R"(["screen.view"])");
    failing->pc->close();
    for (int i = 0; i < 100; ++i) {
        { std::lock_guard<std::mutex> lk(g_mtx); if (failing->lease->retired) break; }
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    { std::lock_guard<std::mutex> lk(g_mtx); assert(failing->lease->retired); }
    authorization_tick(authorization_now());
    assert(!g_sessions.count("controller-pc-closed"));
    rctl_webrtc_unroute_session("controller-pc-closed");

    // Lease-bound scoped sessions get the channel, on the camera PeerConnection
    // too (its own lease), but without transfer or terminal channels.
    auto camera = openController("controller-camera", &owner, R"(["audio.listen","camera","screen.view"])", true);
    assert(camera->controllerOperations && !camera->controllerTransfer && !camera->controllerTerminal);
    assert(!camera->audioDc && !camera->roomMic && rctl_webrtc_controller_channels("controller-camera") == 0);
    assert(rctl_webrtc_controller_operations_current("controller-camera"));
    assert(!rctl_webrtc_controller_talk_route("controller-camera", RCTL_TALK_SPEAKER));   // no mic-in there
    rctl_webrtc_route_relay_session("controller-legacy", discard, &owner);
    rctl_webrtc_handle_signal(R"({"id":"controller-legacy","kind":"open","payload":{"role":"screen","scopes":["screen.view","device.control"],"ice":[]}})");
    assert(!g_sessions.at("controller-legacy")->controllerOperations && !rctl_webrtc_controller_operations_current("controller-legacy"));
    rctl_webrtc_route_relay_session("controller-lan", discard, &owner);
    start_session("controller-lan", json::array(), false, rctl::legacyWebRTCPermissions());
    assert(!g_sessions.at("controller-lan")->controllerOperations);
    assert(!rctl_webrtc_controller_talk_route("controller-lan", RCTL_TALK_SPEAKER));
    rctl_webrtc_close_owner(&owner);

    // Quality is an additive state field that stays within the iOS 256-byte bound.
    rctl_webrtc_set_quality(60, 0.5, 5000000);
    {
        std::lock_guard<std::mutex> lk(g_mtx);
        auto state = state_message_locked();
        auto parsed = json::parse(state);
        assert(state.size() <= 256 && parsed["v"] == 1 && parsed["quality"]["fps"] == 60 && parsed["quality"]["scale"] == 0.5);
        assert(parsed["quality"]["bitrate"] == 5000000 && parsed.contains("orientation"));
    }
    rctl_webrtc_set_controller_operations(nullptr, nullptr);
    puts("Controller operations channel, per-session Talk, audio lease fence and confirmed retirement passed");
}

// A real in-process controller peer: the device offers, this PeerConnection
// answers over the session's signaling route, and the controller channels open
// over host candidates. Nothing leaves the machine.
struct LoopbackController {
    std::shared_ptr<rtc::PeerConnection> pc;
    std::mutex mutex;
    std::condition_variable changed;
    std::map<std::string, std::shared_ptr<rtc::DataChannel>> channels;
    std::set<std::string> open;
    std::vector<std::string> transferBytes, operationReplies;
    bool stopReading = false;   // a controller that no longer reads controller-transfer
    std::string id, nonce;
    // What the device signaled to this controller, guarded by `mutex`.
    std::vector<std::string> deviceSignals;
    std::string offerSdp;
    bool offerFromPublishedSession = false;   // checked when the offer arrived
    bool holdOffer = false;                    // record the offer without applying it
    std::mutex offerMutex;
    bool offerApplied = false;
    std::vector<std::pair<std::string, std::string>> pendingOfferCandidates;
    std::mutex answerMutex;
    bool answerSent = false;
    std::vector<std::string> pendingCandidates;

    // Runs inside the device's offer callback. libdatachannel answers within
    // setRemoteDescription(), and the answer goes back before this returns:
    // the earliest moment any controller could answer.
    void applyOffer(const std::string &sdp) {
        pc->setRemoteDescription(rtc::Description(sdp, "offer"));
        std::vector<std::pair<std::string, std::string>> queued;
        {
            std::lock_guard<std::mutex> lock(offerMutex);
            offerApplied = true;
            queued.swap(pendingOfferCandidates);
        }
        for (const auto &c : queued) pc->addRemoteCandidate(rtc::Candidate(c.first, c.second));
        if (auto answer = pc->localDescription()) sendAnswer(std::string(*answer));
    }

    // Sends the answer once, then the candidates gathered before it.
    void sendAnswer(const std::string &sdp) {
        std::vector<std::string> queued;
        {
            std::lock_guard<std::mutex> lock(answerMutex);
            if (answerSent) return;
            rctl_webrtc_handle_signal(json{{"id", id}, {"kind", "answer"}, {"payload", {{"sdp", sdp}}}}.dump().c_str());
            answerSent = true;
            queued.swap(pendingCandidates);
        }
        for (const auto &msg : queued) rctl_webrtc_handle_signal(msg.c_str());
    }

    void applyRemoteCandidate(const std::string &cand, const std::string &mid) {
        {
            std::lock_guard<std::mutex> lock(offerMutex);
            if (!offerApplied) {
                pendingOfferCandidates.emplace_back(cand, mid);
                return;
            }
        }
        pc->addRemoteCandidate(rtc::Candidate(cand, mid));
    }

    void attachAnswerSignaling() {
        // applyOffer() has normally answered already. There is no wait for
        // registration: the device offers only after publishing the session.
        pc->onLocalDescription([this](rtc::Description description) { sendAnswer(std::string(description)); });
        pc->onLocalCandidate([this](rtc::Candidate candidate) {
            std::string msg = json{{"id", id}, {"kind", "candidate"}, {"payload", {{"candidate", std::string(candidate)}, {"mid", candidate.mid()}}}}.dump();
            {
                std::lock_guard<std::mutex> lock(answerMutex);
                if (!answerSent) {
                    pendingCandidates.push_back(std::move(msg));
                    return;
                }
            }
            rctl_webrtc_handle_signal(msg.c_str());
        });
    }
};
static LoopbackController *loopback = nullptr;
static std::mutex channelEventsMutex;
static std::vector<std::tuple<std::string, int, std::string, bool>> channelMessages;
static std::map<std::pair<std::string, int>, unsigned> channelWritable;
static void recordChannelMessage(const char *owner, int channel, const uint8_t *data, size_t length, bool binary) {
    std::lock_guard<std::mutex> lock(channelEventsMutex);
    channelMessages.emplace_back(owner, channel, std::string(reinterpret_cast<const char *>(data), length), binary);
}
static void recordChannelWritable(const char *owner, int channel) {
    std::lock_guard<std::mutex> lock(channelEventsMutex);
    ++channelWritable[{owner, channel}];
}
static std::vector<std::pair<std::string, int>> channelClosedEvents;
static void recordChannelClosed(const char *owner, int channel) {
    std::lock_guard<std::mutex> lock(channelEventsMutex);
    channelClosedEvents.emplace_back(owner, channel);
}
static size_t closedEventsFor(const std::string &owner, int channel) {
    std::lock_guard<std::mutex> lock(channelEventsMutex);
    return std::count(channelClosedEvents.begin(), channelClosedEvents.end(), std::make_pair(owner, channel));
}
static void loopbackSignal(void *, const char *raw) {
    auto message = json::parse(raw);
    const auto kind = message.value("kind", std::string());
    auto &peer = *loopback;
    {
        std::lock_guard<std::mutex> lock(peer.mutex);
        peer.deviceSignals.push_back(kind);
    }
    if (kind == "authorization_challenge") {
        std::lock_guard<std::mutex> lock(peer.mutex);
        peer.nonce = message["payload"]["nonce"].get<std::string>();
        peer.changed.notify_all();
    } else if (kind == "offer") {
        // The offer may only come from the registered, authorized session.
        bool published = false;
        {
            std::lock_guard<std::mutex> lk(g_mtx);
            auto it = g_sessions.find(peer.id);
            published = it != g_sessions.end() && it->second->pc->localDescription() &&
                        (!it->second->lease || it->second->lease->authorized(authorization_now()));
        }
        bool hold;
        {
            std::lock_guard<std::mutex> lock(peer.mutex);
            peer.offerSdp = message["payload"]["sdp"].get<std::string>();
            peer.offerFromPublishedSession = published;
            hold = peer.holdOffer;
            peer.changed.notify_all();
        }
        if (!hold) peer.applyOffer(message["payload"]["sdp"].get<std::string>());
    } else if (kind == "candidate") {
        peer.applyRemoteCandidate(message["payload"]["candidate"].get<std::string>(), message["payload"]["mid"].get<std::string>());
    }
}
template <typename Predicate> static bool waitLoopback(Predicate predicate, int seconds = 10) {
    std::unique_lock<std::mutex> lock(loopback->mutex);
    return loopback->changed.wait_for(lock, std::chrono::seconds(seconds), predicate);
}
static void testControllerChannels() {
    int owner;
    rctl_webrtc_set_controller_operations(controllerRequest, controllerEnd);
    // A device whose dispatcher does not serve the channels creates none.
    auto plain = openController("channels-off", &owner, R"(["screen.view","terminal"])");
    assert(plain->controllerOperations && !plain->controllerTransfer && !plain->controllerTerminal);
    rctl_webrtc_set_controller_channels(recordChannelMessage, recordChannelWritable, 0);
    auto viewer = openController("channels-viewer", &owner, R"(["files.read","screen.view"])");
    assert(viewer->controllerTransfer && !viewer->controllerTerminal && viewer->controllerTransfer->label() == "controller-transfer");
    // Not open (no peer): nothing is sent and the pump sees no room.
    assert(!rctl_webrtc_controller_channel_send("channels-viewer", RCTL_CONTROLLER_TRANSFER, "x", 1, true));
    assert(rctl_webrtc_controller_channel_buffered("channels-viewer", RCTL_CONTROLLER_TRANSFER) == SIZE_MAX);
    assert(rctl_webrtc_controller_channel_buffered("channels-viewer", RCTL_CONTROLLER_TERMINAL) == SIZE_MAX);
    assert(rctl_webrtc_controller_channel_buffered("nobody", RCTL_CONTROLLER_TRANSFER) == SIZE_MAX);
    // Camera, lease-less scoped and LAN sessions never get them; the camera
    // session still has controller-operations.
    auto camera = openController("channels-camera", &owner, R"(["camera","screen.view","terminal"])", true);
    assert(camera->controllerOperations && !camera->controllerTransfer && !camera->controllerTerminal);
    assert(rctl_webrtc_controller_channels("channels-camera") == 0);
    assert(rctl_webrtc_controller_channels("channels-viewer") == 1u << RCTL_CONTROLLER_TRANSFER);
    rctl_webrtc_route_relay_session("channels-legacy", discard, &owner);
    rctl_webrtc_handle_signal(R"({"id":"channels-legacy","kind":"open","payload":{"role":"screen","scopes":["screen.view","terminal"],"ice":[]}})");
    assert(!g_sessions.at("channels-legacy")->controllerTransfer && !g_sessions.at("channels-legacy")->controllerTerminal);
    rctl_webrtc_route_relay_session("channels-lan", discard, &owner);
    start_session("channels-lan", json::array(), false, rctl::legacyWebRTCPermissions());
    assert(!g_sessions.at("channels-lan")->controllerTransfer);
    rctl_webrtc_close_owner(&owner);

    // End to end with a real controller peer.
    LoopbackController peer;
    loopback = &peer;
    peer.id = "channels-loopback";
    peer.pc = std::make_shared<rtc::PeerConnection>(rtc::Configuration());
    peer.attachAnswerSignaling();
    peer.pc->onDataChannel([&](std::shared_ptr<rtc::DataChannel> channel) {
        const auto label = channel->label();
        std::weak_ptr<rtc::DataChannel> weak = channel;
        channel->onOpen([&, label] { std::lock_guard<std::mutex> lock(peer.mutex); peer.open.insert(label); peer.changed.notify_all(); });
        channel->onMessage([&, label](rtc::message_variant message) {
            if (label != "controller-transfer" && label != "controller-terminal") return;
            std::unique_lock<std::mutex> lock(peer.mutex);
            if (label == "controller-transfer") peer.changed.wait_for(lock, std::chrono::seconds(20), [&] { return !peer.stopReading; });
            if (auto *bytes = std::get_if<rtc::binary>(&message)) peer.transferBytes.emplace_back(reinterpret_cast<const char *>(bytes->data()), bytes->size());
            else peer.transferBytes.push_back(std::get<std::string>(message));
            peer.changed.notify_all();
        });
        std::lock_guard<std::mutex> lock(peer.mutex);
        peer.channels[label] = channel;
        if (channel->isOpen()) peer.open.insert(label);   // an incoming channel can already be open
        peer.changed.notify_all();
    });
    rctl_webrtc_route_relay_session(peer.id.c_str(), loopbackSignal, &owner);
    rctl_webrtc_handle_signal(json{{"id", peer.id}, {"kind", "open"}, {"payload", {{"role", "screen"},
        {"scopes", {"files.read", "screen.view", "terminal"}}, {"authorization_revision", 4}, {"ice", json::array()}}}}.dump().c_str());
    assert(waitLoopback([&] { return !peer.nonce.empty(); }));
    rctl_webrtc_handle_signal(json{{"id", peer.id}, {"kind", "authorization_renew"}, {"payload", {{"nonce", peer.nonce}, {"authorization_revision", 4}}}}.dump().c_str());
    assert(waitLoopback([&] { return peer.open.count("controller-transfer") && peer.open.count("controller-terminal") && peer.open.count("controller-operations"); }, 20));
    const char *id = peer.id.c_str();
    // onOpen counts as writable, so a transfer queued before open starts at once.
    bool openedWritable = false;
    for (int i = 0; i < 500 && !openedWritable; ++i) {
        {
            std::lock_guard<std::mutex> lock(channelEventsMutex);
            openedWritable = channelWritable[{peer.id, RCTL_CONTROLLER_TRANSFER}] > 0 && channelWritable[{peer.id, RCTL_CONTROLLER_TERMINAL}] > 0;
        }
        if (!openedWritable) std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    assert(openedWritable);
    assert(rctl_webrtc_controller_channel_buffered(id, RCTL_CONTROLLER_TRANSFER) == 0);

    // Device to controller, binary and text, on the right channel.
    const std::string frame = std::string("\x02", 1) + "frame", exit = "{\"v\":1,\"exit\":0}";
    assert(rctl_webrtc_controller_channel_send(id, RCTL_CONTROLLER_TRANSFER, frame.data(), frame.size(), true));
    assert(rctl_webrtc_controller_channel_send(id, RCTL_CONTROLLER_TERMINAL, exit.data(), exit.size(), false));
    assert(waitLoopback([&] { return peer.transferBytes.size() == 2; }));
    // Separate channels are separate streams: compare without ordering.
    assert(std::set<std::string>(peer.transferBytes.begin(), peer.transferBytes.end()) == std::set<std::string>({frame, exit}));
    // Controller to device reaches the dispatcher with the session id and kind.
    {
        std::shared_ptr<rtc::DataChannel> transfer, terminal;
        { std::lock_guard<std::mutex> lock(peer.mutex); transfer = peer.channels["controller-transfer"]; terminal = peer.channels["controller-terminal"]; }
        const std::byte bytes[3] = {std::byte{1}, std::byte{2}, std::byte{3}};
        transfer->send(bytes, 3);
        terminal->send(std::string("text"));
    }
    for (int i = 0; i < 500; ++i) {
        { std::lock_guard<std::mutex> lock(channelEventsMutex); if (channelMessages.size() >= 2) break; }
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    {
        std::lock_guard<std::mutex> lock(channelEventsMutex);
        assert(channelMessages.size() == 2);
        assert(std::get<0>(channelMessages[0]) == peer.id && std::get<1>(channelMessages[0]) == RCTL_CONTROLLER_TRANSFER &&
               std::get<2>(channelMessages[0]) == std::string("\x01\x02\x03", 3) && std::get<3>(channelMessages[0]));
        assert(std::get<1>(channelMessages[1]) == RCTL_CONTROLLER_TERMINAL && std::get<2>(channelMessages[1]) == "text" && !std::get<3>(channelMessages[1]));
    }
    // Backpressure: a burst beyond the transport's own send buffer queues
    // bytes above it, and the low-water callback fires once they drain.
    unsigned writableBefore;
    { std::lock_guard<std::mutex> lock(channelEventsMutex); writableBefore = channelWritable[{peer.id, RCTL_CONTROLLER_TRANSFER}]; }
    // The burst may meet the queue bound; refused sends are not queued.
    const std::string chunk(16 * 1024 + 16, 'x');
    size_t peak = 0, burst = 0;
    for (int i = 0; i < 512; ++i) {
        burst += rctl_webrtc_controller_channel_send(id, RCTL_CONTROLLER_TRANSFER, chunk.data(), chunk.size(), true);
        peak = std::max(peak, rctl_webrtc_controller_channel_buffered(id, RCTL_CONTROLLER_TRANSFER));
    }
    assert(peak > 0 && peak <= kControllerChannelQueueBytes + chunk.size() && burst > 64);
    assert(waitLoopback([&] { return peer.transferBytes.size() == 2 + burst; }, 30));
    for (int i = 0; i < 500; ++i) {
        { std::lock_guard<std::mutex> lock(channelEventsMutex); if (channelWritable[{peer.id, RCTL_CONTROLLER_TRANSFER}] > writableBefore) break; }
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    { std::lock_guard<std::mutex> lock(channelEventsMutex); assert((channelWritable[{peer.id, RCTL_CONTROLLER_TRANSFER}] > writableBefore)); }

    // A controller that stops reading: once the transport's buffers are full,
    // sends are refused at the queue bound instead of growing the queue that
    // every channel of the association shares (review finding: unbounded).
    { std::lock_guard<std::mutex> lock(peer.mutex); peer.stopReading = true; }
    size_t accepted = 0, bound = 0;
    bool refused = false;
    for (int i = 0; i < 6000 && !refused; ++i) {
        if (rctl_webrtc_controller_channel_send(id, RCTL_CONTROLLER_TRANSFER, chunk.data(), chunk.size(), true)) ++accepted;
        else refused = true;
        bound = std::max(bound, rctl_webrtc_controller_channel_buffered(id, RCTL_CONTROLLER_TRANSFER));
    }
    assert(refused && bound > 0 && bound <= kControllerChannelQueueBytes + chunk.size());
    { std::lock_guard<std::mutex> lock(peer.mutex); peer.stopReading = false; peer.changed.notify_all(); }
    assert(waitLoopback([&] { return peer.transferBytes.size() == 2 + burst + accepted; }, 60));

    // An expired lease fences both directions before any teardown runs.
    auto session = g_sessions.at(peer.id);
    double expiry;
    { std::lock_guard<std::mutex> lk(g_mtx); expiry = session->lease->expiresAt; session->lease->expiresAt = authorization_now() - 1; }
    assert(!rctl_webrtc_controller_channel_send(id, RCTL_CONTROLLER_TRANSFER, "late", 4, true));
    assert(rctl_webrtc_controller_channel_buffered(id, RCTL_CONTROLLER_TERMINAL) == SIZE_MAX);
    {
        std::shared_ptr<rtc::DataChannel> transfer;
        { std::lock_guard<std::mutex> lock(peer.mutex); transfer = peer.channels["controller-transfer"]; }
        transfer->send(std::string("ignored"));
    }
    std::this_thread::sleep_for(std::chrono::milliseconds(200));
    { std::lock_guard<std::mutex> lock(channelEventsMutex); assert(channelMessages.size() == 2); }
    { std::lock_guard<std::mutex> lk(g_mtx); session->lease->expiresAt = expiry; }
    // The controller closes both channels (an iOS handover keeps the peer but
    // drops them): the dispatcher hears of each once, at once, and the
    // session's channel mask leaves them out.
    rctl_webrtc_set_controller_channel_closed(recordChannelClosed);
    {
        std::shared_ptr<rtc::DataChannel> transfer, terminal;
        { std::lock_guard<std::mutex> lock(peer.mutex); transfer = peer.channels["controller-transfer"]; terminal = peer.channels["controller-terminal"]; }
        terminal->close();
        transfer->close();
    }
    for (int i = 0; i < 500 && (closedEventsFor(peer.id, RCTL_CONTROLLER_TRANSFER) == 0 || closedEventsFor(peer.id, RCTL_CONTROLLER_TERMINAL) == 0); ++i)
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    assert(closedEventsFor(peer.id, RCTL_CONTROLLER_TRANSFER) == 1 && closedEventsFor(peer.id, RCTL_CONTROLLER_TERMINAL) == 1);
    assert(rctl_webrtc_controller_channels(id) == 0 && g_sessions.count(peer.id));
    assert(!rctl_webrtc_controller_channel_send(id, RCTL_CONTROLLER_TRANSFER, "x", 1, true));
    // Close: callbacks are detached before the dispatcher's end runs.
    const unsigned endsBefore = controllerEnds;
    controllerDrained = true;
    rctl_webrtc_handle_signal(json{{"id", peer.id}, {"kind", "close"}}.dump().c_str());
    assert(controllerEnds > endsBefore && !g_sessions.count(peer.id));
    assert(!rctl_webrtc_controller_channel_send(id, RCTL_CONTROLLER_TRANSFER, "x", 1, true));
    rctl_webrtc_unroute_session(id);
    peer.pc->close();
    loopback = nullptr;
    // Teardown closed the session's channels without telling the dispatcher
    // again: its callbacks were detached first.
    std::this_thread::sleep_for(std::chrono::milliseconds(100));
    assert(closedEventsFor(peer.id, RCTL_CONTROLLER_TRANSFER) == 1 && closedEventsFor(peer.id, RCTL_CONTROLLER_TERMINAL) == 1);
    rctl_webrtc_set_controller_channel_closed(nullptr);
    rctl_webrtc_set_controller_channels(nullptr, nullptr, 64 * 1024);
    rctl_webrtc_set_controller_operations(nullptr, nullptr);
    puts("Controller transfer/terminal channels: scoped creation, real open, both directions, low-water callback, lease fence and controller-side close passed");
}


// --- Review round 1: teardown ordering, routes and the camera operations channel --

static std::mutex signalLogMutex;
static std::vector<std::pair<std::string, std::string>> signalLog;   // id, kind
static void recordSignal(void *ctx, const char *raw) {
    captureChallenge(ctx, raw);
    auto message = json::parse(raw);
    std::lock_guard<std::mutex> lock(signalLogMutex);
    signalLog.emplace_back(message.value("id", std::string()), message.value("kind", std::string()));
}
static std::vector<std::string> signalsFor(const std::string &id) {
    std::lock_guard<std::mutex> lock(signalLogMutex);
    std::vector<std::string> kinds;
    for (const auto &entry : signalLog)
        if (entry.first == id && (entry.second == "close" || entry.second == "closed")) kinds.push_back(entry.second);
    return kinds;
}
static size_t closedCount(const std::string &id) {
    auto kinds = signalsFor(id);
    return std::count(kinds.begin(), kinds.end(), std::string("closed"));
}

// `closed` waits for the whole teardown: a watchdog tick that runs after the
// operations drained, but while media is retiring and the PeerConnection is
// still open, must not acknowledge it (review finding: the destroying mark
// was dropped too early).
static const char *teardownId = "teardown-order";
static bool tickDuringTeardown = false, closedDuringTeardown = false;
static void viewerDuringTeardown(bool any) {
    if (any) return;
    tickDuringTeardown = true;
    const size_t before = closedCount(teardownId);
    authorization_tick(authorization_now());
    closedDuringTeardown = closedCount(teardownId) != before;
}
static bool operationsDrained(const char *) { return true; }
static void testClosedAfterTeardown() {
    int owner;
    endConfirmed = true;
    rctl_webrtc_set_guest_input_cb(nullptr, guestEnd);
    rctl_webrtc_set_guest_operations(nullptr, operationsDrained, nullptr);
    rctl_webrtc_route_relay_session(teardownId, recordSignal, &owner);
    rctl_webrtc_handle_signal(json{{"id", teardownId}, {"kind", "open"}, {"payload", {{"access_mode", "guest-v1"}, {"allow_direct", true},
        {"role", "screen"}, {"authorization_revision", 1}, {"permissions", {"screen.view", "input.keyboard"}}, {"ice", json::array()}}}}.dump().c_str());
    rctl_webrtc_handle_signal(json{{"id", teardownId}, {"kind", "authorization_renew"}, {"payload", {{"nonce", getChallengeNonce()},
        {"authorization_revision", 1}, {"remaining_ms", 20000}}}}.dump().c_str());
    auto session = g_sessions.at(teardownId);
    {
        // The viewer callback runs mid-teardown once the last screen track goes.
        std::lock_guard<std::mutex> lk(g_mtx);
        g_tracks.push_back(session->track);
        g_screen_track_count.store(g_tracks.size());
    }
    rctl_webrtc_set_viewer_cb(viewerDuringTeardown);
    rctl_webrtc_handle_signal(json{{"id", teardownId}, {"kind", "close"}}.dump().c_str());
    rctl_webrtc_set_viewer_cb(nullptr);
    assert(tickDuringTeardown && !closedDuringTeardown);
    assert(closedCount(teardownId) == 1 && signalsFor(teardownId).back() == "closed");
    assert(session->pc->state() == rtc::PeerConnection::State::Closed);
    rctl_webrtc_unroute_session(teardownId);
    assert(!g_session_send.count(teardownId));
    rctl_webrtc_set_guest_input_cb(nullptr, nullptr);
    rctl_webrtc_set_guest_operations(nullptr, nullptr, nullptr);
    puts("closed is acknowledged only after teardown completes");
}

// The relay's close arrives while an expiry is tearing the same id down. It
// must not run the dispatcher's end a second time or acknowledge early; the
// watchdog acknowledges once the teardown it raced has finished.
static unsigned racingEnds = 0;
static std::string racedCloseReply;
static bool endRacedByClose(const char *id) {
    if (racingEnds++ == 0) {
        rctl_webrtc_handle_signal(json{{"id", id}, {"kind", "close"}}.dump().c_str());
        racedCloseReply = signalsFor(id).empty() ? "" : signalsFor(id).back();
    }
    return true;
}
static void testCloseRacingTeardown() {
    int owner;
    rctl_webrtc_set_controller_operations(controllerRequest, endRacedByClose);
    const char *id = "close-race";
    rctl_webrtc_route_relay_session(id, recordSignal, &owner);
    rctl_webrtc_handle_signal(json{{"id", id}, {"kind", "open"}, {"payload", {{"role", "screen"}, {"scopes", {"screen.view"}},
        {"authorization_revision", 4}, {"ice", json::array()}}}}.dump().c_str());
    rctl_webrtc_handle_signal(json{{"id", id}, {"kind", "authorization_renew"}, {"payload", {{"nonce", getChallengeNonce()}, {"authorization_revision", 4}}}}.dump().c_str());
    auto session = g_sessions.at(id);
    { std::lock_guard<std::mutex> lk(g_mtx); session->lease->expiresAt = authorization_now() - 1; }
    authorization_tick(authorization_now());
    assert(racingEnds == 1 && racedCloseReply == "close");
    // The raced close's pending answer, then the owed acknowledgement once
    // teardown ended (no spurious second unsolicited close).
    auto kinds = signalsFor(id);
    assert(kinds == std::vector<std::string>({"close", "closed"}));
    assert(session->pc->state() == rtc::PeerConnection::State::Closed && !g_closedOwed.count(id));
    rctl_webrtc_unroute_session(id);
    assert(!g_session_send.count(id));
    rctl_webrtc_set_controller_operations(nullptr, nullptr);
    puts("a close racing teardown is answered close, then closed once, without a second end");
}

// The relay unroutes right after it delivers `close`. A retirement still owed
// keeps the route so its `closed` is not silently dropped; an expired session
// keeps it for the relay's close round trip.
static void testRouteKeptUntilClosed() {
    int owner;
    rctl_webrtc_set_controller_operations(controllerRequest, controllerEnd);
    const char *id = "route-kept";
    controllerDrained = false;
    rctl_webrtc_route_relay_session(id, recordSignal, &owner);
    rctl_webrtc_handle_signal(json{{"id", id}, {"kind", "open"}, {"payload", {{"role", "screen"}, {"scopes", {"screen.view"}},
        {"authorization_revision", 4}, {"ice", json::array()}}}}.dump().c_str());
    rctl_webrtc_handle_signal(json{{"id", id}, {"kind", "authorization_renew"}, {"payload", {{"nonce", getChallengeNonce()}, {"authorization_revision", 4}}}}.dump().c_str());
    rctl_webrtc_handle_signal(json{{"id", id}, {"kind", "close"}}.dump().c_str());
    assert(signalsFor(id).back() == "close");
    rctl_webrtc_unroute_session(id);                 // what RelayClient does after the close
    assert(g_session_send.count(id) && g_unrouteAfterClosed.count(id));
    controllerDrained = true;
    authorization_tick(authorization_now());
    assert(signalsFor(id).back() == "closed");       // delivered over the kept route
    assert(!g_session_send.count(id) && !g_unrouteAfterClosed.count(id) && !g_closedOwed.count(id));

    const char *expiring = "route-expiry";
    rctl_webrtc_route_relay_session(expiring, recordSignal, &owner);
    rctl_webrtc_handle_signal(json{{"id", expiring}, {"kind", "open"}, {"payload", {{"role", "screen"}, {"scopes", {"screen.view"}},
        {"authorization_revision", 4}, {"ice", json::array()}}}}.dump().c_str());
    rctl_webrtc_handle_signal(json{{"id", expiring}, {"kind", "authorization_renew"}, {"payload", {{"nonce", getChallengeNonce()}, {"authorization_revision", 4}}}}.dump().c_str());
    { std::lock_guard<std::mutex> lk(g_mtx); g_sessions.at(expiring)->lease->expiresAt = authorization_now() - 1; }
    authorization_tick(authorization_now());
    assert(signalsFor(expiring).back() == "close" && g_session_send.count(expiring));
    rctl_webrtc_handle_signal(json{{"id", expiring}, {"kind", "close"}}.dump().c_str());   // the relay answers
    assert(signalsFor(expiring).back() == "closed");
    rctl_webrtc_unroute_session(expiring);
    assert(!g_session_send.count(expiring));

    // A relay disconnect still drops owed routes unconditionally.
    const char *orphan = "route-orphan";
    controllerDrained = false;
    rctl_webrtc_route_relay_session(orphan, recordSignal, &owner);
    rctl_webrtc_handle_signal(json{{"id", orphan}, {"kind", "open"}, {"payload", {{"role", "screen"}, {"scopes", {"screen.view"}},
        {"authorization_revision", 4}, {"ice", json::array()}}}}.dump().c_str());
    rctl_webrtc_handle_signal(json{{"id", orphan}, {"kind", "authorization_renew"}, {"payload", {{"nonce", getChallengeNonce()}, {"authorization_revision", 4}}}}.dump().c_str());
    rctl_webrtc_handle_signal(json{{"id", orphan}, {"kind", "close"}}.dump().c_str());
    rctl_webrtc_unroute_session(orphan);
    assert(g_session_send.count(orphan));
    rctl_webrtc_close_owner(&owner);
    assert(!g_session_send.count(orphan) && !g_closedOwed.count(orphan) && !g_unrouteAfterClosed.count(orphan));
    controllerDrained = true;
    authorization_tick(authorization_now());   // cleanup completes; nothing left to route to
    assert(!g_controllerOperationsRetiring.count(orphan));
    rctl_webrtc_set_controller_operations(nullptr, nullptr);
    puts("routes stay until closed is sent; relay disconnect still removes them");
}

// controller-operations opens on a real camera PeerConnection and carries a
// request and its reply; transfer and terminal channels are not offered there.
static void testCameraOperationsLoopback() {
    int owner;
    rctl_webrtc_set_controller_operations(controllerRequest, controllerEnd);
    rctl_webrtc_set_controller_channels(recordChannelMessage, recordChannelWritable, 0);
    LoopbackController peer;
    loopback = &peer;
    peer.id = "camera-operations";
    peer.pc = std::make_shared<rtc::PeerConnection>(rtc::Configuration());
    peer.attachAnswerSignaling();
    peer.pc->onDataChannel([&](std::shared_ptr<rtc::DataChannel> channel) {
        const auto label = channel->label();
        channel->onOpen([&, label] { std::lock_guard<std::mutex> lock(peer.mutex); peer.open.insert(label); peer.changed.notify_all(); });
        channel->onMessage([&, label](rtc::message_variant message) {
            if (label != "controller-operations" || !std::holds_alternative<std::string>(message)) return;
            std::lock_guard<std::mutex> lock(peer.mutex);
            peer.operationReplies.push_back(std::get<std::string>(message));
            peer.changed.notify_all();
        });
        std::lock_guard<std::mutex> lock(peer.mutex);
        peer.channels[label] = channel;
        if (channel->isOpen()) peer.open.insert(label);
        peer.changed.notify_all();
    });
    rctl_webrtc_route_relay_session(peer.id.c_str(), loopbackSignal, &owner);
    rctl_webrtc_handle_signal(json{{"id", peer.id}, {"kind", "open"}, {"payload", {{"role", "camera"},
        {"scopes", {"camera", "files.read", "screen.view", "terminal"}}, {"authorization_revision", 4}, {"ice", json::array()}}}}.dump().c_str());
    assert(waitLoopback([&] { return !peer.nonce.empty(); }));
    rctl_webrtc_handle_signal(json{{"id", peer.id}, {"kind", "authorization_renew"}, {"payload", {{"nonce", peer.nonce}, {"authorization_revision", 4}}}}.dump().c_str());
    assert(waitLoopback([&] { return peer.open.count("controller-operations") != 0; }, 20));
    std::shared_ptr<rtc::DataChannel> operations;
    { std::lock_guard<std::mutex> lock(peer.mutex); operations = peer.channels["controller-operations"]; }
    controllerScopesSeen.clear();
    operations->send(std::string(R"({"id":1,"op":"camera.live.status","args":{}})"));
    assert(waitLoopback([&] { return !peer.operationReplies.empty(); }));
    assert(peer.operationReplies[0] == R"({"id":1,"result":{}})" && controllerScopesSeen == R"(["camera","files.read","screen.view","terminal"])");
    {
        std::lock_guard<std::mutex> lock(peer.mutex);
        assert(!peer.channels.count("controller-transfer") && !peer.channels.count("controller-terminal"));
    }
    auto session = g_sessions.at(peer.id);
    assert(session->camera && !session->controllerTransfer && !session->controllerTerminal);
    controllerDrained = true;
    rctl_webrtc_handle_signal(json{{"id", peer.id}, {"kind", "close"}}.dump().c_str());
    assert(!g_sessions.count(peer.id));
    rctl_webrtc_unroute_session(peer.id.c_str());
    peer.pc->close();
    loopback = nullptr;
    rctl_webrtc_set_controller_channels(nullptr, nullptr, 64 * 1024);
    rctl_webrtc_set_controller_operations(nullptr, nullptr);
    puts("camera PeerConnection: controller-operations opens and replies; no transfer or terminal channel");
}

// No controller channel exists before the dispatcher is installed (startup).
static void testNoOperationsBeforeDispatcher() {
    int owner;
    rctl_webrtc_set_controller_operations(nullptr, nullptr);
    auto early = openController("before-dispatcher", &owner, R"(["screen.view","terminal"])");
    assert(!early->controllerOperations && !early->controllerTransfer && !early->controllerTerminal);
    assert(!rctl_webrtc_controller_operations_current("before-dispatcher"));
    rctl_webrtc_close_owner(&owner);
    puts("no controller channels before the dispatcher is installed");
}

// --- Review round 2: the teardown claim is taken with the removal ---------------

// Two sessions expire in one tick. While the first one's end still runs, the
// relay's close for the second arrives. The second was unpublished and claimed
// together, so the device answers `close` and acknowledges `closed` only after
// the second's own teardown (review finding: it answered `closed` at once).
static std::shared_ptr<Session> claimedSecond;
static std::string claimedFirstId, claimedSecondId, claimedReply;
static bool claimedSecondOpen = false;
static unsigned claimedEnds = 0;
static void closeSecondDuringFirst(const char *id) {
    if (claimedFirstId != id) return;
    rctl_webrtc_handle_signal(json{{"id", claimedSecondId}, {"kind", "close"}}.dump().c_str());
    auto kinds = signalsFor(claimedSecondId);
    claimedReply = kinds.empty() ? "none" : kinds.back();
    claimedSecondOpen = claimedSecond->pc->state() != rtc::PeerConnection::State::Closed;
}
static bool controllerEndClosingSecond(const char *id) { ++claimedEnds; closeSecondDuringFirst(id); return true; }
static bool guestEndClosingSecond(const char *id) { ++claimedEnds; closeSecondDuringFirst(id); return true; }
static std::shared_ptr<Session> openRecorded(const std::string &id, void *owner, bool guest) {
    rctl_webrtc_route_relay_session(id.c_str(), recordSignal, owner);
    json payload = guest ? json{{"access_mode", "guest-v1"}, {"allow_direct", true}, {"role", "screen"}, {"authorization_revision", 1},
                                {"permissions", {"screen.view"}}, {"ice", json::array()}}
                         : json{{"role", "screen"}, {"scopes", {"screen.view"}}, {"authorization_revision", 4}, {"ice", json::array()}};
    rctl_webrtc_handle_signal(json{{"id", id}, {"kind", "open"}, {"payload", payload}}.dump().c_str());
    json renew = {{"nonce", getChallengeNonce()}, {"authorization_revision", guest ? 1 : 4}};
    if (guest) renew["remaining_ms"] = 20000;
    rctl_webrtc_handle_signal(json{{"id", id}, {"kind", "authorization_renew"}, {"payload", renew}}.dump().c_str());
    return g_sessions.at(id);
}
static void testExpiryClaimsBothSessions() {
    int owner;
    rctl_webrtc_set_controller_operations(controllerRequest, controllerEndClosingSecond);
    claimedFirstId = "tick-claim-a";
    claimedSecondId = "tick-claim-b";
    claimedEnds = 0;
    auto first = openRecorded(claimedFirstId, &owner, false);
    claimedSecond = openRecorded(claimedSecondId, &owner, false);
    {
        std::lock_guard<std::mutex> lk(g_mtx);
        first->lease->expiresAt = claimedSecond->lease->expiresAt = authorization_now() - 1;
    }
    authorization_tick(authorization_now());
    assert(claimedEnds == 2);                        // each session's end ran once
    assert(claimedReply == "close" && claimedSecondOpen);
    assert(signalsFor(claimedSecondId) == std::vector<std::string>({"close", "closed"}));
    assert(claimedSecond->pc->state() == rtc::PeerConnection::State::Closed && !g_closedOwed.count(claimedSecondId));
    assert(signalsFor(claimedFirstId) == std::vector<std::string>({"close"}));   // the relay has not asked yet
    rctl_webrtc_close_owner(&owner);
    claimedSecond.reset();
    rctl_webrtc_set_controller_operations(nullptr, nullptr);
    puts("two sessions expiring in one tick: a close for the second during the first's end is answered close, then closed after its teardown");
}
// SpringBoard loss ends every guest at once: the same window, for guests.
static void testGuestLossClaimsAllSessions() {
    int owner;
    rctl_webrtc_set_guest_operations(nullptr, guestEndClosingSecond, nullptr);
    claimedFirstId = "loss-claim-a";
    claimedSecondId = "loss-claim-b";
    claimedEnds = 0;
    claimedReply.clear();
    openRecorded(claimedFirstId, &owner, true);
    claimedSecond = openRecorded(claimedSecondId, &owner, true);
    rctl_webrtc_guest_input_unavailable();
    assert(claimedEnds == 2 && claimedReply == "close" && claimedSecondOpen);
    assert(claimedSecond->pc->state() == rtc::PeerConnection::State::Closed);
    assert(signalsFor(claimedSecondId) == std::vector<std::string>({"close"}) && g_closedOwed.count(claimedSecondId));
    authorization_tick(authorization_now());          // the owed acknowledgement, after teardown
    assert(signalsFor(claimedSecondId) == std::vector<std::string>({"close", "closed"}) && !g_closedOwed.count(claimedSecondId));
    rctl_webrtc_close_owner(&owner);
    claimedSecond.reset();
    rctl_webrtc_set_guest_operations(nullptr, nullptr, nullptr);
    puts("guest input loss: a close racing the shared teardown is answered close, closed only after it");
}

static std::mutex guestInputLogMutex;
struct GuestInputEventRecord {
    std::string owner;
    int kind, a, b, c;
    double x, y;
};
static std::vector<GuestInputEventRecord> guestInputEvents;
static unsigned guestEndAsyncCalls = 0;
static unsigned guestEndFenceCalls = 0;
static void recordGuestInputEvent(const char *owner, double, int kind, int a, int b, int c, double x, double y) {
    std::lock_guard<std::mutex> lock(guestInputLogMutex);
    guestInputEvents.push_back(GuestInputEventRecord{owner ? owner : "", kind, a, b, c, x, y});
}
static bool recordGuestInputEnd(const char *, bool wait) {
    std::lock_guard<std::mutex> lock(guestInputLogMutex);
    if (wait) ++guestEndFenceCalls; else ++guestEndAsyncCalls;
    return true;
}

// A LAN owner touch/key calling rctl_webrtc_owner_input_override() on a live
// guest session must only preempt and release that guest's held input (sending
// `input_busy` on `state`) without adding the id to g_guestRetiring, retiring
// SpringBoard state, or causing authorization_tick() to emit `closed`.
static void testOwnerOverridePreemptsWithoutClosingGuest() {
    int owner;
    {
        std::lock_guard<std::mutex> lock(guestInputLogMutex);
        guestInputEvents.clear();
        guestEndAsyncCalls = 0;
        guestEndFenceCalls = 0;
    }
    rctl_webrtc_set_guest_input_cb(recordGuestInputEvent, recordGuestInputEnd);
    rctl_webrtc_set_guest_operations(nullptr, operationsDrained, nullptr);

    LoopbackController peer;
    loopback = &peer;
    peer.id = "guest-owner-override";
    peer.pc = std::make_shared<rtc::PeerConnection>(rtc::Configuration());
    peer.attachAnswerSignaling();
    peer.pc->onDataChannel([&](std::shared_ptr<rtc::DataChannel> channel) {
        const auto label = channel->label();
        channel->onOpen([&, label] { std::lock_guard<std::mutex> lock(peer.mutex); peer.open.insert(label); peer.changed.notify_all(); });
        channel->onMessage([&, label](rtc::message_variant message) {
            if (label != "state") return;
            if (auto *text = std::get_if<std::string>(&message)) {
                std::lock_guard<std::mutex> lock(peer.mutex);
                peer.operationReplies.push_back(*text);
                peer.changed.notify_all();
            }
        });
        std::lock_guard<std::mutex> lock(peer.mutex);
        peer.channels[label] = channel;
        if (channel->isOpen()) peer.open.insert(label);
        peer.changed.notify_all();
    });

    rctl_webrtc_route_relay_session(peer.id.c_str(), [](void *ctx, const char *raw) {
        auto message = json::parse(raw);
        {
            std::lock_guard<std::mutex> lock(signalLogMutex);
            signalLog.emplace_back(message.value("id", std::string()), message.value("kind", std::string()));
        }
        loopbackSignal(ctx, raw);
    }, &owner);
    rctl_webrtc_handle_signal(json{{"id", peer.id}, {"kind", "open"}, {"payload", {
        {"access_mode", "guest-v1"}, {"allow_direct", true}, {"role", "screen"},
        {"authorization_revision", 1},
        {"permissions", {"screen.view", "input.touch", "input.keyboard", "input.text", "files.list"}},
        {"ice", json::array()}
    }}}.dump().c_str());
    assert(waitLoopback([&] { return !peer.nonce.empty(); }));
    rctl_webrtc_handle_signal(json{{"id", peer.id}, {"kind", "authorization_renew"}, {"payload", {
        {"nonce", peer.nonce}, {"authorization_revision", 1}, {"remaining_ms", 20000}
    }}}.dump().c_str());
    assert(waitLoopback([&] { return peer.open.count("control") && peer.open.count("state") && peer.open.count("guest-operations"); }, 20));
    auto session = g_sessions.at(peer.id);
    assert(rctl_webrtc_guest_operations_current(peer.id.c_str()));

    // Guest holds one touch contact (finger 1) and one key (page 7, usage 4).
    {
        std::shared_ptr<rtc::DataChannel> control;
        { std::lock_guard<std::mutex> lock(peer.mutex); control = peer.channels["control"]; }
        control->send(std::string(R"({"t":"t","p":0,"i":1,"x":0.25,"y":0.75})"));
        control->send(std::string(R"({"t":"k","pg":7,"u":4,"d":1})"));
    }
    for (int i = 0; i < 500; ++i) {
        { std::lock_guard<std::mutex> lock(guestInputLogMutex); if (guestInputEvents.size() >= 2) break; }
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    {
        std::lock_guard<std::mutex> lock(guestInputLogMutex);
        assert(guestInputEvents.size() == 2);
        guestEndAsyncCalls = 0;
        guestEndFenceCalls = 0;
    }
    {
        std::lock_guard<std::mutex> lk(g_mtx);
        assert(g_guestInputOwner == peer.id);
        assert(session->guestInput->contacts.size() == 1 && session->guestInput->keys.size() == 1);
    }

    // LAN owner touch preempts held guest input without retiring or closing the guest.
    rctl_webrtc_owner_input_event(0, 0, 0, 0);

    {
        std::lock_guard<std::mutex> lk(g_mtx);
        assert(g_guestInputOwner.empty());
        assert(g_guestRetiring.count(peer.id) == 0);
        assert(g_closedOwed.count(peer.id) == 0);
        assert(g_sessions.count(peer.id) == 1);
        assert(g_authorizations.count(peer.id) == 1);
        assert(!session->guestInput->disabled);
        assert(session->guestInput->contacts.empty() && session->guestInput->keys.empty());
    }
    {
        std::lock_guard<std::mutex> lock(guestInputLogMutex);
        assert(guestEndAsyncCalls == 0 && guestEndFenceCalls == 0);
        assert(guestInputEvents.size() == 4);
        bool sawTouchUp = false, sawKeyUp = false;
        for (size_t i = 2; i < guestInputEvents.size(); ++i) {
            const auto &ev = guestInputEvents[i];
            assert(ev.owner == peer.id);
            if (ev.kind == 0 && ev.a == 2 && ev.b == 1 && ev.x == 0.25 && ev.y == 0.75) sawTouchUp = true;
            if (ev.kind == 1 && ev.a == 7 && ev.b == 4 && ev.c == 0) sawKeyUp = true;
        }
        assert(sawTouchUp && sawKeyUp);
    }

    // Watchdog tick must NOT send `closed` or `close` for the still-live guest session.
    authorization_tick(authorization_now());
    authorization_tick(authorization_now());
    assert(signalsFor(peer.id).empty());
    assert(session->pc->state() != rtc::PeerConnection::State::Closed);
    assert(rctl_webrtc_guest_operations_current(peer.id.c_str()));

    // Guest receives `input_busy: true` (never `input_blocked`) on `state`.
    assert(waitLoopback([&] {
        for (const auto &msg : peer.operationReplies) {
            auto parsed = json::parse(msg);
            if (parsed.value("input_busy", false)) return true;
        }
        return false;
    }));
    {
        std::lock_guard<std::mutex> lock(peer.mutex);
        for (const auto &msg : peer.operationReplies) {
            auto parsed = json::parse(msg);
            assert(!parsed.contains("input_blocked"));
        }
    }

    // While owner holds contact 0 / busy window is active, guest input is refused.
    assert(!rctl_webrtc_guest_text_key(peer.id.c_str(), 4, 1));
    {
        std::shared_ptr<rtc::DataChannel> control;
        { std::lock_guard<std::mutex> lock(peer.mutex); control = peer.channels["control"]; }
        control->send(std::string(R"({"t":"t","p":0,"i":2,"x":0.5,"y":0.5})"));
    }
    std::this_thread::sleep_for(std::chrono::milliseconds(150));
    {
        std::lock_guard<std::mutex> lock(guestInputLogMutex);
        assert(guestInputEvents.size() == 4);
    }
    assert(signalsFor(peer.id).empty() && rctl_webrtc_guest_operations_current(peer.id.c_str()));

    // After owner releases contact and busy window expires, guest input resumes and clears input_busy.
    rctl_webrtc_owner_input_event(0, 2, 0, 0);
    { std::lock_guard<std::mutex> lk(g_mtx); g_ownerInputBusyUntil = authorization_now() - 0.1; }
    {
        std::shared_ptr<rtc::DataChannel> control;
        { std::lock_guard<std::mutex> lock(peer.mutex); control = peer.channels["control"]; }
        control->send(std::string(R"({"t":"t","p":0,"i":2,"x":0.5,"y":0.5})"));
        control->send(std::string(R"({"t":"t","p":2,"i":2,"x":0.5,"y":0.5})"));
    }
    for (int i = 0; i < 500; ++i) {
        { std::lock_guard<std::mutex> lock(guestInputLogMutex); if (guestInputEvents.size() >= 6) break; }
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    {
        std::lock_guard<std::mutex> lock(guestInputLogMutex);
        assert(guestInputEvents.size() == 6);
    }
    assert(waitLoopback([&] {
        for (const auto &msg : peer.operationReplies) {
            auto parsed = json::parse(msg);
            if (parsed.contains("input_busy") && parsed["input_busy"] == false) return true;
        }
        return false;
    }));
    assert(rctl_webrtc_guest_text_key(peer.id.c_str(), 4, 1));
    assert(rctl_webrtc_guest_text_key(peer.id.c_str(), 4, 0));

    // Only a real teardown retires the guest session and sends `closed`.
    rctl_webrtc_handle_signal(json{{"id", peer.id}, {"kind", "close"}}.dump().c_str());
    assert(!g_sessions.count(peer.id) && !g_authorizations.count(peer.id));
    for (int i = 0; i < 200 && session->pc->state() != rtc::PeerConnection::State::Closed; ++i) {
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    assert(session->pc->state() == rtc::PeerConnection::State::Closed);
    assert(session->guestInput->disabled);
    assert(signalsFor(peer.id) == std::vector<std::string>({"closed"}));
    {
        std::lock_guard<std::mutex> lock(guestInputLogMutex);
        assert(guestEndAsyncCalls >= 1 && guestEndFenceCalls >= 1);
    }
    rctl_webrtc_unroute_session(peer.id.c_str());
    peer.pc->resetCallbacks();
    peer.pc->close();
    loopback = nullptr;
    rctl_webrtc_set_guest_input_cb(nullptr, nullptr);
    rctl_webrtc_set_guest_operations(nullptr, nullptr, nullptr);
    puts("Owner input override preempts held guest input with input_busy without closing the guest session");
}

// --- The device signals only a complete, authorized, published session ----------

static std::vector<std::string> allSignalsFor(const std::string &id) {
    std::lock_guard<std::mutex> lock(signalLogMutex);
    std::vector<std::string> kinds;
    for (const auto &entry : signalLog)
        if (entry.first == id) kinds.push_back(entry.second);
    return kinds;
}
static size_t mediaSections(const std::string &sdp, const std::string &type = "") {
    size_t count = 0;
    const std::string line = "\nm=" + type;
    for (size_t at = sdp.find(line); at != std::string::npos; at = sdp.find(line, at + 1)) ++count;
    return count;
}
static bool confirmGuestEnd(const char *, bool) { return true; }

// The relay's close, an expiry or SpringBoard loss can retire the lease while
// start_session() is still building the session; the final check then rejects
// it. With auto-negotiation, libdatachannel offers and gathers candidates on
// the first createDataChannel(), so such a session would already have sent its
// SDP and ICE candidates. Cover the PeerConnections whose first channel is an
// operations channel (controller screen/camera, guest screen/data-only).
static void testRejectedSetupSignalsNothing() {
    int owner;
    controllerDrained = true;
    rctl_webrtc_set_controller_operations(controllerRequest, controllerEnd);
    rctl_webrtc_set_controller_channels(recordChannelMessage, recordChannelWritable, 0);
    rctl_webrtc_set_guest_operations(nullptr, operationsDrained, nullptr);
    struct ControllerCase { const char *id; bool camera; std::vector<std::string> scopes; };
    const ControllerCase controllers[] = {
        {"rejected-controller-screen", false, {"audio.listen", "files.read", "microphone.talk", "screen.view", "terminal"}},
        {"rejected-controller-camera", true, {"camera", "screen.view"}},
    };
    for (const auto &c : controllers) {
        rctl_webrtc_route_relay_session(c.id, recordSignal, &owner);
        auto lease = std::make_shared<rctl::ControllerAuthorizationLease>(4, authorization_now());
        lease->confirmed = true;
        lease->retired = true;
        start_session(c.id, json::array(), c.camera, rctl::scopedWebRTCPermissions(c.scopes), lease);
        assert(!g_sessions.count(c.id));
    }
    struct GuestCase { const char *id; const char *role; std::vector<std::string> rights; };
    const GuestCase guests[] = {
        {"rejected-guest-screen", "screen", {"files.list", "screen.view"}},
        {"rejected-guest-operations", "operations", {"audio.microphone.listen", "files.list"}},
    };
    for (const auto &c : guests) {
        rctl_webrtc_route_relay_session(c.id, recordSignal, &owner);
        rctl_webrtc_handle_signal(json{{"id", c.id}, {"kind", "open"}, {"payload", {{"access_mode", "guest-v1"}, {"allow_direct", true},
            {"role", c.role}, {"authorization_revision", 1}, {"permissions", c.rights}, {"ice", json::array()}}}}.dump().c_str());
        std::shared_ptr<rctl::ControllerAuthorizationLease> lease;
        { std::lock_guard<std::mutex> lk(g_mtx); lease = g_authorizations.at(c.id).lease; lease->retired = true; }
        rctl::WebRTCPermissions permissions;
        assert(rctl::guestWebRTCPermissions(c.rights, permissions));
        start_session(c.id, json::array(), false, permissions, lease);
        assert(!g_sessions.count(c.id));
    }
    // Loopback host candidates follow an offer within milliseconds.
    std::this_thread::sleep_for(std::chrono::milliseconds(500));
    for (const char *id : {"rejected-controller-screen", "rejected-controller-camera", "rejected-guest-screen", "rejected-guest-operations"}) {
        for (const auto &kind : allSignalsFor(id)) assert(kind != "offer" && kind != "candidate" && kind != "answer");
    }
    rctl_webrtc_close_owner(&owner);
    rctl_webrtc_set_guest_operations(nullptr, nullptr, nullptr);
    rctl_webrtc_set_controller_channels(nullptr, nullptr, 64 * 1024);
    rctl_webrtc_set_controller_operations(nullptr, nullptr);
    puts("a session rejected by the final lease check sends no offer and no candidate");
}

// Every session type, against a real controller PeerConnection that answers
// from inside the offer callback. The offer is single, comes from the
// published session, precedes every candidate and describes the whole session.
struct EndToEndCase {
    const char *id;
    json open;          // the open payload, as LAN, the relay or a guest sends it
    int64_t revision;   // 0: no lease (LAN, admin browser, an old relay's scoped open)
    bool guest;
    bool media;
    std::set<std::string> labels;
};
static void connectEndToEnd(const EndToEndCase &c) {
    int owner;
    LoopbackController peer;
    loopback = &peer;
    peer.id = c.id;
    peer.pc = std::make_shared<rtc::PeerConnection>(rtc::Configuration());
    peer.attachAnswerSignaling();
    peer.pc->onDataChannel([&](std::shared_ptr<rtc::DataChannel> channel) {
        const auto label = channel->label();
        channel->onOpen([&, label] { std::lock_guard<std::mutex> lock(peer.mutex); peer.open.insert(label); peer.changed.notify_all(); });
        std::lock_guard<std::mutex> lock(peer.mutex);
        peer.channels[label] = channel;
        if (channel->isOpen()) peer.open.insert(label);
        peer.changed.notify_all();
    });
    rctl_webrtc_route_relay_session(c.id, loopbackSignal, &owner);
    rctl_webrtc_handle_signal(json{{"id", c.id}, {"kind", "open"}, {"payload", c.open}}.dump().c_str());
    if (c.revision) {
        assert(waitLoopback([&] { return !peer.nonce.empty(); }));
        json renew = {{"nonce", peer.nonce}, {"authorization_revision", c.revision}};
        if (c.guest) renew["remaining_ms"] = 20000;
        rctl_webrtc_handle_signal(json{{"id", c.id}, {"kind", "authorization_renew"}, {"payload", renew}}.dump().c_str());
    }
    assert(waitLoopback([&] {
        return std::all_of(c.labels.begin(), c.labels.end(), [&](const std::string &label) { return peer.open.count(label) != 0; });
    }, 20));
    auto session = g_sessions.at(c.id);
    if (c.media) {
        for (int i = 0; i < 1000 && !session->track->isOpen(); ++i) std::this_thread::sleep_for(std::chrono::milliseconds(10));
        assert(session->track->isOpen());
    }
    assert(session->pc->state() == rtc::PeerConnection::State::Connected);
    assert(session->pc->signalingState() == rtc::PeerConnection::SignalingState::Stable && !session->pc->negotiationNeeded());
    {
        std::lock_guard<std::mutex> lock(peer.mutex);
        const auto &kinds = peer.deviceSignals;
        const auto offer = std::find(kinds.begin(), kinds.end(), std::string("offer"));
        assert(std::count(kinds.begin(), kinds.end(), std::string("offer")) == 1);
        assert(std::count(kinds.begin(), kinds.end(), std::string("answer")) == 0);
        assert(std::find(kinds.begin(), offer, std::string("candidate")) == offer);
        assert(peer.offerFromPublishedSession);
        // All channels share one SCTP association; media is the only other section.
        assert(mediaSections(peer.offerSdp, "application") == 1);
        assert(mediaSections(peer.offerSdp, "video") == (c.media ? 1u : 0u));
        assert(mediaSections(peer.offerSdp) == (c.media ? 2u : 1u));
        std::set<std::string> created;
        for (const auto &entry : peer.channels) created.insert(entry.first);
        assert(created == c.labels && peer.open == c.labels);
    }
    rctl_webrtc_handle_signal(json{{"id", c.id}, {"kind", "close"}}.dump().c_str());
    assert(!g_sessions.count(c.id));
    // A connected PeerConnection finishes closing its SCTP transport asynchronously.
    for (int i = 0; i < 200 && session->pc->state() != rtc::PeerConnection::State::Closed; ++i)
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    assert(session->pc->state() == rtc::PeerConnection::State::Closed);
    rctl_webrtc_close_owner(&owner);
    peer.pc->resetCallbacks();
    peer.pc->close();
    loopback = nullptr;
}
static void testEverySessionTypeOffersOnceAfterPublication() {
    controllerDrained = true;
    rctl_webrtc_set_controller_operations(controllerRequest, controllerEnd);
    rctl_webrtc_set_controller_channels(recordChannelMessage, recordChannelWritable, 0);
    rctl_webrtc_set_guest_input_cb(nullptr, confirmGuestEnd);
    rctl_webrtc_set_guest_operations(nullptr, operationsDrained, nullptr);
    const std::set<std::string> fullTrust = {"audio", "control", "files", "mic-in", "pointer", "pointer-motion", "room-mic", "state"};
    const json lanScreen = {{"role", "screen"}, {"ice", json::array()}};
    const EndToEndCase cases[] = {
        // Term.mm's LAN opens, and the relay's admin-browser open (same payload).
        {"lws_7_1", lanScreen, 0, false, true, fullTrust},
        {"lcam_7_2", {{"role", "camera"}, {"ice", json::array()}}, 0, false, true, {"state"}},
        {"admin-browser-screen", lanScreen, 0, false, true, fullTrust},
        // An old relay's scoped open without a revision: no lease, no operations.
        {"legacy-scoped-screen", {{"role", "screen"}, {"scopes", {"device.control", "screen.view"}}, {"ice", json::array()}}, 0, false, true,
         {"control", "pointer", "pointer-motion", "state"}},
        {"controller-screen-e2e", {{"role", "screen"}, {"scopes", {"audio.listen", "files.read", "microphone.talk", "screen.view", "terminal"}},
         {"authorization_revision", 4}, {"ice", json::array()}}, 4, false, true,
         {"audio", "controller-operations", "controller-terminal", "controller-transfer", "mic-in", "room-mic", "state"}},
        {"controller-camera-e2e", {{"role", "camera"}, {"scopes", {"camera", "screen.view"}}, {"authorization_revision", 4}, {"ice", json::array()}},
         4, false, true, {"controller-operations", "state"}},
        {"guest-screen-e2e", {{"access_mode", "guest-v1"}, {"allow_direct", true}, {"role", "screen"}, {"authorization_revision", 1},
         {"permissions", {"files.list", "input.touch", "screen.view"}}, {"ice", json::array()}}, 1, true, true, {"control", "guest-operations", "state"}},
        {"guest-operations-e2e", {{"access_mode", "guest-v1"}, {"allow_direct", true}, {"role", "operations"}, {"authorization_revision", 1},
         {"permissions", {"audio.microphone.listen", "files.list"}}, {"ice", json::array()}}, 1, true, false, {"guest-operations", "room-mic", "state"}},
        {"guest-camera-e2e", {{"access_mode", "guest-v1"}, {"allow_direct", true}, {"role", "camera"}, {"authorization_revision", 1},
         {"permissions", {"camera.live"}}, {"ice", json::array()}}, 1, true, true, {"state"}},
    };
    for (const auto &c : cases) connectEndToEnd(c);
    rctl_webrtc_set_guest_operations(nullptr, nullptr, nullptr);
    rctl_webrtc_set_guest_input_cb(nullptr, nullptr);
    rctl_webrtc_set_controller_channels(nullptr, nullptr, 64 * 1024);
    rctl_webrtc_set_controller_operations(nullptr, nullptr);
    puts("LAN, admin-browser, legacy scoped, controller and guest sessions: one offer, after publication, answered at once, connected");
}

// Controllers never offer (the relay closes a socket that tries). On direct
// LAN the device ignores one: it neither rolls back its pending offer nor
// renegotiates a connected session.
static void testControllerOfferIgnored() {
    int owner;
    rtc::PeerConnection rogue;
    auto rogueChannel = rogue.createDataChannel("rogue");   // auto-offers locally
    const std::string rogueOffer = std::string(*rogue.localDescription());
    const char *id = "lws_8_3";
    const auto offerSignal = json{{"id", id}, {"kind", "offer"}, {"payload", {{"sdp", rogueOffer}}}}.dump();

    LoopbackController peer;
    loopback = &peer;
    peer.id = id;
    peer.holdOffer = true;
    peer.pc = std::make_shared<rtc::PeerConnection>(rtc::Configuration());
    peer.attachAnswerSignaling();
    peer.pc->onDataChannel([&](std::shared_ptr<rtc::DataChannel> channel) {
        const auto label = channel->label();
        channel->onOpen([&, label] { std::lock_guard<std::mutex> lock(peer.mutex); peer.open.insert(label); peer.changed.notify_all(); });
        std::lock_guard<std::mutex> lock(peer.mutex);
        peer.channels[label] = channel;
        if (channel->isOpen()) peer.open.insert(label);
        peer.changed.notify_all();
    });
    rctl_webrtc_route_relay_session(id, loopbackSignal, &owner);
    rctl_webrtc_handle_signal(json{{"id", id}, {"kind", "open"}, {"payload", {{"role", "screen"}, {"ice", json::array()}}}}.dump().c_str());
    assert(waitLoopback([&] { return !peer.offerSdp.empty(); }));
    auto session = g_sessions.at(id);
    const auto deviceUfrag = session->pc->localDescription()->iceUfrag();

    // Before the answer: the device keeps its own offer.
    rctl_webrtc_handle_signal(offerSignal.c_str());
    assert(session->pc->signalingState() == rtc::PeerConnection::SignalingState::HaveLocalOffer);
    assert(session->pc->localDescription()->type() == rtc::Description::Type::Offer);
    assert(session->pc->localDescription()->iceUfrag() == deviceUfrag && !session->pc->remoteDescription());
    std::string heldOffer;
    { std::lock_guard<std::mutex> lock(peer.mutex); heldOffer = peer.offerSdp; }
    peer.applyOffer(heldOffer);
    assert(waitLoopback([&] { return peer.open.count("state") && peer.open.count("control"); }, 20));
    assert(session->pc->state() == rtc::PeerConnection::State::Connected);
    const auto controllerUfrag = session->pc->remoteDescription()->iceUfrag();

    // Connected: no renegotiation, the session keeps working.
    rctl_webrtc_handle_signal(offerSignal.c_str());
    std::this_thread::sleep_for(std::chrono::milliseconds(200));
    assert(session->pc->signalingState() == rtc::PeerConnection::SignalingState::Stable);
    assert(session->pc->remoteDescription()->iceUfrag() == controllerUfrag);
    assert(session->pc->localDescription()->iceUfrag() == deviceUfrag);
    assert(session->pc->state() == rtc::PeerConnection::State::Connected && session->stateDc->isOpen());
    {
        std::lock_guard<std::mutex> lock(peer.mutex);
        assert(std::count(peer.deviceSignals.begin(), peer.deviceSignals.end(), std::string("offer")) == 1);
        assert(std::count(peer.deviceSignals.begin(), peer.deviceSignals.end(), std::string("answer")) == 0);
        assert(peer.channels.at("control")->isOpen());
    }
    rctl_webrtc_handle_signal(json{{"id", id}, {"kind", "close"}}.dump().c_str());
    rctl_webrtc_close_owner(&owner);
    peer.pc->resetCallbacks();
    peer.pc->close();
    loopback = nullptr;
    rogue.close();
    puts("a controller offer neither rolls back the device's offer nor renegotiates a connected session");
}

// --- Stage 2 review: local signaling, principals per relay, camera control --------

// S2-D1: a local /ws/signal route carries only the LAN session its socket
// opened. The browser's close, a scoped or identified open, an authorization
// reply or an offer never reach the bridge from it, and a scoped open sent on
// a local route is refused outright, so a LAN peer cannot hold a leased
// session or join a controller's principal.
static void testLocalSignalingIsLanOnly() {
    int relay, local;
    rctl_webrtc_set_controller_operations(controllerRequest, controllerEnd);
    auto phoneScreen = openIdentified("d1-relay-screen", &relay, "ctl_phone", false);
    assert(phoneScreen && rctl_webrtc_controller_principal_last("d1-relay-screen"));
    const char *lan = "lws_d1";
    rctl_webrtc_route_session(lan, discard, &local);   // as core/net/Term.mm does
    rctl_webrtc_handle_signal(R"({"type":"webrtc_signal","id":"lws_d1","kind":"open","payload":{"role":"screen","ice":[]}})");
    auto session = g_sessions.at(lan);
    assert(!session->lease && !session->controllerOperations);
    for (const char *message : {
             R"({"kind":"close"})",
             R"({"kind":"open","payload":{"role":"screen","scopes":["camera","screen.view"],"authorization_revision":4,"controller_id":"ctl_phone","ice":[]}})",
             R"({"kind":"authorization_renew","payload":{"nonce":"00","authorization_revision":4}})",
             R"({"kind":"offer","payload":{"sdp":"v=0"}})",
             R"({"kind":"operations"})", R"({"payload":{}})", R"([1,2])", R"({"kind":7})"}) {
        rctl_webrtc_handle_local_signal(lan, message);
        std::lock_guard<std::mutex> lk(g_mtx);
        assert(g_sessions.count(lan) && g_sessions.at(lan) == session && !g_authorizations.count(lan));
    }
    // The browser's answer and candidates still reach the session.
    rctl_webrtc_handle_local_signal(lan, R"({"kind":"candidate","payload":{"candidate":"bogus","mid":"0"}})");
    assert(g_sessions.count(lan));
    // Sent straight to the bridge on a local route, relay assertions are refused.
    const char *intruder = "lws_d1_intruder";
    rctl_webrtc_route_session(intruder, captureChallenge, &local);
    challengeNonce.clear();
    rctl_webrtc_handle_signal(R"({"id":"lws_d1_intruder","kind":"open","payload":{"role":"screen","scopes":["camera","screen.view"],"authorization_revision":4,"controller_id":"ctl_phone","ice":[]}})");
    rctl_webrtc_handle_signal(R"({"id":"lws_d1_intruder","kind":"open","payload":{"role":"screen","access_mode":"guest-v1","permissions":["screen.view"],"authorization_revision":1,"allow_direct":true,"ice":[]}})");
    rctl_webrtc_handle_signal(R"({"id":"lws_d1_intruder","kind":"open","payload":{"role":"screen","scopes":["screen.view"],"ice":[]}})");
    rctl_webrtc_handle_signal(R"({"id":"lws_d1_intruder","kind":"authorization_renew","payload":{"nonce":"00","authorization_revision":4}})");
    {
        std::lock_guard<std::mutex> lk(g_mtx);
        assert(!g_authorizations.count(intruder) && !g_sessions.count(intruder) && challengeNonce.empty());
    }
    char principal[192];
    assert(!rctl_webrtc_controller_principal(intruder, principal, sizeof principal));
    assert(rctl_webrtc_controller_principal_last("d1-relay-screen"));   // nobody joined the phone's principal
    rctl_webrtc_close_owner(&local);
    rctl_webrtc_close_owner(&relay);
    puts("local /ws/signal: only answer and candidate pass; relay envelopes are refused on local routes");
}

// S2-D2: the same controller id and revision from two relay connections are
// two principals; within one relay a controller's screen and camera share one,
// and camera control follows its live camera session (S2-D7).
static void testPrincipalsPerRelay() {
    int relayA, relayB;
    rctl_webrtc_set_controller_operations(controllerRequest, controllerEnd);
    auto aScreen = openIdentified("d2-a-screen", &relayA, "ctl_phone", false);
    auto bCamera = openIdentified("d2-b-camera", &relayB, "ctl_phone", true);
    assert(aScreen && bCamera);
    const std::string a = principalOf("d2-a-screen"), b = principalOf("d2-b-camera");
    assert(!a.empty() && !b.empty() && a != b);
    assert(rctl_webrtc_controller_principal_last("d2-a-screen") && rctl_webrtc_controller_principal_last("d2-b-camera"));
    assert(!rctl_webrtc_controller_principal_camera_live("d2-a-screen"));   // relay B's camera is not A's
    auto aCamera = openIdentified("d2-a-camera", &relayA, "ctl_phone", true);
    assert(aCamera && principalOf("d2-a-camera") == a);
    assert(!rctl_webrtc_controller_principal_last("d2-a-screen") && rctl_webrtc_controller_principal_camera_live("d2-a-screen"));
    assert(!rctl_webrtc_controller_principal_camera_live("d2-a-camera"));   // its sibling shows the screen
    closeSignal("d2-a-camera");
    rctl_webrtc_unroute_session("d2-a-camera");
    assert(!rctl_webrtc_controller_principal_camera_live("d2-a-screen"));   // camera control may go
    // Relay A disconnects; its owner number is never reused, also at the same
    // address, so a session from the reconnected client is a new principal.
    rctl_webrtc_close_owner(&relayA);
    auto again = openIdentified("d2-a-again", &relayA, "ctl_phone", false);
    assert(again && !principalOf("d2-a-again").empty() && principalOf("d2-a-again") != a && principalOf("d2-a-again") != b);
    rctl_webrtc_close_owner(&relayA);
    rctl_webrtc_close_owner(&relayB);
    puts("controller principals: scoped to the relay connection, shared by its screen and camera sessions, camera presence tracked");
}

// Regression (Finding 1): onError on a controller DataChannel does not set
// libdatachannel's DataChannel::isClosed(). The bridge must still drop the
// channel from rctl_webrtc_controller_channels(), fence sends/bufferedAmount,
// notify the dispatcher once (deduplicating a later real close), and never
// take g_mtx inside the SCTP callback path.
static void testControllerChannelOnErrorCoverage() {
    int owner;
    controllerDrained = true;
    rctl_webrtc_set_controller_operations(controllerRequest, controllerEnd);
    rctl_webrtc_set_controller_channels(recordChannelMessage, recordChannelWritable, 0);
    rctl_webrtc_set_controller_channel_closed(recordChannelClosed);

    LoopbackController peer;
    loopback = &peer;
    peer.id = "channels-onerror";
    peer.pc = std::make_shared<rtc::PeerConnection>(rtc::Configuration());
    peer.attachAnswerSignaling();
    peer.pc->onDataChannel([&](std::shared_ptr<rtc::DataChannel> channel) {
        const auto label = channel->label();
        channel->onOpen([&, label] { std::lock_guard<std::mutex> lock(peer.mutex); peer.open.insert(label); peer.changed.notify_all(); });
        std::lock_guard<std::mutex> lock(peer.mutex);
        peer.channels[label] = channel;
        if (channel->isOpen()) peer.open.insert(label);
        peer.changed.notify_all();
    });

    rctl_webrtc_route_relay_session(peer.id.c_str(), loopbackSignal, &owner);
    rctl_webrtc_handle_signal(json{{"id", peer.id}, {"kind", "open"}, {"payload", {{"role", "screen"},
        {"scopes", {"files.read", "screen.view", "terminal"}}, {"authorization_revision", 4}, {"ice", json::array()}}}}.dump().c_str());
    assert(waitLoopback([&] { return !peer.nonce.empty(); }));
    rctl_webrtc_handle_signal(json{{"id", peer.id}, {"kind", "authorization_renew"}, {"payload", {{"nonce", peer.nonce}, {"authorization_revision", 4}}}}.dump().c_str());
    assert(waitLoopback([&] { return peer.open.count("controller-transfer") && peer.open.count("controller-terminal") && peer.open.count("controller-operations"); }, 20));

    auto session = g_sessions.at(peer.id);
    const char *id = peer.id.c_str();
    for (int i = 0; i < 500 && (!session->controllerTransfer->isOpen() || !session->controllerTerminal->isOpen()); ++i)
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    assert(!session->controllerTransfer->isClosed() && session->controllerTransfer->isOpen());
    assert(!session->controllerTerminal->isClosed() && session->controllerTerminal->isOpen());
    assert((rctl_webrtc_controller_channels(id) & ((1u << RCTL_CONTROLLER_TRANSFER) | (1u << RCTL_CONTROLLER_TERMINAL))) ==
           ((1u << RCTL_CONTROLLER_TRANSFER) | (1u << RCTL_CONTROLLER_TERMINAL)));

    // Run the onError path while g_mtx is held to prove it is lock-free wrt
    // g_mtx and covers channels whose libdatachannel isClosed() is still false.
    {
        std::lock_guard<std::mutex> lk(g_mtx);
        controller_channel_closed(session, peer.id, RCTL_CONTROLLER_TRANSFER);
    }
    assert(!session->controllerTransfer->isClosed());
    assert(closedEventsFor(peer.id, RCTL_CONTROLLER_TRANSFER) == 1);
    assert((rctl_webrtc_controller_channels(id) & (1u << RCTL_CONTROLLER_TRANSFER)) == 0);
    assert((rctl_webrtc_controller_channels(id) & (1u << RCTL_CONTROLLER_TERMINAL)) != 0);
    assert(!rctl_webrtc_controller_channel_send(id, RCTL_CONTROLLER_TRANSFER, "x", 1, true));
    assert(rctl_webrtc_controller_channel_buffered(id, RCTL_CONTROLLER_TRANSFER) == SIZE_MAX);
    // Repeated error or subsequent real SCTP close must not notify twice.
    controller_channel_closed(session, peer.id, RCTL_CONTROLLER_TRANSFER);
    {
        std::shared_ptr<rtc::DataChannel> transfer;
        { std::lock_guard<std::mutex> lock(peer.mutex); transfer = peer.channels["controller-transfer"]; }
        transfer->close();
    }
    for (int i = 0; i < 500 && !session->controllerTransfer->isClosed(); ++i)
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    assert(session->controllerTransfer->isClosed());
    assert(closedEventsFor(peer.id, RCTL_CONTROLLER_TRANSFER) == 1);
    // Terminal channel stays usable until it errors/closes too.
    assert(rctl_webrtc_controller_channel_buffered(id, RCTL_CONTROLLER_TERMINAL) != SIZE_MAX);
    controller_channel_closed(session, peer.id, RCTL_CONTROLLER_TERMINAL);
    assert(closedEventsFor(peer.id, RCTL_CONTROLLER_TERMINAL) == 1);
    assert(rctl_webrtc_controller_channels(id) == 0);
    assert(!rctl_webrtc_controller_channel_send(id, RCTL_CONTROLLER_TERMINAL, "x", 1, false));
    assert(rctl_webrtc_controller_channel_buffered(id, RCTL_CONTROLLER_TERMINAL) == SIZE_MAX);

    rctl_webrtc_handle_signal(json{{"id", peer.id}, {"kind", "close"}}.dump().c_str());
    rctl_webrtc_unroute_session(id);
    peer.pc->resetCallbacks();
    peer.pc->close();
    loopback = nullptr;
    rctl_webrtc_set_controller_channel_closed(nullptr);
    rctl_webrtc_set_controller_channels(nullptr, nullptr, 64 * 1024);
    rctl_webrtc_set_controller_operations(nullptr, nullptr);
    puts("controller channel onError: excluded from channels mask, fenced for send/buffered, lock-free wrt g_mtx, deduplicated with onClosed");
}

// Regression (Finding 2): the relay treats a device-initiated `close` as
// confirmed cleanup. authorization_tick() and rctl_webrtc_guest_input_unavailable()
// must withhold unsolicited `close` until teardown, operations cleanup and any
// SpringBoard guest-input fence succeed, while preserving explicit `closed`
// ACKs, retries, bounded retirement, other peers and transport loss.
static std::set<std::string> pendingGuestOpsIds;
static bool selectiveGuestOpsEnd(const char *id) { return !pendingGuestOpsIds.count(id ? id : ""); }

static void testUnsolicitedCloseWaitsForConfirmedCleanup() {
    int relayA, relayB, local;
    auto openInteractiveGuest = [&](const char *id, void *owner, const std::vector<std::string> &permissions) {
        rctl_webrtc_route_relay_session(id, recordSignal, owner);
        rctl_webrtc_handle_signal(json{{"id", id}, {"kind", "open"}, {"payload", {
            {"access_mode", "guest-v1"}, {"allow_direct", true}, {"role", "screen"},
            {"authorization_revision", 1}, {"permissions", permissions}, {"ice", json::array()}
        }}}.dump().c_str());
        rctl_webrtc_handle_signal(json{{"id", id}, {"kind", "authorization_renew"}, {"payload", {
            {"nonce", getChallengeNonce()}, {"authorization_revision", 1}, {"remaining_ms", 20000}
        }}}.dump().c_str());
        return g_sessions.at(id);
    };

    // 1. Controller lease expiry with pending operations cleanup: withhold
    // unsolicited `close` across retries, keep principal & reopen block, then
    // emit unsolicited `close` once confirmed and answer relay `close` with `closed`.
    rctl_webrtc_set_controller_operations(controllerRequest, controllerEnd);
    controllerDrained = false;
    {
        const char *id = "uns-ctl-expire";
        rctl_webrtc_route_relay_session(id, recordSignal, &relayA);
        rctl_webrtc_handle_signal(json{{"id", id}, {"kind", "open"}, {"payload", {
            {"role", "screen"}, {"scopes", {"screen.view"}}, {"authorization_revision", 4},
            {"controller_id", "ctl_exp"}, {"ice", json::array()}
        }}}.dump().c_str());
        rctl_webrtc_handle_signal(json{{"id", id}, {"kind", "authorization_renew"}, {"payload", {
            {"nonce", getChallengeNonce()}, {"authorization_revision", 4}
        }}}.dump().c_str());
        auto session = g_sessions.at(id);
        const unsigned endsBefore = controllerEnds;
        { std::lock_guard<std::mutex> lk(g_mtx); session->lease->expiresAt = authorization_now() - 1; }
        authorization_tick(authorization_now());
        assert(!g_sessions.count(id) && !g_authorizations.count(id));
        assert(session->pc->state() == rtc::PeerConnection::State::Closed);
        assert(controllerEnds == endsBefore + 1);   // tried once in destroy_session, not doubled
        assert(g_controllerOperationsRetiring.count(id) && g_closePending.count(id) && !g_closedOwed.count(id));
        assert(signalsFor(id).empty());            // MUST NOT send unsolicited `close` yet
        assert(!principalOf(id).empty());
        // Cannot reopen the same id while retirement is pending.
        rctl_webrtc_handle_signal(json{{"id", id}, {"kind", "open"}, {"payload", {
            {"role", "screen"}, {"scopes", {"screen.view"}}, {"authorization_revision", 5}, {"ice", json::array()}
        }}}.dump().c_str());
        assert(!g_authorizations.count(id));
        // Retry tick while still pending: retries controllerEnd, still emits nothing.
        authorization_tick(authorization_now());
        assert(controllerEnds == endsBefore + 2 && signalsFor(id).empty() && g_closePending.count(id));
        // Cleanup confirms: emits unsolicited `close` once, forgets principal, keeps route.
        controllerDrained = true;
        authorization_tick(authorization_now());
        assert(controllerEnds == endsBefore + 3);
        assert(signalsFor(id) == std::vector<std::string>({"close"}));
        assert(!g_controllerOperationsRetiring.count(id) && !g_closePending.count(id) && principalOf(id).empty());
        assert(g_session_send.count(id));
        // Relay answers with its own `close`; device replies `closed` and unroutes.
        rctl_webrtc_handle_signal(json{{"id", id}, {"kind", "close"}}.dump().c_str());
        assert(signalsFor(id) == std::vector<std::string>({"close", "closed"}));
        rctl_webrtc_unroute_session(id);
        assert(!g_session_send.count(id));
    }

    // 2. Controller expiry (unconfirmed) followed by relay `close` BEFORE
    // cleanup finishes: device answers `close` (unconfirmed), moves to
    // g_closedOwed, keeps route across unroute, then sends explicit `closed`.
    {
        controllerDrained = false;
        const char *id = "uns-ctl-relay-close";
        auto session = openRecorded(id, &relayA, false);
        { std::lock_guard<std::mutex> lk(g_mtx); session->lease->expiresAt = authorization_now() - 1; }
        authorization_tick(authorization_now());
        assert(signalsFor(id).empty() && g_closePending.count(id) && g_controllerOperationsRetiring.count(id));
        rctl_webrtc_handle_signal(json{{"id", id}, {"kind", "close"}}.dump().c_str());
        assert(signalsFor(id) == std::vector<std::string>({"close"}));
        assert(!g_closePending.count(id) && g_closedOwed.count(id));
        rctl_webrtc_unroute_session(id);
        assert(g_session_send.count(id) && g_unrouteAfterClosed.count(id));
        controllerDrained = true;
        authorization_tick(authorization_now());
        assert(signalsFor(id) == std::vector<std::string>({"close", "closed"}));
        assert(!g_closedOwed.count(id) && !g_closePending.count(id) && !g_session_send.count(id));
    }

    // 3. Controller terminal PeerConnection state with pending ops cleanup:
    // unsolicited `close` waits for controllerEnd confirmation.
    {
        controllerDrained = false;
        const char *id = "uns-ctl-pc-closed";
        auto session = openRecorded(id, &relayA, false);
        session->pc->close();
        for (int i = 0; i < 100; ++i) {
            { std::lock_guard<std::mutex> lk(g_mtx); if (session->lease->retired) break; }
            std::this_thread::sleep_for(std::chrono::milliseconds(10));
        }
        { std::lock_guard<std::mutex> lk(g_mtx); assert(session->lease->retired); }
        authorization_tick(authorization_now());
        assert(!g_sessions.count(id) && signalsFor(id).empty() && g_closePending.count(id));
        controllerDrained = true;
        authorization_tick(authorization_now());
        assert(signalsFor(id) == std::vector<std::string>({"close"}) && !g_closePending.count(id));
        rctl_webrtc_unroute_session(id);
    }

    // 4. Interactive guest expiry: unsolicited `close` waits for BOTH
    // guestOperations cleanup AND guest_input_fence() confirmation.
    endConfirmed = true;   // allow preflight on open
    operationsConfirmed = true;
    rctl_webrtc_set_guest_input_cb(nullptr, guestEnd);
    rctl_webrtc_set_guest_operations(nullptr, operationsEnd, nullptr);
    {
        const char *id = "uns-guest-expire-fence";
        auto session = openInteractiveGuest(id, &relayA, {"screen.view", "input.keyboard", "files.list"});
        operationsConfirmed = false;
        endConfirmed = false;
        { std::lock_guard<std::mutex> lk(g_mtx); session->lease->expiresAt = authorization_now() - 1; }
        authorization_tick(authorization_now());
        assert(!g_sessions.count(id) && session->pc->state() == rtc::PeerConnection::State::Closed);
        assert(g_guestOperationsRetiring.count(id) && g_guestRetiring.count(id) && g_closePending.count(id));
        assert(signalsFor(id).empty());
        // Operations finish, but guest_input_fence still fails: MUST still withhold `close`.
        operationsConfirmed = true;
        authorization_tick(authorization_now());
        assert(!g_guestOperationsRetiring.count(id) && g_guestRetiring.count(id) && g_closePending.count(id));
        assert(signalsFor(id).empty());
        // SpringBoard input fence confirms: now unsolicited `close` goes out once.
        endConfirmed = true;
        authorization_tick(authorization_now());
        assert(!g_guestRetiring.count(id) && !g_closePending.count(id));
        assert(signalsFor(id) == std::vector<std::string>({"close"}));
        rctl_webrtc_handle_signal(json{{"id", id}, {"kind", "close"}}.dump().c_str());
        assert(signalsFor(id) == std::vector<std::string>({"close", "closed"}));
        rctl_webrtc_unroute_session(id);
    }

    // 5. Two interactive guests both waiting on guest_input_fence(): a single
    // successful fence clears g_guestRetiring for both, and BOTH emit `close`.
    {
        endConfirmed = true;
        operationsConfirmed = true;
        auto g1 = openInteractiveGuest("uns-batch-a", &relayA, {"screen.view", "input.touch"});
        auto g2 = openInteractiveGuest("uns-batch-b", &relayA, {"screen.view", "input.keyboard"});
        endConfirmed = false;
        {
            std::lock_guard<std::mutex> lk(g_mtx);
            g1->lease->expiresAt = g2->lease->expiresAt = authorization_now() - 1;
        }
        authorization_tick(authorization_now());
        assert(signalsFor("uns-batch-a").empty() && signalsFor("uns-batch-b").empty());
        assert(g_guestRetiring.count("uns-batch-a") && g_guestRetiring.count("uns-batch-b"));
        assert(g_closePending.count("uns-batch-a") && g_closePending.count("uns-batch-b"));
        endConfirmed = true;
        authorization_tick(authorization_now());
        assert(signalsFor("uns-batch-a") == std::vector<std::string>({"close"}));
        assert(signalsFor("uns-batch-b") == std::vector<std::string>({"close"}));
        assert(g_guestRetiring.empty() && g_closePending.empty());
        rctl_webrtc_unroute_session("uns-batch-a");
        rctl_webrtc_unroute_session("uns-batch-b");
    }

    // 6. rctl_webrtc_guest_input_unavailable() (SpringBoard disconnect):
    //   - interactive guest withholds unsolicited `close` (input fence unconfirmed)
    //   - guest with pending operations withholds unsolicited `close`
    //   - view-only guest with confirmed cleanup emits unsolicited `close`
    //   - live controller on the same relay and live LAN peer stay alive
    {
        endConfirmed = true;
        pendingGuestOpsIds.clear();
        rctl_webrtc_set_guest_operations(nullptr, selectiveGuestOpsEnd, nullptr);
        auto interactive = openInteractiveGuest("uns-sb-interactive", &relayA, {"screen.view", "input.touch"});
        auto opsPending = openInteractiveGuest("uns-sb-ops", &relayA, {"screen.view", "files.list"});
        auto viewOnly = openInteractiveGuest("uns-sb-view", &relayA, {"screen.view"});
        auto ctlLive = openRecorded("uns-sb-ctl", &relayA, false);
        auto lanLive = add("uns-sb-lan", &local);
        pendingGuestOpsIds.insert("uns-sb-ops");
        endConfirmed = false;

        rctl_webrtc_guest_input_unavailable();

        assert(!g_sessions.count("uns-sb-interactive") && interactive->pc->state() == rtc::PeerConnection::State::Closed);
        assert(!g_sessions.count("uns-sb-ops") && opsPending->pc->state() == rtc::PeerConnection::State::Closed);
        assert(!g_sessions.count("uns-sb-view") && viewOnly->pc->state() == rtc::PeerConnection::State::Closed);
        // Unconfirmed guests MUST NOT send unsolicited `close`.
        assert(signalsFor("uns-sb-interactive").empty() && g_guestRetiring.count("uns-sb-interactive") && g_closePending.count("uns-sb-interactive"));
        assert(signalsFor("uns-sb-ops").empty() && g_guestOperationsRetiring.count("uns-sb-ops") && g_closePending.count("uns-sb-ops"));
        // Confirmed view-only guest DOES send unsolicited `close`.
        assert(signalsFor("uns-sb-view") == std::vector<std::string>({"close"}) && !g_closePending.count("uns-sb-view"));
        // Other peers survive untouched.
        assert(g_sessions.count("uns-sb-ctl") && ctlLive->pc->state() != rtc::PeerConnection::State::Closed);
        assert(g_sessions.count("uns-sb-lan") && lanLive->state() != rtc::PeerConnection::State::Closed);

        // Relay sends `close` for the interactive guest while SB is still down:
        // device answers `close` (unconfirmed -> relay drops guest transport)
        // and keeps route for the later explicit `closed` ACK.
        rctl_webrtc_handle_signal(json{{"id", "uns-sb-interactive"}, {"kind", "close"}}.dump().c_str());
        assert(signalsFor("uns-sb-interactive") == std::vector<std::string>({"close"}));
        assert(!g_closePending.count("uns-sb-interactive") && g_closedOwed.count("uns-sb-interactive"));
        rctl_webrtc_unroute_session("uns-sb-interactive");
        assert(g_session_send.count("uns-sb-interactive"));

        // SpringBoard reconnects and operations drain:
        // interactive gets explicit `closed` ACK; ops-pending gets unsolicited `close`.
        endConfirmed = true;
        pendingGuestOpsIds.clear();
        authorization_tick(authorization_now());
        assert(signalsFor("uns-sb-interactive") == std::vector<std::string>({"close", "closed"}));
        assert(!g_session_send.count("uns-sb-interactive") && !g_closedOwed.count("uns-sb-interactive"));
        assert(signalsFor("uns-sb-ops") == std::vector<std::string>({"close"}));
        assert(!g_closePending.count("uns-sb-ops") && g_session_send.count("uns-sb-ops"));
        assert(g_sessions.count("uns-sb-ctl") && g_sessions.count("uns-sb-lan"));

        rctl_webrtc_close_owner(&relayA);
        rctl_webrtc_close_owner(&local);
    }

    // 7. Transport loss (rctl_webrtc_close_owner) while unsolicited `close` is
    // pending drops the route and g_closePending, preserves other relays and
    // LAN, and still finishes local device cleanup silently.
    {
        controllerDrained = false;
        auto dying = openRecorded("uns-loss-a", &relayA, false);
        auto survivingRelay = openRecorded("uns-loss-b", &relayB, false);
        auto survivingLan = add("uns-loss-lan", &local);
        { std::lock_guard<std::mutex> lk(g_mtx); dying->lease->expiresAt = authorization_now() - 1; }
        authorization_tick(authorization_now());
        assert(signalsFor("uns-loss-a").empty() && g_controllerOperationsRetiring.count("uns-loss-a") && g_closePending.count("uns-loss-a"));

        rctl_webrtc_close_owner(&relayA);
        assert(!g_session_send.count("uns-loss-a") && !g_closePending.count("uns-loss-a") && !g_closedOwed.count("uns-loss-a"));
        assert(g_controllerOperationsRetiring.count("uns-loss-a"));   // local cleanup still pending
        assert(g_sessions.count("uns-loss-b") && survivingRelay->pc->state() != rtc::PeerConnection::State::Closed);
        assert(g_sessions.count("uns-loss-lan") && survivingLan->state() != rtc::PeerConnection::State::Closed);

        controllerDrained = true;
        authorization_tick(authorization_now());
        assert(!g_controllerOperationsRetiring.count("uns-loss-a"));
        assert(signalsFor("uns-loss-a").empty());                     // nothing emitted after transport loss
        assert(g_sessions.count("uns-loss-b") && g_sessions.count("uns-loss-lan"));
        rctl_webrtc_close_owner(&relayB);
        rctl_webrtc_close_owner(&local);
    }

    // 8. Preflight setup failure in authorization_renew emits one clean `close`
    // (no bogus `closed`) and unroutes.
    {
        endConfirmed = false;
        const char *id = "uns-preflight-fail";
        rctl_webrtc_route_relay_session(id, recordSignal, &relayA);
        rctl_webrtc_handle_signal(json{{"id", id}, {"kind", "open"}, {"payload", {
            {"access_mode", "guest-v1"}, {"allow_direct", true}, {"role", "screen"},
            {"authorization_revision", 1}, {"permissions", {"screen.view", "input.keyboard"}}, {"ice", json::array()}
        }}}.dump().c_str());
        rctl_webrtc_handle_signal(json{{"id", id}, {"kind", "authorization_renew"}, {"payload", {
            {"nonce", getChallengeNonce()}, {"authorization_revision", 1}, {"remaining_ms", 20000}
        }}}.dump().c_str());
        assert(!g_sessions.count(id) && !g_authorizations.count(id) && !g_session_send.count(id));
        assert(signalsFor(id) == std::vector<std::string>({"close"}));
    }

    rctl_webrtc_set_guest_input_cb(nullptr, nullptr);
    rctl_webrtc_set_guest_operations(nullptr, nullptr, nullptr);
    rctl_webrtc_set_controller_operations(nullptr, nullptr);
    fencedEnds = 0;
    endConfirmed = true;
    operationsConfirmed = false;
    controllerDrained = true;
    assert(g_sessions.empty() && g_authorizations.empty() && g_guestRetiring.empty() &&
           g_guestOperationsRetiring.empty() && g_controllerOperationsRetiring.empty() &&
           g_closedOwed.empty() && g_closePending.empty() && g_unrouteAfterClosed.empty() && g_session_send.empty());
    puts("unsolicited close waits for confirmed operations and guest-input cleanup; explicit closed ack, retries, other peers and transport loss passed");
}

static void testControllerHeldInputReleasedOnDisconnect() {
    static std::mutex inputMutex;
    static std::vector<std::tuple<int, int, double, double>> touches;
    static std::vector<std::tuple<int, int, int>> keys;
    {
        std::lock_guard<std::mutex> lock(inputMutex);
        touches.clear();
        keys.clear();
    }
    static std::atomic<bool> deliverToSpringBoard{true};
    static std::atomic<int> rejectedTouches{0};
    static std::atomic<int> rejectedKeys{0};
    deliverToSpringBoard.store(true);
    rejectedTouches.store(0);
    rejectedKeys.store(0);
    rctl_webrtc_set_input_cb(
        [](int phase, int finger, double x, double y) -> bool {
            if (!deliverToSpringBoard.load()) { rejectedTouches.fetch_add(1); return false; }
            std::lock_guard<std::mutex> lock(inputMutex);
            touches.emplace_back(phase, finger, x, y);
            return true;
        },
        [](int page, int usage, int down) -> bool {
            if (!deliverToSpringBoard.load()) { rejectedKeys.fetch_add(1); return false; }
            std::lock_guard<std::mutex> lock(inputMutex);
            keys.emplace_back(page, usage, down);
            return true;
        });

    int relay = 0;
    LoopbackController peer;
    loopback = &peer;
    peer.id = "ctl-held-input";
    peer.pc = std::make_shared<rtc::PeerConnection>(rtc::Configuration());
    peer.attachAnswerSignaling();
    peer.pc->onDataChannel([&](std::shared_ptr<rtc::DataChannel> channel) {
        const auto label = channel->label();
        channel->onOpen([&, label] { std::lock_guard<std::mutex> lock(peer.mutex); peer.open.insert(label); peer.changed.notify_all(); });
        std::lock_guard<std::mutex> lock(peer.mutex);
        peer.channels[label] = channel;
        if (channel->isOpen()) peer.open.insert(label);
        peer.changed.notify_all();
    });

    rctl_webrtc_route_relay_session(peer.id.c_str(), loopbackSignal, &relay);
    // Malformed non-boolean "opened" field in payload must not throw during authorization_renew.
    rctl_webrtc_handle_signal(R"({"id":"ctl-held-input","kind":"open","payload":{"role":"screen","scopes":["screen.view","device.control"],"authorization_revision":1,"ice":[],"opened":"not-a-bool"}})");
    assert(waitLoopback([&] { return !peer.nonce.empty(); }));
    rctl_webrtc_handle_signal(json{{"id", peer.id}, {"kind", "authorization_renew"}, {"payload", {{"nonce", peer.nonce}, {"authorization_revision", 1}}}}.dump().c_str());
    assert(waitLoopback([&] { return peer.open.count("control") != 0; }, 20));

    // Send real control messages: move-without-down (phase 1), standard HID key,
    // arbitrary releasable HID page (0x01, 0x81), non-releasable 0xF0 action,
    // and out-of-range finger 11 (must be rejected before forwarding).
    {
        std::shared_ptr<rtc::DataChannel> control;
        { std::lock_guard<std::mutex> lock(peer.mutex); control = peer.channels["control"]; }
        control->send(std::string(R"({"t":"t","p":0,"i":11,"x":0.5,"y":0.5})"));
        control->send(std::string(R"({"t":"t","p":1,"i":2,"x":0.25,"y":0.75})"));
        control->send(std::string(R"({"t":"k","pg":7,"u":4,"d":1})"));
        control->send(std::string(R"({"t":"k","pg":1,"u":129,"d":1})"));
        control->send(std::string(R"({"t":"k","pg":240,"u":1,"d":1})"));
    }
    for (int i = 0; i < 500; ++i) {
        {
            std::lock_guard<std::mutex> lock(inputMutex);
            if (touches.size() >= 1 && keys.size() >= 3) break;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    {
        std::lock_guard<std::mutex> lk(g_mtx);
        assert(g_ownerContacts.count(2) == 1 && g_ownerContacts.size() == 1);
        assert(g_ownerKeys.count({7, 4}) == 1 && g_ownerKeys.count({1, 0x81}) == 1 && g_ownerKeys.size() == 2);
    }

    // 1) Closing ONLY the `control` DataChannel while keeping the PeerConnection
    // open must release all held touches & keys automatically via the deferred
    // worker (without any manual authorization_tick() or relay watchdog setup).
    {
        std::shared_ptr<rtc::DataChannel> control;
        { std::lock_guard<std::mutex> lock(peer.mutex); control = peer.channels["control"]; }
        control->close();
    }
    for (int i = 0; i < 500; ++i) {
        bool released = false;
        {
            std::lock_guard<std::mutex> lock(inputMutex);
            bool sawTouch = false, sawK7 = false, sawK1 = false;
            for (const auto &t : touches) if (std::get<0>(t) == 2 && std::get<1>(t) == 2) sawTouch = true;
            for (const auto &k : keys) {
                if (std::get<0>(k) == 7 && std::get<1>(k) == 4 && std::get<2>(k) == 0) sawK7 = true;
                if (std::get<0>(k) == 1 && std::get<1>(k) == 0x81 && std::get<2>(k) == 0) sawK1 = true;
            }
            released = sawTouch && sawK7 && sawK1;
        }
        if (released) {
            std::lock_guard<std::mutex> lk(g_mtx);
            if (g_ownerContacts.empty() && g_ownerKeys.empty()) break;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    {
        std::lock_guard<std::mutex> lk(g_mtx);
        assert(g_sessions.count(peer.id) == 1);
        assert(g_ownerContacts.empty() && g_ownerKeys.empty());
    }
    {
        std::lock_guard<std::mutex> lock(inputMutex);
        bool sawTouchRelease = false, sawKey7Release = false, sawKey1Release = false;
        for (const auto &t : touches) {
            assert(std::get<1>(t) != 11); // rejected before forwarding
            if (std::get<0>(t) == 2 && std::get<1>(t) == 2) sawTouchRelease = true;
        }
        for (const auto &k : keys) {
            if (std::get<0>(k) == 7 && std::get<1>(k) == 4 && std::get<2>(k) == 0) sawKey7Release = true;
            if (std::get<0>(k) == 1 && std::get<1>(k) == 0x81 && std::get<2>(k) == 0) sawKey1Release = true;
            assert(!(std::get<0>(k) == 0xF0 && std::get<2>(k) == 0));
        }
        assert(sawTouchRelease && sawKey7Release && sawKey1Release);
    }

    rctl_webrtc_handle_signal(json{{"id", peer.id}, {"kind", "close"}}.dump().c_str());
    rctl_webrtc_unroute_session(peer.id.c_str());
    peer.pc->close();
    loopback = nullptr;
    assert(g_sessions.empty() && g_ownerContacts.empty() && g_ownerKeys.empty());

    // 2) LAN-only session (no relay, no rctl_webrtc_set_sender): closing only
    // `control` while PeerConnection stays open also releases automatically.
    {
        std::lock_guard<std::mutex> lock(inputMutex);
        touches.clear();
        keys.clear();
    }
    int lanOwner = 0;
    LoopbackController lanPeer;
    loopback = &lanPeer;
    lanPeer.id = "lan-held-input";
    lanPeer.pc = std::make_shared<rtc::PeerConnection>(rtc::Configuration());
    lanPeer.attachAnswerSignaling();
    lanPeer.pc->onDataChannel([&](std::shared_ptr<rtc::DataChannel> channel) {
        const auto label = channel->label();
        channel->onOpen([&, label] { std::lock_guard<std::mutex> lock(lanPeer.mutex); lanPeer.open.insert(label); lanPeer.changed.notify_all(); });
        std::lock_guard<std::mutex> lock(lanPeer.mutex);
        lanPeer.channels[label] = channel;
        if (channel->isOpen()) lanPeer.open.insert(label);
        lanPeer.changed.notify_all();
    });
    rctl_webrtc_route_session(lanPeer.id.c_str(), loopbackSignal, &lanOwner);
    rctl_webrtc_handle_signal(R"({"id":"lan-held-input","kind":"open","payload":[]})");
    assert(waitLoopback([&] { return lanPeer.open.count("control") != 0; }, 20));
    {
        std::shared_ptr<rtc::DataChannel> control;
        { std::lock_guard<std::mutex> lock(lanPeer.mutex); control = lanPeer.channels["control"]; }
        control->send(std::string(R"({"t":"t","p":0,"i":3,"x":0.3,"y":0.6})"));
        control->send(std::string(R"({"t":"k","pg":7,"u":5,"d":1})"));
    }
    for (int i = 0; i < 500; ++i) {
        {
            std::lock_guard<std::mutex> lock(inputMutex);
            if (touches.size() >= 1 && keys.size() >= 1) break;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    {
        std::shared_ptr<rtc::DataChannel> control;
        { std::lock_guard<std::mutex> lock(lanPeer.mutex); control = lanPeer.channels["control"]; }
        control->close();
    }
    for (int i = 0; i < 500; ++i) {
        bool released = false;
        {
            std::lock_guard<std::mutex> lock(inputMutex);
            bool sawTouch = false, sawKey = false;
            for (const auto &t : touches) if (std::get<0>(t) == 2 && std::get<1>(t) == 3) sawTouch = true;
            for (const auto &k : keys) if (std::get<0>(k) == 7 && std::get<1>(k) == 5 && std::get<2>(k) == 0) sawKey = true;
            released = sawTouch && sawKey;
        }
        if (released) {
            std::lock_guard<std::mutex> lk(g_mtx);
            if (g_ownerContacts.empty() && g_ownerKeys.empty()) break;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    {
        std::lock_guard<std::mutex> lk(g_mtx);
        assert(g_sessions.count(lanPeer.id) == 1);
        assert(g_ownerContacts.empty() && g_ownerKeys.empty());
    }
    {
        std::lock_guard<std::mutex> lock(inputMutex);
        bool sawTouchRelease = false, sawKeyRelease = false;
        for (const auto &t : touches) {
            if (std::get<0>(t) == 2 && std::get<1>(t) == 3) sawTouchRelease = true;
        }
        for (const auto &k : keys) {
            if (std::get<0>(k) == 7 && std::get<1>(k) == 5 && std::get<2>(k) == 0) sawKeyRelease = true;
        }
        assert(sawTouchRelease && sawKeyRelease);
    }
    rctl_webrtc_handle_signal(json{{"id", lanPeer.id}, {"kind", "close"}}.dump().c_str());
    rctl_webrtc_unroute_session(lanPeer.id.c_str());
    lanPeer.pc->close();
    loopback = nullptr;
    assert(g_sessions.empty() && g_ownerContacts.empty() && g_ownerKeys.empty());

    // 3) Full session teardown while `control` is still open also releases held input.
    {
        std::lock_guard<std::mutex> lock(inputMutex);
        touches.clear();
        keys.clear();
    }
    LoopbackController peer2;
    loopback = &peer2;
    peer2.id = "ctl-held-input-teardown";
    peer2.pc = std::make_shared<rtc::PeerConnection>(rtc::Configuration());
    peer2.attachAnswerSignaling();
    peer2.pc->onDataChannel([&](std::shared_ptr<rtc::DataChannel> channel) {
        const auto label = channel->label();
        channel->onOpen([&, label] { std::lock_guard<std::mutex> lock(peer2.mutex); peer2.open.insert(label); peer2.changed.notify_all(); });
        std::lock_guard<std::mutex> lock(peer2.mutex);
        peer2.channels[label] = channel;
        if (channel->isOpen()) peer2.open.insert(label);
        peer2.changed.notify_all();
    });
    rctl_webrtc_route_relay_session(peer2.id.c_str(), loopbackSignal, &relay);
    rctl_webrtc_handle_signal(R"({"id":"ctl-held-input-teardown","kind":"open","payload":{"role":"screen","scopes":["screen.view","device.control"],"authorization_revision":1,"ice":[]}})");
    assert(waitLoopback([&] { return !peer2.nonce.empty(); }));
    rctl_webrtc_handle_signal(json{{"id", peer2.id}, {"kind", "authorization_renew"}, {"payload", {{"nonce", peer2.nonce}, {"authorization_revision", 1}}}}.dump().c_str());
    assert(waitLoopback([&] { return peer2.open.count("control") != 0; }, 20));
    {
        std::shared_ptr<rtc::DataChannel> control;
        { std::lock_guard<std::mutex> lock(peer2.mutex); control = peer2.channels["control"]; }
        control->send(std::string(R"({"t":"t","p":0,"i":4,"x":0.1,"y":0.9})"));
        control->send(std::string(R"({"t":"k","pg":7,"u":6,"d":1})"));
    }
    for (int i = 0; i < 500; ++i) {
        {
            std::lock_guard<std::mutex> lock(inputMutex);
            if (touches.size() >= 1 && keys.size() >= 1) break;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    rctl_webrtc_handle_signal(json{{"id", peer2.id}, {"kind", "close"}}.dump().c_str());
    rctl_webrtc_unroute_session(peer2.id.c_str());
    peer2.pc->close();
    loopback = nullptr;
    assert(g_sessions.empty() && g_ownerContacts.empty() && g_ownerKeys.empty());
    {
        std::lock_guard<std::mutex> lock(inputMutex);
        bool sawTouchRelease = false, sawKeyRelease = false;
        for (const auto &t : touches) {
            if (std::get<0>(t) == 2 && std::get<1>(t) == 4) sawTouchRelease = true;
        }
        for (const auto &k : keys) {
            if (std::get<0>(k) == 7 && std::get<1>(k) == 6 && std::get<2>(k) == 0) sawKeyRelease = true;
        }
        assert(sawTouchRelease && sawKeyRelease);
    }

    // 4) Explicit `up` from WebRTC or HTTP while the other still holds the same
    // finger/key must not cancel the active hold; failed HTTP emits are never
    // tracked; SpringBoard IPC loss clears external holds too.
    {
        std::lock_guard<std::mutex> lock(inputMutex);
        touches.clear();
        keys.clear();
    }
    LoopbackController peer3;
    loopback = &peer3;
    peer3.id = "ctl-http-shared-hold";
    peer3.pc = std::make_shared<rtc::PeerConnection>(rtc::Configuration());
    peer3.attachAnswerSignaling();
    peer3.pc->onDataChannel([&](std::shared_ptr<rtc::DataChannel> channel) {
        const auto label = channel->label();
        channel->onOpen([&, label] { std::lock_guard<std::mutex> lock(peer3.mutex); peer3.open.insert(label); peer3.changed.notify_all(); });
        std::lock_guard<std::mutex> lock(peer3.mutex);
        peer3.channels[label] = channel;
        if (channel->isOpen()) peer3.open.insert(label);
        peer3.changed.notify_all();
    });
    rctl_webrtc_route_relay_session(peer3.id.c_str(), loopbackSignal, &relay);
    rctl_webrtc_handle_signal(R"({"id":"ctl-http-shared-hold","kind":"open","payload":{"role":"screen","scopes":["screen.view","device.control"],"authorization_revision":1,"ice":[]}})");
    assert(waitLoopback([&] { return !peer3.nonce.empty(); }));
    rctl_webrtc_handle_signal(json{{"id", peer3.id}, {"kind", "authorization_renew"}, {"payload", {{"nonce", peer3.nonce}, {"authorization_revision", 1}}}}.dump().c_str());
    assert(waitLoopback([&] { return peer3.open.count("control") != 0; }, 20));
    {
        std::shared_ptr<rtc::DataChannel> control;
        { std::lock_guard<std::mutex> lock(peer3.mutex); control = peer3.channels["control"]; }
        control->send(std::string(R"({"t":"t","p":0,"i":5,"x":0.2,"y":0.2})"));
        control->send(std::string(R"({"t":"k","pg":7,"u":8,"d":1})"));
    }
    for (int i = 0; i < 500; ++i) {
        {
            std::lock_guard<std::mutex> lock(inputMutex);
            if (touches.size() >= 1 && keys.size() >= 1) break;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    // Failed HTTP emit (SpringBoard unavailable) must not record external holds.
    auto failTouch = [](void *, int, int, double, double) -> bool { return false; };
    auto failKey = [](void *, int, int, int) -> bool { return false; };
    rctl_webrtc_owner_input_emit_touch(0, 6, 0.5, 0.5, failTouch, nullptr);
    rctl_webrtc_owner_input_emit_key(7, 9, 1, failKey, nullptr);
    {
        std::lock_guard<std::mutex> lk(g_mtx);
        assert(!g_externalOwnerContacts.count(6) && !g_externalOwnerKeys.count({7, 9}));
    }

    // Active HTTP hold on finger 5 and key (7, 8); explicit WebRTC `up` and
    // tap (`d=2`) must be suppressed while held.
    int httpUpCalls = 0;
    int httpTapCalls = 0;
    auto countHttpTouch = [](void *ctx, int phase, int, double, double) -> bool {
        if (phase == 2) ++*static_cast<int *>(ctx);
        return true;
    };
    struct HttpKeyCounters { int ups = 0; int taps = 0; };
    HttpKeyCounters httpKeyCounters;
    auto countHttpKey = [](void *ctx, int, int, int down) -> bool {
        auto *c = static_cast<HttpKeyCounters *>(ctx);
        if (down == 0) ++c->ups;
        if (down == 2) ++c->taps;
        return true;
    };
    rctl_webrtc_owner_input_emit_touch(0, 5, 0.5, 0.5, countHttpTouch, &httpUpCalls);
    rctl_webrtc_owner_input_emit_key(7, 8, 1, countHttpKey, &httpKeyCounters);
    // Explicit HTTP `up` and `d=2` while WebRTC still holds finger 5 / key (7, 8) must be suppressed.
    rctl_webrtc_owner_input_emit_touch(2, 5, 0.5, 0.5, countHttpTouch, &httpUpCalls);
    rctl_webrtc_owner_input_emit_key(7, 8, 0, countHttpKey, &httpKeyCounters);
    rctl_webrtc_owner_input_emit_key(7, 8, 2, countHttpKey, &httpKeyCounters);
    assert(httpUpCalls == 0 && httpKeyCounters.ups == 0 && httpKeyCounters.taps == 0);
    // Re-acquire HTTP hold, send WebRTC `d=2` (suppressed while held) + explicit WebRTC `up` (suppressed while HTTP holds).
    rctl_webrtc_owner_input_emit_touch(0, 5, 0.5, 0.5, countHttpTouch, &httpUpCalls);
    rctl_webrtc_owner_input_emit_key(7, 8, 1, countHttpKey, &httpKeyCounters);
    {
        std::shared_ptr<rtc::DataChannel> control;
        { std::lock_guard<std::mutex> lock(peer3.mutex); control = peer3.channels["control"]; }
        control->send(std::string(R"({"t":"k","pg":7,"u":8,"d":2})"));
        control->send(std::string(R"({"t":"t","p":2,"i":5,"x":0.2,"y":0.2})"));
        control->send(std::string(R"({"t":"k","pg":7,"u":8,"d":0})"));
    }
    for (int i = 0; i < 500; ++i) {
        {
            std::lock_guard<std::mutex> lk(g_mtx);
            auto it = g_sessions.find(peer3.id);
            if (it != g_sessions.end() && it->second->ownerContacts.empty() && it->second->ownerKeys.empty()) break;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    // SpringBoard IPC disconnect clears external holds AND while SpringBoard
    // is unavailable, new WebRTC downs must NOT be recorded as held.
    rctl_webrtc_guest_input_unavailable();
    {
        std::lock_guard<std::mutex> lk(g_mtx);
        assert(g_externalOwnerContacts.empty() && g_externalOwnerKeys.empty());
        assert(g_ownerContacts.empty() && g_ownerKeys.empty());
    }
    deliverToSpringBoard.store(false);
    rejectedTouches.store(0);
    rejectedKeys.store(0);
    {
        std::shared_ptr<rtc::DataChannel> control;
        { std::lock_guard<std::mutex> lock(peer3.mutex); control = peer3.channels["control"]; }
        control->send(std::string(R"({"t":"t","p":0,"i":7,"x":0.2,"y":0.2})"));
        control->send(std::string(R"({"t":"k","pg":7,"u":10,"d":1})"));
    }
    for (int i = 0; i < 500; ++i) {
        if (rejectedTouches.load() >= 1 && rejectedKeys.load() >= 1) break;
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    assert(rejectedTouches.load() >= 1 && rejectedKeys.load() >= 1);
    {
        // Acquire g_ownerInputEmitMtx so both callbacks have exited their critical sections.
        std::lock_guard<std::mutex> emitLk(g_ownerInputEmitMtx);
        std::lock_guard<std::mutex> lk(g_mtx);
        auto it = g_sessions.find(peer3.id);
        assert(it != g_sessions.end() && it->second->ownerContacts.empty() && it->second->ownerKeys.empty());
        assert(g_ownerContacts.empty() && g_ownerKeys.empty());
    }
    deliverToSpringBoard.store(true);
    rctl_webrtc_handle_signal(json{{"id", peer3.id}, {"kind", "close"}}.dump().c_str());
    rctl_webrtc_unroute_session(peer3.id.c_str());
    peer3.pc->close();
    loopback = nullptr;
    {
        std::lock_guard<std::mutex> lock(inputMutex);
        for (const auto &t : touches) assert(!(std::get<0>(t) == 2 && std::get<1>(t) == 5));
        for (const auto &k : keys) {
            assert(!(std::get<0>(k) == 7 && std::get<1>(k) == 8 && (std::get<2>(k) == 0 || std::get<2>(k) == 2)));
        }
    }
    // Once no one holds (7, 8), HTTP `d=2` delivers normally.
    rctl_webrtc_owner_input_emit_key(7, 8, 2, countHttpKey, &httpKeyCounters);
    assert(httpKeyCounters.taps == 1);
    (void)httpTapCalls;
    assert(g_sessions.empty());

    rctl_webrtc_set_input_cb(nullptr, nullptr);
    puts("native controller held touches (incl. move-without-down) and arbitrary HID keys released on control close and teardown");
}

int main() {
    testControllerOperations();
    testControllerChannels();
    testControllerChannelOnErrorCoverage();
    testClosedAfterTeardown();
    testCloseRacingTeardown();
    testRouteKeptUntilClosed();
    testUnsolicitedCloseWaitsForConfirmedCleanup();
    testControllerHeldInputReleasedOnDisconnect();
    testCameraOperationsLoopback();
    testNoOperationsBeforeDispatcher();
    testExpiryClaimsBothSessions();
    testGuestLossClaimsAllSessions();
    testLocalSignalingIsLanOnly();
    testPrincipalsPerRelay();
    testGuestOperationsRetirement();
    testOwnerOverridePreemptsWithoutClosingGuest();
    testVideoPacketBudget();
    testLeaseClock();
    testGuestPolicyAndRetirement();
    testControllerPrincipals();
    int relayA, relayB, local;
    auto a = add("a:screen", &relayA);
    auto camera = add("a:camera", &relayA);
    auto b = add("b:screen", &relayB);
    auto lan = add("local", &local);
    rctl_webrtc_route_relay_session("leased", captureChallenge, &relayA);
    rctl_webrtc_handle_signal(R"({"id":"leased","kind":"open","payload":{"role":"screen","scopes":["screen.view"],"authorization_revision":3,"ice":[]}})");
    assert(!g_sessions.count("leased") && g_authorizations.count("leased"));
    assert(getChallengeNonce().size() == 64);
    auto reply = json{{"id","leased"},{"kind","authorization_renew"},{"payload",{{"nonce",getChallengeNonce()},{"authorization_revision",3}}}}.dump();
    rctl_webrtc_handle_signal(reply.c_str());
    assert(g_sessions.count("leased"));
    auto leasedPC = g_sessions.at("leased")->pc;
    auto lease = g_authorizations.at("leased").lease;
    double expiry = lease->expiresAt;
    rctl_webrtc_handle_signal(reply.c_str());
    assert(lease->expiresAt == expiry);
    authorization_tick(expiry);
    assert(leasedPC->state() == rtc::PeerConnection::State::Closed);
    assert(!g_sessions.count("leased") && !g_authorizations.count("leased"));
    rctl_webrtc_handle_signal(reply.c_str());
    assert(!g_sessions.count("leased"));
    assert(!authorized(lease));
    // Unconfirmed opens disappear with their owning transport too.
    rctl_webrtc_route_relay_session("pending", captureChallenge, &relayA);
    rctl_webrtc_handle_signal(R"({"id":"pending","kind":"open","payload":{"role":"camera","scopes":["camera"],"authorization_revision":3}})");
    assert(g_authorizations.count("pending") && !g_sessions.count("pending"));
    rctl_webrtc_route_relay_session("a:incomplete", discard, &relayA);
    rctl_webrtc_close_owner(nullptr);
    assert(g_sessions.size() == 4);
    rctl_webrtc_close_owner(&relayA);
    assert(g_authorizations.empty());
    assert(a->state() == rtc::PeerConnection::State::Closed);
    assert(camera->state() == rtc::PeerConnection::State::Closed);
    assert(b->state() != rtc::PeerConnection::State::Closed);
    assert(lan->state() != rtc::PeerConnection::State::Closed);
    assert(g_sessions.size() == 2 && g_session_send.size() == 2);
    rctl_webrtc_close_owner(&relayA); // repeated disconnect is harmless
    assert(g_sessions.size() == 2);
    rctl_webrtc_close_owner(&relayB);
    rctl_webrtc_close_owner(&local);
    assert(g_sessions.empty() && g_session_send.empty());
    puts("WebRTC authorization lease, delayed/replayed replies and owner teardown passed (LAN and other relay preserved)");
    testRejectedSetupSignalsNothing();
    testEverySessionTypeOffersOnceAfterPublication();
    testControllerOfferIgnored();
    assert(g_sessions.empty() && g_session_send.empty());
}
