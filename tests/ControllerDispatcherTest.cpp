// Native controller operations dispatcher: envelope, admission, authorization
// against the generated scope table, validation, confirmation tokens, drain on
// revocation, and the golden cases in protocol/fixtures. The bridge and the
// device adapter are replaced by in-process fakes; nothing touches a device.
#undef NDEBUG   // assertions carry the checks and their side effects
#include "net/ControllerOperations.h"
#include <mutex>
#include <set>
#include <string>

static std::mutex currentMutex;
static std::set<std::string> currentOwners;
extern "C" bool rctl_webrtc_controller_operations_current(const char *owner) {
    std::lock_guard<std::mutex> lock(currentMutex);
    return owner && currentOwners.count(owner);
}
static rctl_controller_request installedRequest = nullptr;
static bool (*installedEnd)(const char *) = nullptr;
extern "C" void rctl_webrtc_set_controller_operations(rctl_controller_request request, bool (*end)(const char *)) {
    installedRequest = request;
    installedEnd = end;
}

#include "../core/net/ControllerDispatcher.cpp"
#include <cassert>
#include <condition_variable>
#include <fstream>
#include <functional>
#include <iostream>
#include <thread>
#include <vector>

namespace {

void setCurrent(const std::string &owner, bool current) {
    std::lock_guard<std::mutex> lock(currentMutex);
    if (current) currentOwners.insert(owner); else currentOwners.erase(owner);
}

// --- Fake device adapter ------------------------------------------------------

struct FakeDevice {
    std::mutex mutex;
    std::condition_variable changed;
    std::vector<std::pair<std::string, std::string>> calls;   // owner, operation
    std::map<std::string, std::string> lastArguments;           // operation -> canonical JSON
    bool block = false;
    unsigned blocked = 0;
    std::string failSessionEndFor;
    std::map<std::string, std::string> errors;                  // operation -> error code
} device;

char *fakeDeviceAction(const char *owner, const char *operation, const char *arguments, int *status) {
    std::unique_lock<std::mutex> lock(device.mutex);
    device.calls.emplace_back(owner, operation);
    device.lastArguments[operation] = arguments;
    if (std::string(operation) == "session.end") {
        if (device.failSessionEndFor == owner) { *status = 503; return strdup("{\"error\":\"operation_failed\"}"); }
        return strdup("{\"ok\":true}");
    }
    ++device.blocked;
    device.changed.notify_all();
    device.changed.wait(lock, [] { return !device.block; });
    --device.blocked;
    auto error = device.errors.find(operation);
    if (error != device.errors.end()) {
        *status = 400;
        return strdup(json{{"error", error->second}}.dump().c_str());
    }
    return strdup("{\"ok\":true}");
}

unsigned deviceCalls(const std::string &owner, const std::string &operation = "") {
    std::lock_guard<std::mutex> lock(device.mutex);
    unsigned count = 0;
    for (const auto &call : device.calls)
        if (call.first == owner && call.second != "session.end" && (operation.empty() || call.second == operation)) ++count;
    return count;
}
unsigned sessionEnds(const std::string &owner) {
    std::lock_guard<std::mutex> lock(device.mutex);
    unsigned count = 0;
    for (const auto &call : device.calls) if (call.first == owner && call.second == "session.end") ++count;
    return count;
}
void setBlocking(bool value) {
    std::lock_guard<std::mutex> lock(device.mutex);
    device.block = value;
    device.changed.notify_all();
}
void waitBlocked(unsigned count) {
    std::unique_lock<std::mutex> lock(device.mutex);
    bool reached = device.changed.wait_for(lock, std::chrono::seconds(5), [&] { return device.blocked == count; });
    assert(reached);
}

// --- Request helpers ----------------------------------------------------------

struct PendingReply {
    std::mutex mutex;
    std::condition_variable ready;
    std::string value;
    bool done = false;
    static void deliver(void *raw, const char *value) {
        auto &reply = *static_cast<PendingReply *>(raw);
        std::lock_guard<std::mutex> lock(reply.mutex);
        assert(!reply.done);   // exactly one reply per request
        reply.value = value;
        reply.done = true;
        reply.ready.notify_all();
    }
    json wait() {
        std::unique_lock<std::mutex> lock(mutex);
        bool arrived = ready.wait_for(lock, std::chrono::seconds(5), [&] { return done; });
        assert(arrived);
        assert(value.size() <= spec::replyBytes);
        return json::parse(value);
    }
};

void sendAsync(const std::string &owner, const json &scopes, const std::string &body, PendingReply &reply) {
    installedRequest(owner.c_str(), scopes.dump().c_str(), body.data(), body.size(), PendingReply::deliver, &reply);
}
json send(const std::string &owner, const json &scopes, const std::string &body) {
    PendingReply reply;
    sendAsync(owner, scopes, body, reply);
    return reply.wait();
}
json call(const std::string &owner, const json &scopes, const std::string &op, const json &args, uint64_t id = 1) {
    return send(owner, scopes, json{{"id", id}, {"op", op}, {"args", args}}.dump());
}
void finish(const std::string &owner) {
    setCurrent(owner, false);
    bool ended = installedEnd(owner.c_str());
    assert(ended);
}

const json allScopes = {"audio.listen", "camera", "device.control", "files.read", "files.write",
                        "microphone.talk", "screen.view", "system.destructive", "terminal"};
json without(const json &scopes, const std::string &scope) {
    json result = json::array();
    for (const auto &value : scopes) if (value != scope) result.push_back(value);
    return result;
}

double testNow = 1000;
double testClock() { return testNow; }
void enableFeatures(std::initializer_list<spec::Feature> features) {
    featureMask = 0;
    for (auto feature : features) featureMask |= 1u << unsigned(feature);
}

// Arguments that satisfy each Stage 1 operation's validator.
json sampleArguments(std::string_view op) {
    static const std::map<std::string_view, json> samples = {
        {"screen.quality.set", {{"scale", 0.5}, {"fps", 30}, {"bitrate", 2000000}}},
        {"input.text", {{"text", "Hello, world!\n"}}},
        {"device.brightness", {{"value", 0.4}}},
        {"device.orientation.set", {{"orientation", 0}}},
        {"apps.launch", {{"bundle", "com.example.Notes"}}},
        {"apps.open_url", {{"url", "https://example.com/path?q=1"}}},
        {"device.alert", {{"title", "Title"}, {"message", "Body"}}},
        {"device.toast", {{"text", "Saved"}}},
        {"device.fx", {{"effect", "flash"}, {"times", 3}, {"color", "00ff00"}}},
        {"clipboard.write", {{"text", "copied"}}},
        {"audio.output.set", {{"enabled", false}}},
        {"system.inventory", {{"kind", "tweaks"}, {"cursor", 40}}},
        {"system.pkg_meta", {{"id", "com.example.tool"}}},
        {"system.pkg_files", {{"id", "com.example.tool"}}},
        {"system.owner", {{"path", "/usr/bin/example"}}},
        {"talk.route.set", {{"mode", "both"}}},
        {"camera.live.position", {{"position", "front"}}},
    };
    auto it = samples.find(op);
    return it == samples.end() ? json::object() : it->second;
}

// --- Tests --------------------------------------------------------------------

void testScopeTable() {
    enableFeatures({spec::Feature::OperationsV1});
    unsigned stage1 = 0, later = 0;
    for (const auto &operation : spec::operations) {
        const std::string op(operation.name);
        if (operation.rule != spec::ScopeRule::Fixed) continue;
        const std::string owner = "table-" + op;
        setCurrent(owner, true);
        auto reply = call(owner, allScopes, op, sampleArguments(op));
        if (operation.feature == spec::Feature::OperationsV1) {
            ++stage1;
            assert(reply.contains("result"));
            assert(deviceCalls(owner, op) == 1);
            const std::string denied = owner + "-denied";
            setCurrent(denied, true);
            auto refusal = call(denied, without(allScopes, std::string(operation.scope)), op, sampleArguments(op));
            assert(refusal["error"] == "permission_denied" && refusal["id"] == 1);
            assert(deviceCalls(denied) == 0);
            finish(denied);
        } else {
            ++later;
            assert(reply["error"] == "operation_unavailable");
            assert(deviceCalls(owner) == 0);
        }
        finish(owner);
    }
    assert(stage1 == 40 && later > 0);   // Stage 1 table size; update with the contract
    // Every generated scope maps to at least one operation; no orphan scope.
    for (auto scope : spec::scopes) {
        bool used = false;
        for (const auto &operation : spec::operations) used |= operation.scope == scope;
        for (const auto &entry : spec::kindScopes) used |= entry.scope == scope;
        assert(used);
    }
    std::cout << "scope table: " << stage1 << " stage-1 operations authorized by exactly their scope, "
              << later << " later-stage operations unavailable\n";
}

void testEnvelopeAndValidation() {
    enableFeatures({spec::Feature::OperationsV1});
    const std::string owner = "validation";
    setCurrent(owner, true);
    auto expectError = [&](const std::string &op, const json &args, const char *code) {
        auto reply = call(owner, allScopes, op, args, 77);
        if (reply.value("error", std::string()) != code) {
            std::cerr << op << " " << args.dump() << " -> " << reply.dump() << " (expected " << code << ")\n";
            assert(false);
        }
        assert(reply["id"] == 77);
    };
    for (auto name : spec::reservedArguments) expectError("device.info", {{std::string(name), "x"}}, "invalid_argument");
    expectError("screen.quality.set", {{"scale", 1.5}, {"fps", 30}, {"bitrate", 2000000}}, "invalid_argument");
    expectError("screen.quality.set", {{"scale", 0.5}, {"fps", 30.5}, {"bitrate", 2000000}}, "invalid_argument");
    expectError("screen.quality.set", {{"scale", 0.5}, {"fps", 30}}, "invalid_argument");
    expectError("input.text", {{"text", ""}}, "invalid_argument");
    expectError("input.text", {{"text", std::string(spec::textBytes + 1, 'a')}}, "invalid_argument");
    expectError("input.text", {{"text", "tab\tok but bell \x07"}}, "unsupported_text");
    expectError("device.brightness", {{"value", -0.1}}, "invalid_argument");
    expectError("device.brightness", {{"value", "0.5"}}, "invalid_argument");
    expectError("device.orientation.set", {{"orientation", 5}}, "invalid_argument");
    expectError("apps.launch", {{"bundle", "com.example/../x"}}, "invalid_argument");
    expectError("apps.open_url", {{"url", "file:///etc/passwd"}}, "invalid_argument");
    expectError("apps.open_url", {{"url", "https://user@example.com"}}, "invalid_argument");
    expectError("apps.open_url", {{"url", "https://example.com/a b"}}, "invalid_argument");
    expectError("apps.open_url", {{"url", "no-scheme"}}, "invalid_argument");
    expectError("apps.open_url", {{"url", "1http://example.com"}}, "invalid_argument");
    expectError("device.alert", json::object(), "invalid_argument");
    expectError("device.alert", {{"title", "two\nlines"}}, "invalid_argument");
    expectError("device.fx", {{"effect", "explode"}}, "invalid_argument");
    expectError("device.fx", {{"effect", "flash"}, {"color", "red"}}, "invalid_argument");
    expectError("device.fx", {{"effect", "say"}}, "invalid_argument");
    expectError("clipboard.write", {{"text", std::string(spec::clipboardBytes + 1, 'a')}}, "invalid_argument");
    expectError("audio.output.set", {{"enabled", 1}}, "invalid_argument");
    expectError("system.inventory", {{"kind", "files"}}, "invalid_argument");
    expectError("system.inventory", {{"kind", "packages"}, {"cursor", -1}}, "invalid_argument");
    expectError("system.pkg_meta", {{"id", "bad id"}}, "invalid_argument");
    expectError("system.owner", {{"path", "relative/path"}}, "invalid_argument");
    expectError("talk.route.set", {{"mode", "global"}}, "invalid_argument");
    expectError("camera.live.position", {{"position", "side"}}, "invalid_argument");
    assert(deviceCalls(owner) == 0);

    // Canonical arguments reach the adapter: defaults filled, unknown dropped.
    auto reply = call(owner, allScopes, "device.fx", {{"effect", "sound"}, {"future", true}});
    assert(reply.contains("result"));
    { std::lock_guard<std::mutex> lock(device.mutex); assert(json::parse(device.lastArguments["device.fx"]) == json({{"effect", "sound"}, {"id", 1007}})); }
    assert(call(owner, allScopes, "clipboard.write", {{"text", std::string(spec::clipboardBytes, 'a')}}).contains("result"));
    assert(call(owner, allScopes, "input.text", {{"text", std::string(spec::textBytes, '~')}}).contains("result"));
    assert(call(owner, allScopes, "apps.open_url", {{"url", "tel:+15550100"}}).contains("result"));

    // Envelope errors before a valid id are uncorrelated.
    for (const char *raw : {"", "[]", "{}", "{\"id\":-1,\"op\":\"device.info\",\"args\":{}}", "{\"id\":\"1\",\"op\":\"device.info\",\"args\":{}}",
                            "{\"id\":1.5,\"op\":\"device.info\",\"args\":{}}", "\xff\xfe"}) {
        auto error = send(owner, allScopes, raw);
        assert(error["error"] == "invalid_request" && !error.contains("id"));
    }
    for (const char *raw : {"{\"id\":9,\"args\":{}}", "{\"id\":9,\"op\":1,\"args\":{}}", "{\"id\":9,\"op\":\"device.info\",\"args\":null}"}) {
        auto error = send(owner, allScopes, raw);
        assert(error["error"] == "invalid_request" && error["id"] == 9);
    }
    auto longName = call(owner, allScopes, std::string(65, 'a'), json::object(), 10);
    assert(longName["error"] == "invalid_request" && longName["id"] == 10);

    // Native failures never leak non-contract text.
    { std::lock_guard<std::mutex> lock(device.mutex); device.errors["device.toast"] = "disk_on_fire"; device.errors["device.alert"] = "resource_in_use"; }
    assert(call(owner, allScopes, "device.toast", {{"text", "x"}})["error"] == "operation_failed");
    assert(call(owner, allScopes, "device.alert", {{"title", "x"}})["error"] == "resource_in_use");
    { std::lock_guard<std::mutex> lock(device.mutex); device.errors.clear(); }
    finish(owner);
    std::cout << "envelope, reserved arguments and argument validation passed\n";
}

void testAdmission() {
    enableFeatures({spec::Feature::OperationsV1});
    const json scopes = {"screen.view"};
    // Per-session in-flight bound: the seventh outstanding request is busy now.
    const std::string owner = "admission";
    setCurrent(owner, true);
    setBlocking(true);
    std::vector<std::unique_ptr<PendingReply>> replies;
    for (int i = 0; i < 6; ++i) {
        replies.push_back(std::make_unique<PendingReply>());
        sendAsync(owner, scopes, json{{"id", i + 1}, {"op", "device.info"}, {"args", json::object()}}.dump(), *replies.back());
    }
    waitBlocked(6);
    auto busy = call(owner, scopes, "device.info", json::object(), 99);
    assert(busy["error"] == "busy" && busy["id"] == 99);
    // Device-wide bound across sessions.
    std::vector<std::string> owners;
    for (int s = 0; s < 3; ++s) {
        owners.push_back("admission-" + std::to_string(s));
        setCurrent(owners.back(), true);
        for (int i = 0; i < 6; ++i) {
            replies.push_back(std::make_unique<PendingReply>());
            sendAsync(owners.back(), scopes, json{{"id", i + 1}, {"op", "device.info"}, {"args", json::object()}}.dump(), *replies.back());
        }
    }
    waitBlocked(kDeviceInFlight);
    owners.push_back("admission-overflow");
    setCurrent(owners.back(), true);
    assert(call(owners.back(), scopes, "device.info", json::object(), 5)["error"] == "busy");
    setBlocking(false);
    for (auto &reply : replies) assert(reply->wait().contains("result"));
    assert(deviceInFlight.load() == 0);
    finish(owner);
    for (auto &name : owners) finish(name);

    // Rate window: every parsed request counts, also refused ones.
    clock = testClock;
    const std::string limited = "rate";
    setCurrent(limited, true);
    for (unsigned i = 0; i < spec::requestsPerSecond; ++i)
        assert(call(limited, scopes, i % 2 ? "device.info" : "device.reboot", json::object(), i + 1).value("error", std::string()) != "rate_limited");
    assert(call(limited, scopes, "device.info", json::object(), 500)["error"] == "rate_limited");
    testNow += 1.01;
    assert(call(limited, scopes, "device.info", json::object(), 501).contains("result"));
    clock = rctl::ops::continuousSeconds;
    finish(limited);
    std::cout << "in-flight, device-wide and rate limits passed\n";
}

void testLeaseAndDrain() {
    enableFeatures({spec::Feature::OperationsV1});
    const json scopes = {"screen.view", "device.control"};
    // A retired owner gets no session and no device effect.
    const std::string stale = "stale";
    auto ended = call(stale, scopes, "clipboard.read", json::object(), 3);
    assert(ended["error"] == "access_ended" && ended["id"] == 3);
    { std::lock_guard<std::mutex> lock(sessionsMutex); assert(!sessions.count(stale)); }
    assert(deviceCalls(stale) == 0);

    // Lease lost while the effect runs: the result is not reported.
    const std::string racing = "racing";
    setCurrent(racing, true);
    setBlocking(true);
    PendingReply racingReply;
    sendAsync(racing, scopes, json{{"id", 4}, {"op", "clipboard.read"}, {"args", json::object()}}.dump(), racingReply);
    waitBlocked(1);
    setCurrent(racing, false);
    setBlocking(false);
    assert(racingReply.wait()["error"] == "access_ended");
    assert(installedEnd(racing.c_str()) && sessionEnds(racing) == 1);

    // Revocation drains admitted work before releasing resources; a timed-out
    // drain stays pending and never runs session.end early.
    const std::string owner = "draining";
    setCurrent(owner, true);
    setBlocking(true);
    PendingReply inFlight;
    sendAsync(owner, scopes, json{{"id", 5}, {"op", "apps.list"}, {"args", json::object()}}.dump(), inFlight);
    waitBlocked(1);
    auto started = std::chrono::steady_clock::now();
    assert(!installedEnd(owner.c_str()));
    assert(std::chrono::steady_clock::now() - started >= std::chrono::milliseconds(1400));
    assert(sessionEnds(owner) == 0);
    // Once retirement starts, nothing new is admitted, even with a current lease.
    assert(call(owner, scopes, "clipboard.read", json::object(), 6)["error"] == "access_ended");
    setCurrent(owner, false);
    setBlocking(false);
    assert(inFlight.wait()["error"] == "access_ended");
    assert(installedEnd(owner.c_str()));
    assert(sessionEnds(owner) == 1);
    { std::lock_guard<std::mutex> lock(sessionsMutex); assert(!sessions.count(owner)); }
    assert(installedEnd(owner.c_str()) && sessionEnds(owner) == 1);   // repeated end is idempotent

    // Unconfirmed resource release keeps retirement pending until it succeeds.
    const std::string sticky = "sticky";
    setCurrent(sticky, true);
    assert(call(sticky, scopes, "device.info", json::object()).contains("result"));
    { std::lock_guard<std::mutex> lock(device.mutex); device.failSessionEndFor = sticky; }
    setCurrent(sticky, false);
    assert(!installedEnd(sticky.c_str()));
    { std::lock_guard<std::mutex> lock(sessionsMutex); assert(sessions.count(sticky)); }
    { std::lock_guard<std::mutex> lock(device.mutex); device.failSessionEndFor.clear(); }
    assert(installedEnd(sticky.c_str()));
    { std::lock_guard<std::mutex> lock(sessionsMutex); assert(!sessions.count(sticky)); }
    std::cout << "lease fencing, drain on revocation and pending cleanup passed\n";
}

void testConfirmationSlot() {
    rctl::ops::ConfirmationSlot slot;
    auto token = slot.issue("files.delete", "{\"path\":\"/a\"}", 10, 30);
    assert(token.size() == 36);
    assert(!slot.consume(token, "files.delete", "{\"path\":\"/b\"}", 11));
    assert(!slot.consume(token, "media.delete", "{\"path\":\"/a\"}", 11));
    assert(!slot.consume(token.substr(1), "files.delete", "{\"path\":\"/a\"}", 11));
    assert(!slot.consume(token, "files.delete", "{\"path\":\"/a\"}", 40));   // expires exactly at 30 s
    assert(slot.consume(token, "files.delete", "{\"path\":\"/a\"}", 39.9));
    assert(!slot.consume(token, "files.delete", "{\"path\":\"/a\"}", 39.9)); // single use
    auto replaced = slot.issue("files.delete", "{}", 50, 30);
    auto latest = slot.issue("system.respring", "{}", 50, 30);
    assert(!slot.consume(replaced, "files.delete", "{}", 51));              // one outstanding token
    assert(slot.consume(latest, "system.respring", "{}", 51));
    rctl::ops::RequestGate gate;
    assert(gate.admit(2) && gate.admit(2) && !gate.admit(2));
    assert(!gate.drain(std::chrono::milliseconds(10)));
    gate.release(); gate.release();
    assert(gate.drain(std::chrono::milliseconds(10)));
    rctl::ops::RateWindow window;
    for (int i = 0; i < 3; ++i) assert(window.admit(5, 3));
    assert(!window.admit(5.5, 3) && !window.admit(6, 3));
    assert(window.admit(6.1, 3));
    std::cout << "shared confirmation, admission and rate primitives passed\n";
}

// Replays protocol/fixtures/controller-operations-v1.json.
void testGoldenCases(const char *path) {
    std::ifstream file(path);
    assert(file);
    json corpus = json::parse(file);
    clock = testClock;
    unsigned executed = 0, deferred = 0;
    for (const auto &testCase : corpus["cases"]) {
        if (testCase["executor"] != "dispatcher") { ++deferred; continue; }
        featureMask = 0;
        for (const auto &feature : testCase["features"])
            for (size_t i = 0; i < std::size(spec::featureNames); ++i)
                if (spec::featureNames[i] == feature.get<std::string>()) featureMask |= 1u << i;
        const std::string first = "golden-" + testCase["name"].get<std::string>(), second = first + "-second";
        setCurrent(first, true);
        setCurrent(second, true);
        std::string token;
        for (const auto &step : testCase["steps"]) {
            if (step.contains("advance_seconds")) testNow += step["advance_seconds"].get<double>();
            std::string body;
            if (step.contains("raw")) body = step["raw"].get<std::string>();
            else {
                json request = step["request"];
                std::function<void(json &)> substitute = [&](json &value) {
                    if (value.is_string() && value == "$token") value = token;
                    else if (value.is_structured()) for (auto &child : value) substitute(child);
                };
                substitute(request);
                body = request.dump();
                if (step.contains("request_bytes")) {
                    const size_t target = step["request_bytes"].get<size_t>();
                    assert(target >= body.size());
                    request["args"]["pad"] = std::string(target - body.size(), 'x');
                    body = request.dump();
                    assert(body.size() == target);
                }
            }
            auto reply = send(step.contains("session") ? second : first, testCase["scopes"], body);
            const auto &expect = step["expect"];
            bool matches = expect.contains("error") ? reply.value("error", std::string()) == expect["error"].get<std::string>()
                                                    : reply.contains("result") && reply["result"].is_object();
            matches &= expect.contains("id") ? reply.value("id", json()) == expect["id"] : !reply.contains("id");
            if (!matches) {
                std::cerr << "golden case " << testCase["name"] << ": " << reply.dump() << " != " << expect.dump() << "\n";
                assert(false);
            }
            if (step.value("capture_token", false)) token = reply["result"]["token"].get<std::string>();
            if (step.contains("device_calls")) assert(deviceCalls(first) + deviceCalls(second) == step["device_calls"].get<unsigned>());
        }
        finish(first);
        finish(second);
        ++executed;
    }
    clock = rctl::ops::continuousSeconds;
    assert(executed >= 25);
    std::cout << "golden controller-operations cases passed: " << executed << " (" << deferred << " need the device adapter)\n";
}

} // namespace

int main(int argc, char **argv) {
    rctl_controller_dispatcher_init(fakeDeviceAction);
    assert(installedRequest && installedEnd);
    testConfirmationSlot();
    testScopeTable();
    testEnvelopeAndValidation();
    testAdmission();
    testLeaseAndDrain();
    testGoldenCases(argc > 1 ? argv[1] : "protocol/fixtures/controller-operations-v1.json");
    std::cout << "controller dispatcher tests passed\n";
    return 0;
}
