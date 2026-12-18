// Exercise the production registry and teardown against real libdatachannel.
// No capture/input callbacks are installed; no device or relay is contacted.
#include "../core/net/WebRTCBridge.cpp"
#include <cassert>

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
        rctl_webrtc_route_session(id, discard, &owner);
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
static std::string challengeNonce;
static std::string lastSignalKind;
static void captureChallenge(void *, const char *raw) {
    auto message = json::parse(raw);
    lastSignalKind = message.value("kind", std::string());
    if (message["kind"] == "authorization_challenge") challengeNonce = message["payload"]["nonce"].get<std::string>();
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
        rctl_webrtc_route_session(id.c_str(), captureChallenge, &owner);
        const auto open = json{{"id", id}, {"kind", "open"}, {"payload", {
            {"access_mode", "guest-v1"}, {"allow_direct", true}, {"role", "screen"},
            {"authorization_revision", 1}, {"permissions", {"screen.view", "input.keyboard"}}, {"ice", json::array()}
        }}}.dump();
        rctl_webrtc_handle_signal(open.c_str());
        assert(!g_sessions.count(id) && g_authorizations.count(id));
        auto renew = json{{"id", id}, {"kind", "authorization_renew"}, {"payload", {
            {"nonce", challengeNonce}, {"authorization_revision", 1}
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
        assert(lastSignalKind == (confirm ? "closed" : "close"));
        if (!confirm) {
            assert(g_guestRetiring.count(id));
            rctl_webrtc_handle_signal(json{{"id", id}, {"kind", "close"}}.dump().c_str());
            assert(lastSignalKind == "close" && g_guestRetiring.count(id));
            endConfirmed = true;
            rctl_webrtc_handle_signal(json{{"id", id}, {"kind", "close"}}.dump().c_str());
            assert(lastSignalKind == "closed" && !g_guestRetiring.count(id));
        }
        rctl_webrtc_unroute_session(id.c_str());
    }
    assert(fencedEnds == 6);
    rctl_webrtc_set_guest_input_cb(nullptr, nullptr);
    rctl_webrtc_route_session("bad-guest", captureChallenge, &owner);
    rctl_webrtc_handle_signal(R"({"id":"bad-guest","kind":"open","payload":{"role":"screen","access_mode":"guest-v1","allow_direct":false,"authorization_revision":1,"permissions":["screen.view","device.control"]}})");
    assert(!g_sessions.count("bad-guest") && !g_authorizations.count("bad-guest"));
    rctl_webrtc_unroute_session("bad-guest");
    auto ownerSession = std::make_shared<Session>();
    ownerSession->pc = std::make_shared<rtc::PeerConnection>();
    g_sessions["owner-survives"] = ownerSession;
    rctl_webrtc_route_session("owner-survives", discard, &owner);
    rctl_webrtc_route_session("guest-sb-loss", captureChallenge, &owner);
    rctl_webrtc_handle_signal(R"({"id":"guest-sb-loss","kind":"open","payload":{"role":"screen","access_mode":"guest-v1","allow_direct":true,"authorization_revision":1,"permissions":["screen.view"],"ice":[]}})");
    rctl_webrtc_handle_signal(json{{"id","guest-sb-loss"},{"kind","authorization_renew"},{"payload",{{"nonce",challengeNonce},{"authorization_revision",1},{"remaining_ms",20000}}}}.dump().c_str());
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
    rctl_webrtc_route_session(id, discard, owner);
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
        lastSignalKind.clear();
        authorization_tick(authorization_now());
        if (lastSignalKind == "closed" || !g_guestOperationsRetiring.count(id)) {
            operationsTickSawPrematureClose = true;
        }
    }
    return operationsConfirmed;
}
static void testGuestOperationsRetirement() {
    int owner;
    rctl_webrtc_set_guest_operations(nullptr,operationsEnd,nullptr);
    const char *id="guest-data-only";
    rctl_webrtc_route_session(id,captureChallenge,&owner);
    rctl_webrtc_handle_signal(R"({"id":"guest-data-only","kind":"open","payload":{"role":"operations","access_mode":"guest-v1","allow_direct":true,"authorization_revision":1,"permissions":["files.list","audio.microphone.listen"],"ice":[]}})");
    rctl_webrtc_handle_signal(json{{"id",id},{"kind","authorization_renew"},{"payload",{{"nonce",challengeNonce},{"authorization_revision",1},{"remaining_ms",20000}}}}.dump().c_str());
    auto session=g_sessions.at(id);
    assert(!session->track&&!session->audioDc&&!session->control&&!session->filesDc&&!session->micIn&&session->roomMic&&session->guestOperations);
    assert(rctl_webrtc_guest_operations_current(id));
    rctl_webrtc_handle_signal(json{{"id",id},{"kind","close"}}.dump().c_str());
    assert(!rctl_webrtc_guest_operations_current(id)&&g_guestOperationsRetiring.count(id)&&lastSignalKind=="close");
    operationsConfirmed=true;authorization_tick(authorization_now());
    assert(!g_guestOperationsRetiring.count(id)&&lastSignalKind=="closed");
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
    rctl_webrtc_route_session(raceId, captureChallenge, &owner);
    rctl_webrtc_handle_signal(R"({"id":"guest-ops-drain-race","kind":"open","payload":{"role":"screen","access_mode":"guest-v1","allow_direct":true,"authorization_revision":1,"permissions":["screen.view","input.keyboard","files.list"],"ice":[]}})");
    rctl_webrtc_handle_signal(json{{"id",raceId},{"kind","authorization_renew"},{"payload",{{"nonce",challengeNonce},{"authorization_revision",1},{"remaining_ms",20000}}}}.dump().c_str());
    rctl_webrtc_handle_signal(json{{"id",raceId},{"kind","close"}}.dump().c_str());
    assert(operationsTickChecked && !operationsTickSawPrematureClose);
    assert(g_guestOperationsRetiring.count(raceId) && lastSignalKind == "close");
    operationsConfirmed = true;
    authorization_tick(authorization_now());
    assert(!g_guestOperationsRetiring.count(raceId) && !g_guestRetiring.count(raceId) && lastSignalKind == "closed");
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
    rctl_webrtc_route_session(id, captureChallenge, owner);
    auto open = json{{"id", id}, {"kind", "open"}, {"payload", {{"role", camera ? "camera" : "screen"},
        {"scopes", json::parse(scopes)}, {"authorization_revision", 4}, {"ice", json::array()}}}};
    rctl_webrtc_handle_signal(open.dump().c_str());
    rctl_webrtc_handle_signal(json{{"id", id}, {"kind", "authorization_renew"}, {"payload", {{"nonce", challengeNonce}, {"authorization_revision", 4}}}}.dump().c_str());
    return g_sessions.at(id);
}

static void testControllerOperations() {
    int owner;
    rctl_webrtc_set_controller_operations(controllerRequest, controllerEnd);
    const char *id = "controller-ops";
    auto session = openController(id, &owner, R"(["audio.listen","microphone.talk","relay.admin","screen.view"])");
    assert(session->controllerOperations && !session->guestOperations && session->audioDc && session->micIn);
    assert(session->controllerScopes == R"(["audio.listen","microphone.talk","screen.view"])");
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
    assert(lastSignalKind == "close" && g_controllerOperationsRetiring.count(id) && controllerEnds > endsBefore);
    assert(!rctl_webrtc_controller_operations_current(id) && session->mediaRetired.load());
    {
        std::lock_guard<std::mutex> lk(g_mtx);
        assert(std::none_of(g_audio_dcs.begin(), g_audio_dcs.end(), [&](const AudioTarget &t) { return t.session == session; }));
    }
    assert(session->pc->state() == rtc::PeerConnection::State::Closed);
    lastSignalKind.clear();
    authorization_tick(authorization_now());
    assert(lastSignalKind.empty() && g_controllerOperationsRetiring.count(id));
    // A retiring id cannot be reopened while its cleanup is pending.
    rctl_webrtc_handle_signal(R"({"id":"controller-ops","kind":"open","payload":{"role":"screen","scopes":["screen.view"],"authorization_revision":5,"ice":[]}})");
    assert(!g_authorizations.count(id));
    controllerDrained = true;
    authorization_tick(authorization_now());
    assert(lastSignalKind == "closed" && !g_controllerOperationsRetiring.count(id));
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

    // Only lease-bound scoped screen sessions get the channel.
    auto camera = openController("controller-camera", &owner, R"(["camera","screen.view"])", true);
    assert(!camera->controllerOperations);
    rctl_webrtc_route_session("controller-legacy", discard, &owner);
    rctl_webrtc_handle_signal(R"({"id":"controller-legacy","kind":"open","payload":{"role":"screen","scopes":["screen.view","device.control"],"ice":[]}})");
    assert(!g_sessions.at("controller-legacy")->controllerOperations && !rctl_webrtc_controller_operations_current("controller-legacy"));
    rctl_webrtc_route_session("controller-lan", discard, &owner);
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

int main() {
    testControllerOperations();
    testGuestOperationsRetirement();
    testVideoPacketBudget();
    testLeaseClock();
    testGuestPolicyAndRetirement();
    int relayA, relayB, local;
    auto a = add("a:screen", &relayA);
    auto camera = add("a:camera", &relayA);
    auto b = add("b:screen", &relayB);
    auto lan = add("local", &local);
    rctl_webrtc_route_session("leased", captureChallenge, &relayA);
    rctl_webrtc_handle_signal(R"({"id":"leased","kind":"open","payload":{"role":"screen","scopes":["screen.view"],"authorization_revision":3,"ice":[]}})");
    assert(!g_sessions.count("leased") && g_authorizations.count("leased"));
    assert(challengeNonce.size() == 64);
    auto reply = json{{"id","leased"},{"kind","authorization_renew"},{"payload",{{"nonce",challengeNonce},{"authorization_revision",3}}}}.dump();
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
    rctl_webrtc_route_session("pending", captureChallenge, &relayA);
    rctl_webrtc_handle_signal(R"({"id":"pending","kind":"open","payload":{"role":"camera","scopes":["camera"],"authorization_revision":3}})");
    assert(g_authorizations.count("pending") && !g_sessions.count("pending"));
    rctl_webrtc_route_session("a:incomplete", discard, &relayA);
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
}
