// Native controller operations dispatcher: envelope, admission, authorization
// against the generated scope table, validation, confirmation tokens, drain on
// revocation, transfer and terminal sessions end to end, and the golden cases
// in protocol/fixtures. The bridge and the device adapter are in-process fakes;
// golden cases marked "device" run the real controller file and package policy.
// Nothing touches a device.
#undef NDEBUG   // assertions carry the checks and their side effects
#include "net/ControllerOperations.h"
#include <cstdint>
#include <functional>
#include <map>
#include <mutex>
#include <set>
#include <string>
#include <vector>

static std::mutex currentMutex;
static std::set<std::string> currentOwners;
// Owners whose lease answers "current" this many more times, then retires:
// the bridge retiring a lease between two checks of one request.
static std::map<std::string, int> retiringAfter;
// Optional deterministic test hooks invoked outside currentMutex.
static std::function<void(const char *)> onOperationsCurrentHook;
static std::function<void(const char *)> onChannelsSnapshotHook;
extern "C" bool rctl_webrtc_controller_operations_current(const char *owner) {
    std::function<void(const char *)> hook;
    bool result = false;
    {
        std::lock_guard<std::mutex> lock(currentMutex);
        hook = onOperationsCurrentHook;
        if (owner) {
            auto flip = retiringAfter.find(owner);
            if (flip != retiringAfter.end()) result = flip->second-- > 0;
            else result = currentOwners.count(owner) != 0;
        }
    }
    if (hook && owner) hook(owner);
    return result;
}
static rctl_controller_request installedRequest = nullptr;
static bool (*installedEnd)(const char *) = nullptr;
extern "C" void rctl_webrtc_set_controller_operations(rctl_controller_request request, bool (*end)(const char *)) {
    installedRequest = request;
    installedEnd = end;
}

// Fake controller-transfer / controller-terminal channels, fenced by the same
// current-owner set as the operations channel.
static rctl_controller_channel_message installedMessage = nullptr;
static rctl_controller_channel_writable installedWritable = nullptr;
static rctl_controller_channel_closed installedClosed = nullptr;
extern "C" void rctl_webrtc_set_controller_channel_closed(rctl_controller_channel_closed closed) { installedClosed = closed; }
struct FakeChannel {
    std::vector<std::pair<std::string, bool>> sent;
    size_t queued = 0;
    bool accumulate = false;
};
static std::mutex channelMutex;
static std::map<std::pair<std::string, int>, FakeChannel> fakeChannels;
extern "C" void rctl_webrtc_set_controller_channels(rctl_controller_channel_message message, rctl_controller_channel_writable writable, size_t) {
    installedMessage = message;
    installedWritable = writable;
}
extern "C" bool rctl_webrtc_controller_channel_send(const char *owner, int channel, const void *data, size_t length, bool binary) {
    if (!rctl_webrtc_controller_operations_current(owner)) return false;
    std::lock_guard<std::mutex> lock(channelMutex);
    auto &fake = fakeChannels[{owner, channel}];
    fake.sent.emplace_back(std::string(static_cast<const char *>(data), length), binary);
    if (fake.accumulate) fake.queued += length;
    return true;
}
extern "C" size_t rctl_webrtc_controller_channel_buffered(const char *owner, int channel) {
    if (!rctl_webrtc_controller_operations_current(owner)) return SIZE_MAX;
    std::lock_guard<std::mutex> lock(channelMutex);
    return fakeChannels[{owner, channel}].queued;
}
// Sessions opened on a camera PeerConnection have the operations channel only;
// screen sessions carry every channel.
static std::set<std::string> cameraOwners;
// Owners whose controller-transfer or controller-terminal the controller closed
// before the dispatcher saw the session: the bridge leaves it out of the mask.
static std::set<std::string> transferClosedOwners;
static std::set<std::string> terminalClosedOwners;
extern "C" unsigned rctl_webrtc_controller_channels(const char *owner) {
    std::function<void(const char *)> hook;
    unsigned mask = 0;
    {
        std::lock_guard<std::mutex> lock(currentMutex);
        hook = onChannelsSnapshotHook;
        if (owner && !cameraOwners.count(owner)) {
            mask = (1u << RCTL_CONTROLLER_TRANSFER) | (1u << RCTL_CONTROLLER_TERMINAL) | (1u << RCTL_CONTROLLER_AUDIO) | (1u << RCTL_CONTROLLER_ROOM_MIC);
            if (transferClosedOwners.count(owner)) mask &= ~(1u << RCTL_CONTROLLER_TRANSFER);
            if (terminalClosedOwners.count(owner)) mask &= ~(1u << RCTL_CONTROLLER_TERMINAL);
        }
    }
    // Fire after capturing `mask` so a test hook can simulate a close racing
    // between this snapshot and sessionFor() insertion.
    if (hook && owner) hook(owner);
    return mask;
}

// Controller identity v1: owners whose relay open carried a controller id,
// with the principal the bridge derived from it.
static std::map<std::string, std::string> principalOwners;
extern "C" bool rctl_webrtc_controller_principal(const char *owner, char *out, size_t size) {
    std::lock_guard<std::mutex> lock(currentMutex);
    auto it = principalOwners.find(owner ? owner : "");
    if (it == principalOwners.end() || it->second.size() >= size) return false;
    memcpy(out, it->second.c_str(), it->second.size() + 1);
    return true;
}
extern "C" bool rctl_webrtc_controller_principal_last(const char *) { return true; }

#include "../core/net/ControllerDispatcher.cpp"
#include "net/RootShell.h"
#include "security/ControllerFiles.h"
#include <CommonCrypto/CommonDigest.h>
#include <cassert>
#include <climits>
#include <dirent.h>
#include <fcntl.h>
#include <signal.h>
#include <sys/stat.h>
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

std::string sandbox;          // private temporary directory for this run
std::string downloadPath;     // what transfer openers hand out
bool realPolicy = false;      // golden "device" cases: real files/package policy
std::vector<int> handedOut;   // descriptors the fake adapter returned

struct FakeDevice {
    std::mutex mutex;
    std::condition_variable changed;
    std::vector<std::pair<std::string, std::string>> calls;   // owner, operation
    std::map<std::string, std::string> lastArguments;           // operation -> canonical JSON
    bool block = false;
    unsigned blocked = 0;
    unsigned cancels = 0;
    bool cancelReleases = false;   // session.cancel unblocks waiting work, like a camera still
    std::string failSessionEndFor;
    std::map<std::string, std::string> errors;                  // operation -> error code
} device;

// The fixtures name device paths; the golden symlink case maps its documents
// folder into the sandbox, where the link points at the real credential path.
std::string devicePath(const std::string &path) {
    const std::string documents = "/var/mobile/Documents/", root = "/var/root/";
    if (path.rfind(documents, 0) == 0) return sandbox + "/Documents/" + path.substr(documents.size());
    if (path.rfind(root, 0) == 0) return sandbox + "/root/" + path.substr(root.size());
    return path;
}
// Golden "device" cases classify write targets where the adapter will act.
const char *mappedClassify(const std::string &path, bool &outside) { return rctl::files::classifyWrite(devicePath(path), outside); }
json policyResult(const std::string &op, json args, int *status) {
    try {
        if (op.rfind("files.", 0) == 0) {
            if (args.contains("path")) args["path"] = devicePath(args["path"]);
            return rctl::files::perform(op, args);
        }
        if (op == "system.tweak_toggle") {
            if (const char *refusal = rctl::files::tweakToggleRefusal(args["name"])) throw rctl::transfer::Failure(refusal);
            return {{"ok", true}};
        }
        if (op == "system.package_remove") {
            const auto database = sandbox + "/status";
            if (const char *refusal = rctl::files::packageRemovalRefusal(args["id"], database.c_str())) throw rctl::transfer::Failure(refusal);
            return {{"ok", true}, {"output", ""}};
        }
    } catch (const rctl::transfer::Failure &failure) {
        *status = 400;
        return {{"error", failure.what()}};
    }
    return {{"ok", true}};
}

char *fakeDeviceAction(const char *owner, const char *operation, const char *arguments, int *status) {
    std::unique_lock<std::mutex> lock(device.mutex);
    device.calls.emplace_back(owner, operation);
    device.lastArguments[operation] = arguments;
    if (std::string(operation) == "session.end") {
        if (device.failSessionEndFor == owner) { *status = 503; return strdup("{\"error\":\"operation_failed\"}"); }
        return strdup("{\"ok\":true}");
    }
    if (std::string(operation) == "session.cancel") {
        ++device.cancels;
        if (device.cancelReleases) { device.block = false; device.changed.notify_all(); }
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
    const std::string op(operation);
    if (realPolicy) return strdup(policyResult(op, json::parse(arguments), status).dump().c_str());
    if (op == "files.open" || op == "media.preview" || op == "media.original" || op == "screen.snapshot" ||
        op == "camera.snapshot" || op == "capture.download") {
        int fd = open(downloadPath.c_str(), O_RDONLY | O_CLOEXEC);
        handedOut.push_back(fd);
        return strdup(json{{"_fd", fd}, {"name", "download.bin"}}.dump().c_str());
    }
    if (op == "files.upload.begin") {
        int fd = open((sandbox + "/uploads").c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        handedOut.push_back(fd);
        auto name = json::parse(arguments)["path"].get<std::string>();
        name = name.substr(name.find_last_of('/') + 1);
        return strdup(json{{"_dir_fd", fd}, {"name", name}, {"path", sandbox + "/uploads/" + name}}.dump().c_str());
    }
    return strdup("{\"ok\":true}");
}

unsigned deviceCalls(const std::string &owner, const std::string &operation = "") {
    std::lock_guard<std::mutex> lock(device.mutex);
    unsigned count = 0;
    for (const auto &call : device.calls)
        if (call.first == owner && call.second != "session.end" && call.second != "session.cancel" &&
            (operation.empty() || call.second == operation)) ++count;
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
        {"files.list", {{"path", "/var/mobile/Media"}}},
        {"files.stat", {{"path", "/var/mobile/Media"}}},
        {"files.open", {{"path", "/var/mobile/Media/a.jpg"}}},
        {"media.browse", {{"type", "photo"}}},
        {"media.preview", {{"id", "asset-1"}}},
        {"media.original", {{"id", "asset-1"}}},
        {"camera.snapshot", {{"position", "front"}}},
        {"files.upload.begin", {{"path", "/var/mobile/Documents/table.bin"}, {"size", 1}}},
        {"files.delete", {{"path", "/var/mobile/Documents/a.txt"}}},
        {"media.delete", {{"id", "asset-1"}}},
        {"system.tweak_toggle", {{"name", "ExampleTweak"}, {"enabled", false}}},
        {"system.package_remove", {{"id", "com.example.tool"}}},
        {"terminal.open", {{"cols", 80}, {"rows", 24}}},
        {"terminal.resize", {{"cols", 80}, {"rows", 24}}},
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
    // With every feature served, each later-stage operation is refused without
    // its scope before the device is touched, and the simple ones succeed.
    enableFeatures({spec::Feature::OperationsV1, spec::Feature::TransferV2, spec::Feature::TerminalV1});
    unsigned laterChecked = 0;
    for (const auto &operation : spec::operations) {
        const std::string op(operation.name);
        if (operation.rule != spec::ScopeRule::Fixed || operation.feature == spec::Feature::OperationsV1) continue;
        const std::string denied = "later-denied-" + op;
        setCurrent(denied, true);
        auto refusal = call(denied, without(allScopes, std::string(operation.scope)), op, sampleArguments(op));
        assert(refusal["error"] == "permission_denied" && deviceCalls(denied) == 0);
        finish(denied);
        if (operation.confirm == spec::Confirm::Never && op != "files.upload.commit" && op != "files.upload.cancel" && op != "terminal.resize") {
            const std::string allowed = "later-allowed-" + op;
            setCurrent(allowed, true);
            auto reply = call(allowed, allScopes, op, sampleArguments(op));
            if (!reply.contains("result")) { std::cerr << op << " -> " << reply.dump() << "\n"; assert(false); }
            if (operation.transfer == spec::Transfer::Read) assert(reply["result"]["transfer_num"] == 1 && reply["result"].contains("etag"));
            finish(allowed);
        }
        ++laterChecked;
    }
    assert(laterChecked == later);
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
    // A repeated end is harmless: the adapter's release finds nothing left.
    assert(installedEnd(owner.c_str()) && sessionEnds(owner) == 2);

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
    unsigned executed = 0, onDevicePolicy = 0;
    mkdir((sandbox + "/Documents").c_str(), 0700);
    mkdir((sandbox + "/root").c_str(), 0700);
    symlink("/var/mobile/Library/Preferences/com.greatlove.rctl.relay.plist", (sandbox + "/Documents/link").c_str());
    symlink("/var/root", (sandbox + "/Documents/rootlink").c_str());
    { std::ofstream status(sandbox + "/status"); status << "Package: com.example.tool\nStatus: install ok installed\n\n"; }
    for (const auto &testCase : corpus["cases"]) {
        realPolicy = testCase["executor"] == "device";
        writeClassifier = realPolicy ? mappedClassify : rctl::files::classifyWrite;
        onDevicePolicy += realPolicy;
        featureMask = 0;
        for (const auto &feature : testCase["features"])
            for (size_t i = 0; i < std::size(spec::featureNames); ++i)
                if (spec::featureNames[i] == feature.get<std::string>()) featureMask |= 1u << i;
        const std::string first = "golden-" + testCase["name"].get<std::string>(), second = first + "-second";
        if (testCase.value("peer", std::string("screen")) == "camera") {
            std::lock_guard<std::mutex> lock(currentMutex);
            cameraOwners.insert(first);
            cameraOwners.insert(second);
        }
        if (testCase.value("identified", false)) {
            std::lock_guard<std::mutex> lock(currentMutex);
            principalOwners[first] = principalOwners[second] = "controller-id:ctl_golden/1";
        }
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
    realPolicy = false;
    writeClassifier = rctl::files::classifyWrite;
    assert(executed >= 46 && onDevicePolicy >= 11);
    std::cout << "golden controller-operations cases passed: " << executed << " (" << onDevicePolicy << " through the device file and package policy)\n";
}

// --- Transfer and terminal sessions ----------------------------------------------

using Frames = std::vector<std::pair<std::string, bool>>;
Frames channelFrames(const std::string &owner, int channel) {
    std::lock_guard<std::mutex> lock(channelMutex);
    return fakeChannels[{owner, channel}].sent;
}
void configureChannel(const std::string &owner, int channel, bool accumulate) {
    std::lock_guard<std::mutex> lock(channelMutex);
    fakeChannels[{owner, channel}] = FakeChannel{};
    fakeChannels[{owner, channel}].accumulate = accumulate;
}
void drainChannel(const std::string &owner, int channel) {
    { std::lock_guard<std::mutex> lock(channelMutex); fakeChannels[{owner, channel}].queued = 0; }
    installedWritable(owner.c_str(), channel);
}
bool waitUntil(const std::function<bool()> &condition, int milliseconds = 5000) {
    auto until = std::chrono::steady_clock::now() + std::chrono::milliseconds(milliseconds);
    while (std::chrono::steady_clock::now() < until) {
        if (condition()) return true;
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }
    return condition();
}
std::string digestOf(const std::string &data) {
    uint8_t bytes[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.data(), (CC_LONG)data.size(), bytes);
    char text[65];
    for (int i = 0; i < 32; ++i) snprintf(text + 2 * i, 3, "%02x", bytes[i]);
    return text;
}
void sendFrame(const std::string &owner, int channel, const std::string &frame) {
    installedMessage(owner.c_str(), channel, reinterpret_cast<const uint8_t *>(frame.data()), frame.size(), true);
}
unsigned temporaryUploads() {
    unsigned count = 0;
    std::unique_ptr<DIR, decltype(&closedir)> dir(opendir((sandbox + "/uploads").c_str()), closedir);
    while (auto *entry = readdir(dir.get())) count += strncmp(entry->d_name, ".rctl-upload-", 13) == 0;
    return count;
}
std::shared_ptr<Session> sessionOf(const std::string &owner) {
    std::lock_guard<std::mutex> lock(sessionsMutex);
    auto it = sessions.find(owner);
    return it == sessions.end() ? nullptr : it->second;
}

void testTransferSessions() {
    enableFeatures({spec::Feature::OperationsV1, spec::Feature::TransferV2});
    const json scopes = {"audio.listen", "camera", "files.read", "files.write", "screen.view"};
    const std::string owner = "transfer-session";
    setCurrent(owner, true);
    configureChannel(owner, RCTL_CONTROLLER_TRANSFER, true);
    std::string content(700 * 1024 + 11, '\0');
    arc4random_buf(&content[0], content.size());
    { std::ofstream out(downloadPath, std::ios::binary | std::ios::trunc); out << content; }

    // files.open streams on the session's queue until the channel is full.
    auto opened = call(owner, scopes, "files.open", {{"path", "/var/mobile/Media/x.bin"}, {"offset", 0}});
    assert(opened.contains("result"));
    const auto &info = opened["result"];
    assert(info["size"] == content.size() && info["name"] == "download.bin" && info["transfer"].is_string());
    const uint32_t number = info["transfer_num"];
    { std::lock_guard<std::mutex> lock(device.mutex); assert(!json::parse(device.lastArguments["files.open"]).contains("offset")); }
    rctl::transfer::Receiver controller;
    controller.expect(number, rctl::transfer::Kind::Read, content.size());
    std::string received;
    size_t seen = 0;
    bool eof = false;
    for (int round = 0; round < 400 && !eof; ++round) {
        assert(waitUntil([&] {
            std::lock_guard<std::mutex> lock(channelMutex);
            auto &fake = fakeChannels[std::make_pair(owner, (int)RCTL_CONTROLLER_TRANSFER)];
            return fake.queued > rctl::transfer::queueLimit || (!fake.sent.empty() && (uint8_t(fake.sent.back().first[1]) & 1));
        }));
        std::this_thread::sleep_for(std::chrono::milliseconds(20));   // the pump stopped, not just paused
        auto frames = channelFrames(owner, RCTL_CONTROLLER_TRANSFER);
        for (; seen < frames.size(); ++seen) {
            rctl::transfer::Frame frame;
            assert(frames[seen].second);
            assert(!controller.accept(reinterpret_cast<const uint8_t *>(frames[seen].first.data()), frames[seen].first.size(),
                                      rctl::transfer::Side::Device, &frame));
            received.append(reinterpret_cast<const char *>(frame.payload), frame.length);
            eof |= frame.flags & rctl::transfer::FlagEof;
        }
        {
            std::lock_guard<std::mutex> lock(channelMutex);
            const size_t queued = fakeChannels[std::make_pair(owner, (int)RCTL_CONTROLLER_TRANSFER)].queued;
            assert(eof || queued == rctl::transfer::sendPayload + rctl::transfer::headerBytes);   // one frame, then it stops
        }
        if (!eof) drainChannel(owner, RCTL_CONTROLLER_TRANSFER);
    }
    assert(eof && received == content);
    auto status = call(owner, scopes, "transfer.status", {{"transfer", info["transfer"]}});
    assert(status["result"]["state"] == "complete");
    auto finished = call(owner, scopes, "transfer.finish", {{"transfer", info["transfer"]}});
    assert(finished["result"]["sha256"] == digestOf(content) && finished["result"]["size"] == content.size());
    assert(call(owner, scopes, "transfer.finish", {{"transfer", info["transfer"]}})["error"] == "unknown_transfer");

    // Handles stay with their session.
    configureChannel(owner, RCTL_CONTROLLER_TRANSFER, true);
    auto camera = call(owner, scopes, "capture.download", {{"kind", "camera"}});
    assert(camera.contains("result"));
    const std::string other = "transfer-other";
    setCurrent(other, true);
    assert(call(other, scopes, "transfer.status", {{"transfer", camera["result"]["transfer"]}})["error"] == "unknown_transfer");
    assert(call(other, scopes, "transfer.cancel", {{"transfer", 7}})["error"] == "unknown_transfer");
    finish(other);
    assert(call(owner, scopes, "transfer.cancel", {{"transfer", camera["result"]["transfer"]}})["result"]["ok"] == true);

    // An upload through the channel: acks, then an atomic commit.
    configureChannel(owner, RCTL_CONTROLLER_TRANSFER, false);
    const std::string upload = "upload-" + std::to_string(arc4random()) + ".bin";
    const std::string body = content.substr(0, 150000);
    auto begun = call(owner, scopes, "files.upload.begin", {{"path", "/var/mobile/Documents/" + upload}, {"size", body.size()}});
    assert(begun["result"]["offset"] == 0);
    const uint32_t uploadNumber = begun["result"]["transfer_num"];
    assert(call(owner, scopes, "files.upload.begin", {{"path", "/var/mobile/Documents/second.bin"}, {"size", 1}})["error"] == "upload_in_progress");
    for (size_t offset = 0; offset < body.size(); offset += 65536) {
        auto chunk = body.substr(offset, 65536);
        sendFrame(owner, RCTL_CONTROLLER_TRANSFER, rctl::transfer::encode(offset + chunk.size() == body.size() ? rctl::transfer::FlagEof : 0,
                                                                          uploadNumber, offset, chunk.data(), chunk.size()));
    }
    auto acks = channelFrames(owner, RCTL_CONTROLLER_TRANSFER);
    assert(acks.size() == 1 && uint8_t(acks[0].first[1]) == rctl::transfer::FlagAck);
    assert(call(owner, scopes, "files.upload.commit", {{"transfer", begun["result"]["transfer"]}, {"sha256", std::string(64, 'g')}})["error"] == "invalid_argument");
    auto committed = call(owner, scopes, "files.upload.commit", {{"transfer", begun["result"]["transfer"]}, {"sha256", digestOf(body)}});
    assert(committed["result"]["ok"] == true && committed["result"]["path"] == sandbox + "/uploads/" + upload);
    std::ifstream landed(sandbox + "/uploads/" + upload, std::ios::binary);
    assert(std::string(std::istreambuf_iterator<char>(landed), {}) == body && temporaryUploads() == 0);
    // A read handle is not an upload.
    auto read = call(owner, scopes, "screen.snapshot", json::object());
    assert(call(owner, scopes, "files.upload.cancel", {{"transfer", read["result"]["transfer"]}})["error"] == "unknown_transfer");
    assert(call(owner, scopes, "files.upload.commit", {{"transfer", read["result"]["transfer"]}, {"sha256", digestOf(body)}})["error"] == "unknown_transfer");
    finish(owner);

    // Frames for a session that never made a request name an unknown transfer.
    const std::string stranger = "transfer-stranger";
    setCurrent(stranger, true);
    sendFrame(stranger, RCTL_CONTROLLER_TRANSFER, rctl::transfer::encode(0, 3, 0, "xy", 2));
    auto reply = channelFrames(stranger, RCTL_CONTROLLER_TRANSFER);
    assert(reply.size() == 1 && uint8_t(reply[0].first[1]) == rctl::transfer::FlagError && reply[0].first.substr(16) == "unknown_transfer");
    setCurrent(stranger, false);
    std::cout << "transfer sessions: pumped download under backpressure, finish digest, handle ownership and committed upload passed\n";
}

void testRevocationMidTransfer() {
    enableFeatures({spec::Feature::OperationsV1, spec::Feature::TransferV2});
    const json scopes = {"files.read", "files.write", "screen.view"};
    const std::string owner = "transfer-revoked";
    setCurrent(owner, true);
    configureChannel(owner, RCTL_CONTROLLER_TRANSFER, true);
    handedOut.clear();
    auto download = call(owner, scopes, "files.open", {{"path", "/var/mobile/Media/x.bin"}});
    assert(download.contains("result"));
    auto upload = call(owner, scopes, "files.upload.begin", {{"path", "/var/mobile/Documents/partial.bin"}, {"size", 100}});
    sendFrame(owner, RCTL_CONTROLLER_TRANSFER, rctl::transfer::encode(0, upload["result"]["transfer_num"], 0, "half", 4));
    assert(waitUntil([&] {
        std::lock_guard<std::mutex> lock(channelMutex);
        return fakeChannels[std::make_pair(owner, (int)RCTL_CONTROLLER_TRANSFER)].queued > rctl::transfer::queueLimit;
    }));
    assert(handedOut.size() == 2 && temporaryUploads() == 1);
    // Revocation: retire the lease, then end; descriptors and the temporary file are gone.
    setCurrent(owner, false);
    assert(installedEnd(owner.c_str()));
    for (int fd : handedOut) assert(fcntl(fd, F_GETFD) == -1 && errno == EBADF);
    assert(temporaryUploads() == 0);
    const size_t sent = channelFrames(owner, RCTL_CONTROLLER_TRANSFER).size();
    drainChannel(owner, RCTL_CONTROLLER_TRANSFER);
    sendFrame(owner, RCTL_CONTROLLER_TRANSFER, rctl::transfer::encode(0, upload["result"]["transfer_num"], 4, "rest", 4));
    std::this_thread::sleep_for(std::chrono::milliseconds(50));
    assert(channelFrames(owner, RCTL_CONTROLLER_TRANSFER).size() == sent && temporaryUploads() == 0);
    std::cout << "revocation mid-transfer closes descriptors, deletes the temporary upload and stops frames\n";
}

std::string terminalOutput(const std::string &owner) {
    std::string output;
    for (const auto &frame : channelFrames(owner, RCTL_CONTROLLER_TERMINAL)) if (frame.second) output += frame.first;
    return output;
}
std::string issueToken(const std::string &owner, const json &scopes, const std::string &op, const json &args) {
    auto issued = call(owner, scopes, "confirmation.issue", {{"operation", op}, {"args", args}});
    assert(issued.contains("result"));
    return issued["result"]["token"];
}

void testTerminalSessions() {
    enableFeatures({spec::Feature::OperationsV1, spec::Feature::TerminalV1});
    const json scopes = {"screen.view", "terminal"};
    const std::string owner = "terminal-session";
    setCurrent(owner, true);
    configureChannel(owner, RCTL_CONTROLLER_TERMINAL, false);
    const unsigned shells = rctl_root_shell_count();
    const json size = {{"cols", 80}, {"rows", 24}};
    // No PTY exists until terminal.open succeeds with its token.
    assert(call(owner, scopes, "terminal.status", json::object())["result"] == json({{"open", false}, {"exit", nullptr}}));
    sendFrame(owner, RCTL_CONTROLLER_TERMINAL, "\x01" "echo early\n");
    assert(call(owner, scopes, "terminal.open", size)["error"] == "confirmation_required");
    assert(call(owner, scopes, "terminal.resize", size)["error"] == "terminal_not_open");
    auto token = issueToken(owner, scopes, "terminal.open", size);
    assert(call(owner, scopes, "terminal.open", {{"cols", 81}, {"rows", 24}, {"token", token}})["error"] == "invalid_or_expired_confirmation");
    assert(rctl_root_shell_count() == shells);
    assert(call(owner, scopes, "terminal.open", {{"cols", 80}, {"rows", 24}, {"token", token}})["result"]["ok"] == true);
    assert(call(owner, scopes, "terminal.open", {{"cols", 80}, {"rows", 24}, {"token", token}})["error"] == "invalid_or_expired_confirmation");
    assert(rctl_root_shell_count() == shells + 1);
    sendFrame(owner, RCTL_CONTROLLER_TERMINAL, "\x01" "echo hi-$((1+1))\n");
    assert(waitUntil([&] { return terminalOutput(owner).find("hi-2") != std::string::npos; }));
    assert(terminalOutput(owner).find("early") == std::string::npos);
    assert(call(owner, scopes, "terminal.resize", {{"cols", 100}, {"rows", 30}})["result"]["ok"] == true);
    sendFrame(owner, RCTL_CONTROLLER_TERMINAL, "\x01" "stty size\n");
    assert(waitUntil([&] { return terminalOutput(owner).find("30 100") != std::string::npos; }));
    for (const auto &frame : channelFrames(owner, RCTL_CONTROLLER_TERMINAL)) assert(frame.first.size() <= rctl::terminal::frameBytes);
    token = issueToken(owner, scopes, "terminal.open", size);
    assert(call(owner, scopes, "terminal.open", {{"cols", 80}, {"rows", 24}, {"token", token}})["error"] == "terminal_already_open");
    assert(call(owner, scopes, "terminal.status", json::object())["result"]["open"] == true);
    assert(call(owner, scopes, "terminal.close", json::object())["result"]["ok"] == true);
    // Closing hangs the shell up: it ends by the signal (exit null) or exits
    // on the hangup itself; either way it is reaped and reported once.
    auto closedStatus = call(owner, scopes, "terminal.status", json::object())["result"];
    assert(closedStatus["open"] == false && (closedStatus["exit"].is_null() || closedStatus["exit"].is_number_integer()));
    auto frames = channelFrames(owner, RCTL_CONTROLLER_TERMINAL);
    assert(!frames.back().second && json::parse(frames.back().first) == json({{"v", 1}, {"exit", closedStatus["exit"]}}));
    assert(rctl_root_shell_count() == shells);

    // Without the terminal scope there is no PTY object at all.
    const std::string viewer = "terminal-viewer";
    setCurrent(viewer, true);
    assert(call(viewer, {"screen.view"}, "terminal.status", json::object())["error"] == "permission_denied");
    assert(!sessionOf(viewer)->terminal);
    finish(viewer);

    // Revocation mid-PTY hangs up and reaps the exact shell.
    token = issueToken(owner, scopes, "terminal.open", size);
    assert(call(owner, scopes, "terminal.open", {{"cols", 80}, {"rows", 24}, {"token", token}})["result"]["ok"] == true);
    const pid_t shell = sessionOf(owner)->terminal->shell();
    assert(shell > 0 && kill(shell, 0) == 0);
    sendFrame(owner, RCTL_CONTROLLER_TERMINAL, "\x01" "echo ready\n");
    assert(waitUntil([&] { return terminalOutput(owner).find("ready") != std::string::npos; }));
    setCurrent(owner, false);
    assert(installedEnd(owner.c_str()));
    assert(kill(shell, 0) == -1 && errno == ESRCH);
    assert(rctl_root_shell_count() == shells && !sessionOf(owner));
    std::cout << "terminal sessions: token-gated open, frames, resize, close, scope and revocation mid-PTY passed\n";
}


// --- Review round 1 -------------------------------------------------------------

// A ~48 KB request nested ~24,000 deep is refused before it is parsed, also
// when it targets confirmation (whose arguments used to be copied and
// serialized). Run from a dispatch worker with its 512 KiB stack, as in rctld.
void testDeepNesting() {
    enableFeatures({spec::Feature::OperationsV1, spec::Feature::TransferV2});
    const std::string owner = "deep";
    setCurrent(owner, true);
    const json scopes = {"screen.view", "system.destructive"};
    const std::string open(24000, '['), close(24000, ']');
    const std::vector<std::string> bodies = {
        "{\"id\":7,\"op\":\"confirmation.issue\",\"args\":{\"operation\":\"system.respring\",\"args\":{\"z\":" + open + close + "}}}",
        "{\"id\":8,\"op\":\"device.info\",\"args\":{\"z\":" + open + close + "}}",
        "{\"id\":9,\"op\":\"system.respring\",\"args\":{\"token\":\"x\",\"z\":" + open + close + "}}",
        // Brackets inside strings do not count; 17 levels do.
        "{\"id\":10,\"op\":\"device.info\",\"args\":{\"z\":\"" + std::string(2000, '[') + "\",\"y\":" + std::string(15, '[') + std::string(15, ']') + "}}",
    };
    for (const auto &body : bodies) assert(body.size() <= spec::requestBytes);
    struct Context { const std::vector<std::string> *bodies; const json *scopes; const std::string *owner; std::vector<json> replies; } context{&bodies, &scopes, &owner, {}};
    dispatch_sync_f(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), &context, [](void *raw) {
        auto &c = *static_cast<Context *>(raw);
        for (const auto &body : *c.bodies) c.replies.push_back(send(*c.owner, *c.scopes, body));
    });
    for (const auto &reply : context.replies) assert(reply == json({{"error", "invalid_request"}}));
    // At the limit (16 levels) a request is served and the extra field ignored.
    auto served = send(owner, scopes, "{\"id\":11,\"op\":\"device.info\",\"args\":{\"y\":" + std::string(14, '[') + std::string(14, ']') + "}}");
    assert(served["id"] == 11 && served.contains("result"));
    assert(deviceCalls(owner) == 1);
    assert(rctl::ops::nestingWithin("{\"a\":\"\\\"[[[\"}", 12, 1) && !rctl::ops::nestingWithin("[[", 2, 1));
    finish(owner);
    std::cout << "deep nesting refused before parsing on a dispatch worker (confirmation, plain and token paths)\n";
}

// The lease retires between request()'s check and the session's creation; the
// bridge's end() has already found nothing. The fresh session is withdrawn
// instead of leaking a queue and a session slot.
void testStaleSessionCreation() {
    enableFeatures({spec::Feature::OperationsV1});
    const std::string owner = "stale-creation";
    { std::lock_guard<std::mutex> lock(currentMutex); retiringAfter[owner] = 1; }
    assert(installedEnd(owner.c_str()));   // end() ran first and found no session
    auto reply = call(owner, {"screen.view"}, "device.info", json::object(), 12);
    assert(reply["error"] == "access_ended" && reply["id"] == 12);
    assert(!sessionOf(owner) && deviceCalls(owner) == 0);
    { std::lock_guard<std::mutex> lock(currentMutex); retiringAfter.erase(owner); }
    std::cout << "a session created after retirement is withdrawn, not leaked\n";
}

// Revocation tells the device to stop waiting work before draining it.
void testCancelBeforeDrain() {
    enableFeatures({spec::Feature::OperationsV1, spec::Feature::TransferV2});
    const std::string owner = "cancel-first";
    setCurrent(owner, true);
    { std::lock_guard<std::mutex> lock(device.mutex); device.cancelReleases = true; device.cancels = 0; }
    setBlocking(true);
    PendingReply still;
    sendAsync(owner, {"camera", "screen.view"}, json{{"id", 13}, {"op", "camera.snapshot"}, {"args", json::object()}}.dump(), still);
    waitBlocked(1);
    setCurrent(owner, false);
    const auto started = std::chrono::steady_clock::now();
    assert(installedEnd(owner.c_str()));
    assert(std::chrono::steady_clock::now() - started < std::chrono::milliseconds(700));
    assert(still.wait()["error"] == "access_ended");
    { std::lock_guard<std::mutex> lock(device.mutex); assert(device.cancels == 1); device.cancelReleases = false; }
    assert(sessionEnds(owner) == 1 && !sessionOf(owner));
    std::cout << "session.cancel reaches the device before the drain\n";
}

// With a relay-attested identity the camera PeerConnection records: the
// recording belongs to the controller principal, and the same controller's
// screen PeerConnection exports it. Exporting stays on the screen side.
void testIdentifiedCameraSession() {
    enableFeatures({spec::Feature::OperationsV1, spec::Feature::TransferV2});
    const std::string camera = "identified-camera", screen = "identified-screen";
    {
        std::lock_guard<std::mutex> lock(currentMutex);
        cameraOwners.insert(camera);
        principalOwners[camera] = principalOwners[screen] = "controller-id:ctl_test/2";
    }
    setCurrent(camera, true);
    setCurrent(screen, true);
    const json scopes = {"audio.listen", "camera", "screen.view"};
    for (const char *op : {"camera.record.start", "camera.record.status", "camera.record.stop",
                           "audio.record.start", "audio.record.status", "audio.record.stop"})
        assert(call(camera, scopes, op, json::object()).contains("result"));
    assert(deviceCalls(camera) == 6);
    // Listening still needs this session's own packet channels, and export the
    // transfer channel the camera PeerConnection does not have.
    assert(call(camera, scopes, "audio.playback.start", json::object())["error"] == "operation_unavailable");
    assert(call(camera, scopes, "capture.download", {{"kind", "camera"}})["error"] == "operation_unavailable");
    assert(call(screen, scopes, "capture.download", {{"kind", "camera"}}).contains("result"));
    assert(deviceCalls(screen, "capture.download") == 1);
    // The scope still decides: identity adds no authority.
    const std::string viewer = "identified-viewer";
    { std::lock_guard<std::mutex> lock(currentMutex); cameraOwners.insert(viewer); principalOwners[viewer] = "controller-id:ctl_test/2"; }
    setCurrent(viewer, true);
    assert(call(viewer, {"screen.view"}, "camera.record.start", json::object(), 2)["error"] == "permission_denied");
    finish(camera);
    finish(screen);
    finish(viewer);
    {
        std::lock_guard<std::mutex> lock(currentMutex);
        for (const auto &owner : {camera, viewer}) cameraOwners.erase(owner);
        for (const auto &owner : {camera, screen, viewer}) principalOwners.erase(owner);
    }
    std::cout << "identified camera session records; export stays on the screen session\n";
}

// A session no request reached still ends on the device: it may be the last
// session of a controller principal whose other session took camera control
// or recorded.
void testEndWithoutRequests() {
    enableFeatures({spec::Feature::OperationsV1});
    const std::string owner = "quiet-sibling";
    assert(!sessionOf(owner));
    assert(installedEnd(owner.c_str()) && sessionEnds(owner) == 1);
    { std::lock_guard<std::mutex> lock(device.mutex); device.failSessionEndFor = owner; }
    assert(!installedEnd(owner.c_str()));   // an unconfirmed release stays pending
    { std::lock_guard<std::mutex> lock(device.mutex); device.failSessionEndFor.clear(); }
    assert(installedEnd(owner.c_str()) && sessionEnds(owner) == 3);
    std::cout << "a session without requests still releases on the device\n";
}

// A camera PeerConnection session has controller-operations only: transfer and
// terminal operations are unavailable there, the rest is the same dispatcher.
void testCameraSession() {
    enableFeatures({spec::Feature::OperationsV1, spec::Feature::TransferV2, spec::Feature::TerminalV1});
    const std::string owner = "camera-pc";
    { std::lock_guard<std::mutex> lock(currentMutex); cameraOwners.insert(owner); }
    setCurrent(owner, true);
    const json scopes = {"audio.listen", "camera", "files.read", "screen.view", "terminal"};
    assert(call(owner, scopes, "camera.live.status", json::object()).contains("result"));
    assert(call(owner, scopes, "camera.live.position", {{"position", "front"}}).contains("result"));
    assert(call(owner, scopes, "device.info", json::object()).contains("result"));
    // No audio/room-mic channel to deliver packets, no transfer channel to
    // export a recording: those starts are unavailable here, stops are not.
    for (const char *op : {"audio.playback.start", "audio.microphone.start", "audio.record.start", "audio.record.status",
                           "camera.record.start", "camera.record.stop", "camera.record.discard", "camera.record.status"})
        assert(call(owner, scopes, op, json::object())["error"] == "operation_unavailable");
    assert(call(owner, scopes, "audio.playback.stop", json::object()).contains("result"));
    assert(call(owner, scopes, "files.open", {{"path", "/var/mobile/Media/a.jpg"}})["error"] == "operation_unavailable");
    assert(call(owner, scopes, "camera.snapshot", json::object())["error"] == "operation_unavailable");
    assert(call(owner, scopes, "transfer.status", {{"transfer", "x"}})["error"] == "operation_unavailable");
    assert(call(owner, scopes, "terminal.status", json::object())["error"] == "operation_unavailable");
    assert(call(owner, scopes, "confirmation.issue", {{"operation", "terminal.open"}, {"args", {{"cols", 80}, {"rows", 24}}}})["error"] == "operation_unavailable");
    assert(!sessionOf(owner)->terminal && deviceCalls(owner) == 4);
    finish(owner);
    { std::lock_guard<std::mutex> lock(currentMutex); cameraOwners.erase(owner); }
    std::cout << "camera session: operations served; transfer, terminal, listen starts and recordings unavailable\n";
}

// Frames for a session without transfers are answered only while the peer reads.
void testStrangerFloodBound() {
    const std::string stranger = "flood-stranger";
    setCurrent(stranger, true);
    configureChannel(stranger, RCTL_CONTROLLER_TRANSFER, true);
    const auto frame = rctl::transfer::encode(0, 3, 0, "xy", 2);
    for (int i = 0; i < 20000; ++i) sendFrame(stranger, RCTL_CONTROLLER_TRANSFER, frame);
    const auto sent = channelFrames(stranger, RCTL_CONTROLLER_TRANSFER).size();
    assert(sent > 0 && sent * (16 + 16) <= rctl::transfer::controlQueueLimit + 64);
    setCurrent(stranger, false);
    std::cout << "unknown-transfer replies stop at the control bound: " << sent << " of 20000\n";
}

// --- Stage 2: the controller closes its transfer or terminal channel ------------

// The iOS app closes both channels on a peer it keeps during a screen/camera
// handover. Their resources are released at once, not when the PeerConnection
// ends: every descriptor, read slot and partial upload of controller-transfer,
// and the PTY of controller-terminal. The channel is not reopened within the
// session (the device is the only offerer), so its operations then answer
// operation_unavailable; a new session (the next peer) has its own.
void testTransferChannelClosed() {
    enableFeatures({spec::Feature::OperationsV1, spec::Feature::TransferV2});
    const json scopes = {"files.read", "files.write", "screen.view"};
    const std::string owner = "transfer-channel-closed";
    setCurrent(owner, true);
    configureChannel(owner, RCTL_CONTROLLER_TRANSFER, true);   // nothing drains: reads stay open
    handedOut.clear();
    std::vector<json> reads;
    for (int i = 0; i < 4; ++i) {
        auto opened = call(owner, scopes, "files.open", {{"path", "/var/mobile/Media/x.bin"}});
        assert(opened.contains("result"));
        reads.push_back(opened["result"]);
    }
    assert(call(owner, scopes, "files.open", {{"path", "/var/mobile/Media/x.bin"}})["error"] == "transfer_limit");
    auto upload = call(owner, scopes, "files.upload.begin", {{"path", "/var/mobile/Documents/closed.bin"}, {"size", 100}});
    sendFrame(owner, RCTL_CONTROLLER_TRANSFER, rctl::transfer::encode(0, upload["result"]["transfer_num"], 0, "half", 4));
    assert(handedOut.size() == 6 && temporaryUploads() == 1);   // the refused fifth read handed one out too, closed at once
    installedClosed(owner.c_str(), RCTL_CONTROLLER_TRANSFER);
    installedClosed(owner.c_str(), RCTL_CONTROLLER_TRANSFER);   // a repeated close is harmless
    assert(waitUntil([&] {
        for (int fd : handedOut) if (fcntl(fd, F_GETFD) != -1) return false;
        return temporaryUploads() == 0 && sessionOf(owner)->transfers.openDescriptors() == 0;
    }));
    assert(call(owner, scopes, "files.open", {{"path", "/var/mobile/Media/x.bin"}})["error"] == "operation_unavailable");
    assert(call(owner, scopes, "transfer.status", {{"transfer", reads[0]["transfer"]}})["error"] == "operation_unavailable");
    assert(call(owner, scopes, "files.upload.commit", {{"transfer", upload["result"]["transfer"]}, {"sha256", std::string(64, 'a')}})["error"] == "operation_unavailable");
    assert(call(owner, scopes, "device.info", json::object()).contains("result"));   // the session itself goes on
    finish(owner);   // session end releases nothing twice

    // The handover's new peer is a new session with its own four reads.
    const std::string next = "transfer-channel-next";
    setCurrent(next, true);
    configureChannel(next, RCTL_CONTROLLER_TRANSFER, true);
    for (int i = 0; i < 4; ++i) assert(call(next, scopes, "files.open", {{"path", "/var/mobile/Media/x.bin"}}).contains("result"));
    finish(next);

    // A channel closed before the dispatcher first saw the session never
    // serves: nothing reaches the device.
    const std::string early = "transfer-channel-closed-early";
    { std::lock_guard<std::mutex> lock(currentMutex); transferClosedOwners.insert(early); }
    setCurrent(early, true);
    assert(call(early, scopes, "files.open", {{"path", "/var/mobile/Media/x.bin"}})["error"] == "operation_unavailable");
    assert(deviceCalls(early) == 0);
    finish(early);
    std::cout << "controller-transfer closed: descriptors, read slots and the partial upload freed at once; refused afterwards\n";
}

void testTerminalChannelClosed() {
    enableFeatures({spec::Feature::OperationsV1, spec::Feature::TerminalV1});
    const json scopes = {"screen.view", "terminal"};
    const json size = {{"cols", 80}, {"rows", 24}};
    const unsigned shells = rctl_root_shell_count();
    const std::string owner = "terminal-channel-closed";
    setCurrent(owner, true);
    configureChannel(owner, RCTL_CONTROLLER_TERMINAL, false);
    auto token = issueToken(owner, scopes, "terminal.open", size);
    assert(call(owner, scopes, "terminal.open", {{"cols", 80}, {"rows", 24}, {"token", token}})["result"]["ok"] == true);
    const pid_t shell = sessionOf(owner)->terminal->shell();
    assert(shell > 0 && kill(shell, 0) == 0 && rctl_root_shell_count() == shells + 1);
    installedClosed(owner.c_str(), RCTL_CONTROLLER_TERMINAL);
    assert(waitUntil([&] { return kill(shell, 0) == -1 && errno == ESRCH && rctl_root_shell_count() == shells; }));
    assert(call(owner, scopes, "terminal.status", json::object())["error"] == "operation_unavailable");
    assert(call(owner, scopes, "confirmation.issue", {{"operation", "terminal.open"}, {"args", size}})["error"] == "operation_unavailable");
    assert(!strcmp(sessionOf(owner)->terminal->open(80, 24), "operation_unavailable"));   // even past the dispatcher
    assert(rctl_root_shell_count() == shells);
    finish(owner);

    // A close racing the session end: both release, neither twice, no crash.
    const std::string racing = "terminal-channel-racing";
    setCurrent(racing, true);
    configureChannel(racing, RCTL_CONTROLLER_TERMINAL, false);
    token = issueToken(racing, scopes, "terminal.open", size);
    assert(call(racing, scopes, "terminal.open", {{"cols", 80}, {"rows", 24}, {"token", token}})["result"]["ok"] == true);
    const pid_t racingShell = sessionOf(racing)->terminal->shell();
    installedClosed(racing.c_str(), RCTL_CONTROLLER_TERMINAL);
    setCurrent(racing, false);
    assert(installedEnd(racing.c_str()));
    assert(waitUntil([&] { return kill(racingShell, 0) == -1 && errno == ESRCH && rctl_root_shell_count() == shells; }));
    std::cout << "controller-terminal closed: the shell is hung up and reaped at once, never reopened; a racing session end is safe\n";
}

// Regression: channel close racing between the bridge channels snapshot and
// sessionFor() insertion, for both first and concurrent requests, and early
// closes before any operations request.
void testChannelCloseCreationRaces() {
    enableFeatures({spec::Feature::OperationsV1, spec::Feature::TransferV2, spec::Feature::TerminalV1});
    const json scopes = {"files.read", "files.write", "screen.view", "terminal"};

    // 1. Transfer channel closes between snapshot and sessionFor() insertion
    // (notification arrives while sessions has no entry yet; snapshot is stale).
    {
        const std::string owner = "race-transfer-notify";
        setCurrent(owner, true);
        handedOut.clear();
        bool fired = false;
        {
            std::lock_guard<std::mutex> lock(currentMutex);
            onChannelsSnapshotHook = [&](const char *id) {
                if (owner != id || fired) return;
                fired = true;
                installedClosed(id, RCTL_CONTROLLER_TRANSFER);
                std::lock_guard<std::mutex> lk(currentMutex);
                transferClosedOwners.insert(owner);
            };
        }
        auto reply = call(owner, scopes, "files.open", {{"path", "/var/mobile/Media/x.bin"}});
        {
            std::lock_guard<std::mutex> lock(currentMutex);
            onChannelsSnapshotHook = nullptr;
            transferClosedOwners.erase(owner);
        }
        assert(fired && reply["error"] == "operation_unavailable");
        assert(deviceCalls(owner) == 0 && handedOut.empty());
        assert(sessionOf(owner) && !sessionOf(owner)->carries(RCTL_CONTROLLER_TRANSFER));
        assert(call(owner, scopes, "device.info", json::object()).contains("result"));
        finish(owner);
    }

    // 2. Terminal channel closes between snapshot and sessionFor() insertion:
    // no Terminal object is created and terminal operations are refused.
    {
        const std::string owner = "race-terminal-notify";
        setCurrent(owner, true);
        bool fired = false;
        {
            std::lock_guard<std::mutex> lock(currentMutex);
            onChannelsSnapshotHook = [&](const char *id) {
                if (owner != id || fired) return;
                fired = true;
                installedClosed(id, RCTL_CONTROLLER_TERMINAL);
                std::lock_guard<std::mutex> lk(currentMutex);
                terminalClosedOwners.insert(owner);
            };
        }
        auto reply = call(owner, scopes, "terminal.status", json::object());
        {
            std::lock_guard<std::mutex> lock(currentMutex);
            onChannelsSnapshotHook = nullptr;
            terminalClosedOwners.erase(owner);
        }
        assert(fired && reply["error"] == "operation_unavailable");
        assert(sessionOf(owner) && !sessionOf(owner)->terminal && !sessionOf(owner)->carries(RCTL_CONTROLLER_TERMINAL));
        finish(owner);
    }

    // 3. Bridge mask drops transfer/terminal after snapshot WITHOUT
    // channelClosed having acquired sessionsMutex yet, while a CONCURRENT
    // request arrives right after sessionFor() inserts the session and before
    // the creator finishes post-insertion verification. Neither the first nor
    // the concurrent request may use the stale channel.
    {
        const std::string owner = "race-concurrent-stale";
        setCurrent(owner, true);
        handedOut.clear();
        std::mutex syncMutex;
        std::condition_variable syncCv;
        std::thread::id creatorThread;
        unsigned creatorChecks = 0;
        bool flipped = false, creatorParked = false, releaseCreator = false;
        {
            std::lock_guard<std::mutex> lock(currentMutex);
            onChannelsSnapshotHook = [&](const char *id) {
                if (owner != id) return;
                std::lock_guard<std::mutex> lock(syncMutex);
                if (flipped) return;
                flipped = true;
                std::lock_guard<std::mutex> lk(currentMutex);
                transferClosedOwners.insert(owner);
                terminalClosedOwners.insert(owner);
            };
            onOperationsCurrentHook = [&](const char *id) {
                if (owner != id) return;
                std::unique_lock<std::mutex> lock(syncMutex);
                if (std::this_thread::get_id() != creatorThread) return;
                if (++creatorChecks == 2) {
                    // Creator already inserted the session in sessionFor() and
                    // is in its post-insertion verification check; park it so
                    // the concurrent request runs before the creator finishes.
                    creatorParked = true;
                    syncCv.notify_all();
                    syncCv.wait(lock, [&] { return releaseCreator; });
                }
            };
        }
        json firstReply, secondReply;
        std::thread t1([&] {
            {
                std::lock_guard<std::mutex> lock(syncMutex);
                creatorThread = std::this_thread::get_id();
                syncCv.notify_all();
            }
            firstReply = call(owner, scopes, "files.open", {{"path", "/var/mobile/Media/x.bin"}}, 41);
        });
        {
            std::unique_lock<std::mutex> lock(syncMutex);
            syncCv.wait(lock, [&] { return creatorParked; });
        }
        // Session is published in `sessions` with the stale snapshot, and
        // creator is still parked before applyClosedChannels().
        assert(sessionOf(owner) != nullptr);
        secondReply = call(owner, scopes, "files.open", {{"path", "/var/mobile/Media/x.bin"}}, 42);
        auto thirdReply = call(owner, scopes, "terminal.status", json::object(), 43);
        {
            std::lock_guard<std::mutex> lock(syncMutex);
            releaseCreator = true;
            syncCv.notify_all();
        }
        t1.join();
        {
            std::lock_guard<std::mutex> lock(currentMutex);
            onChannelsSnapshotHook = nullptr;
            onOperationsCurrentHook = nullptr;
            transferClosedOwners.erase(owner);
            terminalClosedOwners.erase(owner);
        }
        assert(firstReply["id"] == 41 && firstReply["error"] == "operation_unavailable");
        assert(secondReply["id"] == 42 && secondReply["error"] == "operation_unavailable");
        assert(thirdReply["id"] == 43 && thirdReply["error"] == "operation_unavailable");
        assert(deviceCalls(owner) == 0 && handedOut.empty());
        assert(sessionOf(owner) && !sessionOf(owner)->carries(RCTL_CONTROLLER_TRANSFER) &&
               !sessionOf(owner)->carries(RCTL_CONTROLLER_TERMINAL));
        // Terminal constructed from the stale mask must also be retired.
        assert(waitUntil([&] {
            auto s = sessionOf(owner);
            return s && (!s->terminal || !strcmp(s->terminal->open(80, 24), "operation_unavailable"));
        }));
        finish(owner);
    }

    // 4. Early channelClosed before any request is preserved even if the fake
    // bridge mask was not updated, and end() without requests clears it cleanly.
    {
        const std::string cbOnly = "race-early-cb-only";
        setCurrent(cbOnly, true);
        installedClosed(cbOnly.c_str(), RCTL_CONTROLLER_TRANSFER);
        assert(call(cbOnly, scopes, "files.open", {{"path", "/var/mobile/Media/x.bin"}})["error"] == "operation_unavailable");
        assert(deviceCalls(cbOnly) == 0);
        assert(call(cbOnly, scopes, "device.info", json::object()).contains("result"));
        finish(cbOnly);

        const std::string neverUsed = "race-early-never-used";
        installedClosed(neverUsed.c_str(), RCTL_CONTROLLER_TRANSFER);
        installedClosed(neverUsed.c_str(), RCTL_CONTROLLER_TERMINAL);
        {
            std::lock_guard<std::mutex> lock(sessionsMutex);
            assert(closedBeforeSession.count(neverUsed) == 1);
        }
        assert(installedEnd(neverUsed.c_str()));
        {
            std::lock_guard<std::mutex> lock(sessionsMutex);
            assert(closedBeforeSession.count(neverUsed) == 0);
        }
    }

    // 5. Transfer channel closes while files.open is in flight inside the
    // device adapter: descriptor is closed immediately instead of opening a
    // transfer on the dead channel.
    {
        const std::string owner = "race-close-mid-device";
        setCurrent(owner, true);
        configureChannel(owner, RCTL_CONTROLLER_TRANSFER, true);
        handedOut.clear();
        setBlocking(true);
        PendingReply reply;
        sendAsync(owner, scopes, json{{"id", 51}, {"op", "files.open"}, {"args", {{"path", "/var/mobile/Media/x.bin"}}}}.dump(), reply);
        waitBlocked(1);
        installedClosed(owner.c_str(), RCTL_CONTROLLER_TRANSFER);
        setBlocking(false);
        auto result = reply.wait();
        assert(result["id"] == 51 && result["error"] == "operation_unavailable");
        assert(handedOut.size() == 1 && fcntl(handedOut[0], F_GETFD) == -1 && errno == EBADF);
        assert(sessionOf(owner)->transfers.openDescriptors() == 0);
        finish(owner);
    }

    std::cout << "channel-close creation races: first, concurrent, early-callback and mid-device closes never use a stale channel\n";
}

void testMediaBrowseQueryAndControlFileNames() {
    const std::string owner = "media-query-and-files";
    setCurrent(owner, true);
    enableFeatures({spec::Feature::OperationsV1, spec::Feature::TransferV2});
    // media.browse accepts optional trimmed q and boolean refresh, rejects control chars & non-bool refresh.
    {
        auto ok = send(owner, {"files.read"}, R"({"id":1,"op":"media.browse","args":{"type":"video","cursor":0,"q":"  clip  ","refresh":true}})");
        assert(ok["id"] == 1 && ok.contains("result"));
        json recorded;
        {
            std::lock_guard<std::mutex> lock(device.mutex);
            recorded = json::parse(device.lastArguments.at("media.browse"));
        }
        assert(recorded.value("q", "") == "clip");
        assert(recorded.value("refresh", false) == true);
        auto badCtrl = send(owner, {"files.read"}, R"({"id":2,"op":"media.browse","args":{"q":"bad\nname"}})");
        assert(badCtrl["id"] == 2 && badCtrl["error"] == "invalid_argument");
        auto badRefresh = send(owner, {"files.read"}, R"({"id":3,"op":"media.browse","args":{"refresh":"yes"}})");
        assert(badRefresh["id"] == 3 && badRefresh["error"] == "invalid_argument");
        finish(owner);
    }
    // files.list omits filenames with ASCII control characters (e.g. Icon\r).
    {
        const std::string dir = sandbox + "/ctrl-names";
        mkdir(dir.c_str(), 0700);
        { std::ofstream out(dir + "/Icon\r"); out << "x"; }
        { std::ofstream out(dir + "/normal.txt"); out << "ok"; }
        json listed;
        assert(rctl::files::list(dir, 0, listed) == nullptr);
        assert(listed["items"].size() == 1 && listed["items"][0]["name"] == "normal.txt");
    }
    std::cout << "media.browse q/refresh normalization and files.list control-char filtering passed\n";
}

} // namespace

int main(int argc, char **argv) {
    char base[] = "/tmp/rctl-controller-dispatcher.XXXXXX";
    assert(mkdtemp(base));
    char resolved[PATH_MAX];
    assert(realpath(base, resolved));
    sandbox = resolved;
    downloadPath = sandbox + "/download.bin";
    { std::ofstream out(downloadPath); out << "download"; }
    mkdir((sandbox + "/uploads").c_str(), 0700);
    // The fixtures' /var/mobile/Documents lives in the sandbox (devicePath);
    // it is user data there as on the device.
    rctl::files::setUserAreaRootsForTesting({"/var/mobile", "/private/var/mobile", sandbox + "/Documents"});
    signal(SIGPIPE, SIG_IGN);
    rctl_controller_dispatcher_init(fakeDeviceAction);
    assert(installedRequest && installedEnd && installedMessage && installedWritable && installedClosed);
    testConfirmationSlot();
    testScopeTable();
    testEnvelopeAndValidation();
    testAdmission();
    testLeaseAndDrain();
    testGoldenCases(argc > 1 ? argv[1] : "protocol/fixtures/controller-operations-v1.json");
    testTransferSessions();
    testRevocationMidTransfer();
    testTerminalSessions();
    testDeepNesting();
    testStaleSessionCreation();
    testCancelBeforeDrain();
    testCameraSession();
    testIdentifiedCameraSession();
    testEndWithoutRequests();
    testStrangerFloodBound();
    testTransferChannelClosed();
    testTerminalChannelClosed();
    testChannelCloseCreationRaces();
    testMediaBrowseQueryAndControlFileNames();
    (void)system(("rm -rf '" + sandbox + "'").c_str());
    std::cout << "controller dispatcher tests passed\n";
    return 0;
}
