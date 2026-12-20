// Native controller operations dispatcher (protocol/controller-operations-v1.md).
//
// The bridge hands every message of a session's `controller-operations`
// DataChannel here with the relay-asserted scopes. This file owns envelope
// parsing, admission, authorization against the generated scope table,
// argument validation and confirmation tokens. Device effects live in the
// daemon adapter; nothing here touches the device before a request is
// authorized and valid. Guest sessions never reach this code.
//
// Each session also owns its transfer engine (controller-transfer v2: the
// descriptors the adapter opened, temporary uploads) and, with the `terminal`
// scope, its PTY (controller-terminal v1). Both are released when the session
// ends, before retirement is confirmed.
#include "net/ControllerDispatcher.h"
#include <streambuf>
#include "net/OperationDispatch.h"
#include "net/ControllerTerminal.h"
#include "net/ControllerTransfer.h"
#include "protocol/ControllerOperations.generated.h"
#include "security/ControllerFiles.h"
#include <dispatch/dispatch.h>
#include <nlohmann/json.hpp>
#include <atomic>
#include <cctype>
#include <cmath>
#include <cstring>
#include <map>
#include <memory>
#include <mutex>
#include <set>
#include <stdexcept>
#include <string>
#include <string_view>
#include <unordered_map>
#include <unistd.h>

namespace {
using json = nlohmann::json;
namespace spec = rctl::controller;

constexpr unsigned kDeviceInFlight = 24;   // all controller sessions together
constexpr size_t kSessionLimit = 64;
constexpr auto kDrainTimeout = std::chrono::milliseconds(1500);
constexpr uint64_t kMaxSafeInteger = 9007199254740991ULL;

rctl_controller_device_action deviceAction = nullptr;
double (*clock)() = rctl::ops::continuousSeconds;
const char *(*writeClassifier)(const std::string &, bool &) = rctl::files::classifyWrite;
// Features served by this device. rctl_controller_dispatcher_init enables all
// three once the bridge channels are wired; until then transfer and terminal
// operations answer operation_unavailable. A session also needs the feature's
// channel: the camera PeerConnection carries controller-operations only.
unsigned featureMask = 1u << unsigned(spec::Feature::OperationsV1);
std::atomic<unsigned> deviceInFlight{0};

struct OperationError : std::runtime_error { using std::runtime_error::runtime_error; };
[[noreturn]] void fail(const char *code) { throw OperationError(code); }

const std::set<std::string_view> &errorVocabulary() {
    static const std::set<std::string_view> errors(std::begin(spec::errors), std::end(spec::errors));
    return errors;
}
// Replies carry contract codes only; anything else a native path produces is
// reported as a generic failure instead of leaking internal text.
std::string contractError(const std::string &code) {
    return errorVocabulary().count(code) ? code : std::string("operation_failed");
}

const spec::Operation *findOperation(std::string_view name) {
    static const std::unordered_map<std::string_view, const spec::Operation *> table = [] {
        std::unordered_map<std::string_view, const spec::Operation *> result;
        for (const auto &operation : spec::operations) result.emplace(operation.name, &operation);
        return result;
    }();
    auto it = table.find(name);
    return it == table.end() ? nullptr : it->second;
}
bool available(spec::Feature feature) { return featureMask & (1u << unsigned(feature)); }

// The session's controller-transfer / controller-terminal channel in the
// bridge, addressed by owner; sends are fenced by the session lease there.
struct TransferSink : rctl::transfer::Sink {
    std::string owner;
    explicit TransferSink(std::string value) : owner(std::move(value)) {}
    size_t buffered() override { return rctl_webrtc_controller_channel_buffered(owner.c_str(), RCTL_CONTROLLER_TRANSFER); }
    bool send(const std::string &frame) override {
        return rctl_webrtc_controller_channel_send(owner.c_str(), RCTL_CONTROLLER_TRANSFER, frame.data(), frame.size(), true);
    }
};
struct TerminalSink : rctl::terminal::Sink {
    std::string owner;
    explicit TerminalSink(std::string value) : owner(std::move(value)) {}
    size_t buffered() override { return rctl_webrtc_controller_channel_buffered(owner.c_str(), RCTL_CONTROLLER_TERMINAL); }
    bool send(const void *data, size_t length, bool binary) override {
        return rctl_webrtc_controller_channel_send(owner.c_str(), RCTL_CONTROLLER_TERMINAL, data, length, binary);
    }
};

struct Session : rctl::ops::RequestGate {
    std::string owner;
    std::set<std::string> scopes;
    unsigned channels = 0;   // 1 << RCTL_CONTROLLER_*, fixed when the session is created
    // Channels the controller has closed. The device is the only offerer and
    // does not renegotiate, so a closed channel stays closed for the session.
    std::atomic<unsigned> closedChannels{0};
    // True once post-insertion lease and channel checks have reconciled any
    // retirement or channel close that raced session creation.
    std::atomic<bool> verified{false};
    // The relay attested the controller's identity: its screen and camera
    // sessions share one principal, which owns camera control and recordings.
    bool identified = false;
    std::mutex state;                 // rate window and confirmation slot
    rctl::ops::RateWindow rate;
    rctl::ops::ConfirmationSlot confirmation;
    rctl::transfer::Engine transfers;
    std::unique_ptr<TransferSink> transferSink;
    dispatch_queue_t pumpQueue = nullptr;   // serial: one pump per session at a time
    std::atomic<bool> pumpQueued{false};
    std::shared_ptr<rctl::terminal::Terminal> terminal;   // only with the terminal scope
    bool has(std::string_view scope) const { return scopes.count(std::string(scope)) != 0; }
    bool carries(int channel) const {
        return (channels & ~closedChannels.load(std::memory_order_acquire)) & (1u << channel);
    }
    // The device serves the feature and this PeerConnection has its channel.
    bool serves(spec::Feature feature) const {
        if (!available(feature)) return false;
        if (feature == spec::Feature::TransferV2) return carries(RCTL_CONTROLLER_TRANSFER);
        if (feature == spec::Feature::TerminalV1) return carries(RCTL_CONTROLLER_TERMINAL) && has("terminal");
        return true;
    }
    ~Session() { if (pumpQueue) dispatch_release(pumpQueue); }
};
std::mutex sessionsMutex;
std::map<std::string, std::shared_ptr<Session>> sessions;
// Channel closes reported before the session's first operations request (or
// racing between the channels snapshot and sessionFor insertion). Consumed on
// creation or cleared in end(); bounded to the bridge's leased-session cap.
constexpr size_t kPendingClosedLimit = 512;
std::map<std::string, unsigned> closedBeforeSession;

// --- Envelope -----------------------------------------------------------------

struct Envelope {
    uint64_t id = 0;
    std::string op;
    json args;
};

// The id is recorded as soon as it is valid, so later envelope errors still
// correlate. Errors before a valid id are sent without one, also for a body
// nested deeper than the contract allows: it is refused before it is parsed,
// so no request value can recurse deeply when it is compared or serialized.
const char *parseEnvelope(const char *body, size_t length, Envelope &out) {
    if (!rctl::ops::nestingWithin(body, length, spec::requestDepth)) return "invalid_request";
    json message = json::parse(body, body + length, nullptr, false);
    if (message.is_discarded() || !message.is_object()) return "invalid_request";
    auto id = message.find("id");
    if (id == message.end() || !id->is_number_integer()) return "invalid_request";
    if (id->is_number_unsigned() ? id->get<uint64_t>() > kMaxSafeInteger : id->get<int64_t>() <= 0) return "invalid_request";
    out.id = id->get<uint64_t>();
    if (out.id == 0) return "invalid_request";
    auto op = message.find("op");
    if (op == message.end() || !op->is_string()) return "invalid_request";
    out.op = op->get<std::string>();
    if (out.op.empty() || out.op.size() > 64) return "invalid_request";
    auto args = message.find("args");
    if (args == message.end() || !args->is_object()) return "invalid_request";
    out.args = std::move(*args);
    return nullptr;
}

std::string errorReply(uint64_t id, const std::string &code) {
    json reply = {{"error", contractError(code)}};
    if (id) reply["id"] = id;
    return reply.dump();
}

// --- Argument validation ------------------------------------------------------

void rejectReserved(const json &args) {
    for (auto name : spec::reservedArguments)
        if (args.contains(std::string(name))) fail("invalid_argument");
}
std::string text(const json &args, const char *key, size_t minimum, size_t maximum, bool optional = false) {
    auto it = args.find(key);
    if (it == args.end()) { if (optional) return {}; fail("invalid_argument"); }
    if (!it->is_string()) fail("invalid_argument");
    auto value = it->get<std::string>();
    if (value.size() < minimum || value.size() > maximum || value.find('\0') != std::string::npos) fail("invalid_argument");
    return value;
}
int64_t integer(const json &args, const char *key, int64_t minimum, int64_t maximum, bool optional = false, int64_t fallback = 0) {
    auto it = args.find(key);
    if (it == args.end()) { if (optional) return fallback; fail("invalid_argument"); }
    if (!it->is_number_integer()) fail("invalid_argument");
    if (it->is_number_unsigned() && it->get<uint64_t>() > (uint64_t)INT64_MAX) fail("invalid_argument");
    auto value = it->get<int64_t>();
    if (value < minimum || value > maximum) fail("invalid_argument");
    return value;
}
double number(const json &args, const char *key, double minimum, double maximum, bool optional = false, double fallback = 0) {
    auto it = args.find(key);
    if (it == args.end()) { if (optional) return fallback; fail("invalid_argument"); }
    if (!it->is_number()) fail("invalid_argument");
    double value = it->get<double>();
    if (!std::isfinite(value) || value < minimum || value > maximum) fail("invalid_argument");
    return value;
}
bool boolean(const json &args, const char *key) {
    auto it = args.find(key);
    if (it == args.end() || !it->is_boolean()) fail("invalid_argument");
    return it->get<bool>();
}
std::string choice(const json &args, const char *key, std::initializer_list<const char *> values, bool optional = false, const char *fallback = "") {
    auto it = args.find(key);
    if (it == args.end() && optional) return fallback;
    auto value = text(args, key, 1, 32);
    for (auto candidate : values) if (value == candidate) return value;
    fail("invalid_argument");
}
bool identifierCharacters(const std::string &value, const char *extra) {
    for (unsigned char c : value)
        if (!std::isalnum(c) && !std::strchr(extra, c)) return false;
    return true;
}
// RFC 3986 scheme, no whitespace or controls, never file: and never userinfo:
// an opened URL cannot read local files or carry credentials to a host.
void validateURL(const std::string &url) {
    size_t colon = url.find(':');
    if (colon == std::string::npos || colon == 0 || !std::isalpha((unsigned char)url[0])) fail("invalid_argument");
    for (size_t i = 0; i < colon; ++i) {
        unsigned char c = url[i];
        if (!std::isalnum(c) && c != '+' && c != '-' && c != '.') fail("invalid_argument");
    }
    for (unsigned char c : url) if (c <= 0x20 || c == 0x7f) fail("invalid_argument");
    std::string scheme = url.substr(0, colon);
    for (auto &c : scheme) c = (char)std::tolower((unsigned char)c);
    if (scheme == "file") fail("invalid_argument");
    if (url.compare(colon + 1, 2, "//") == 0) {
        size_t start = colon + 3, end = url.find_first_of("/?#", start);
        if (url.substr(start, end == std::string::npos ? std::string::npos : end - start).find('@') != std::string::npos) fail("invalid_argument");
    }
}
// input.text types through the US keyboard layout: printable ASCII, tab and
// line breaks. Characters outside it are refused rather than dropped.
void validateTypedText(const std::string &value) {
    for (unsigned char c : value)
        if (!((c >= 0x20 && c <= 0x7e) || c == '\t' || c == '\n' || c == '\r')) fail("unsupported_text");
}
std::string absolutePath(const json &args, const char *key) {
    auto path = text(args, key, 1, 1023);
    if (path[0] != '/') fail("invalid_argument");
    return path;
}

// Returns the canonical arguments the adapter receives. Unknown fields are
// ignored (newer minors may add metadata); reserved authority fields are
// rejected before this runs.
json normalize(const std::string &op, const json &args) {
    if (op == "screen.quality.set")
        return {{"scale", number(args, "scale", 0.25, 1.0)}, {"fps", integer(args, "fps", 5, 60)}, {"bitrate", integer(args, "bitrate", 300000, 20000000)}};
    if (op == "input.text") {
        auto value = text(args, "text", 1, spec::textBytes);
        validateTypedText(value);
        return {{"text", value}};
    }
    if (op == "device.brightness") return {{"value", number(args, "value", 0, 1)}};
    if (op == "device.orientation.set") return {{"orientation", integer(args, "orientation", 0, 4)}};
    if (op == "apps.list") return {{"cursor", integer(args, "cursor", 0, 1000000, true, 0)}};
    if (op == "apps.launch") {
        auto bundle = text(args, "bundle", 1, 256);
        if (!identifierCharacters(bundle, ".-_")) fail("invalid_argument");
        return {{"bundle", bundle}};
    }
    if (op == "apps.open_url") { auto url = text(args, "url", 1, 2048); validateURL(url); return {{"url", url}}; }
    if (op == "device.alert") {
        auto title = text(args, "title", 0, 256, true), message = text(args, "message", 0, 1024, true);
        if ((title.empty() && message.empty()) || title.find('\n') != std::string::npos) fail("invalid_argument");
        return {{"title", title}, {"message", message}};
    }
    if (op == "device.toast") return {{"text", text(args, "text", 1, 1024)}};
    if (op == "device.fx") {
        auto effect = choice(args, "effect", {"say", "sound", "flash", "banner", "spook"});
        if (effect == "say")
            return {{"effect", effect}, {"text", text(args, "text", 1, 1024)}, {"pitch", number(args, "pitch", 0, 2, true, 0)}, {"rate", number(args, "rate", 0, 1, true, 0)}};
        if (effect == "sound") return {{"effect", effect}, {"id", integer(args, "id", 1, 65535, true, 1007)}};
        if (effect == "flash") {
            auto color = text(args, "color", 6, 6, true);
            if (color.empty()) color = "ff0000";
            for (unsigned char c : color) if (!std::isxdigit(c)) fail("invalid_argument");
            return {{"effect", effect}, {"times", integer(args, "times", 1, 20, true, 6)}, {"color", color}};
        }
        if (effect == "banner") return {{"effect", effect}, {"text", text(args, "text", 1, 1024)}, {"secs", number(args, "secs", 0.5, 30, true, 3)}};
        auto value = text(args, "text", 0, 1024, true);
        return {{"effect", effect}, {"text", value.empty() ? std::string("I SEE YOU") : value}};
    }
    if (op == "clipboard.write") return {{"text", text(args, "text", 0, spec::clipboardBytes)}};
    if (op == "audio.output.set") return {{"enabled", boolean(args, "enabled")}};
    if (op == "system.inventory")
        return {{"kind", choice(args, "kind", {"packages", "tweaks", "dylibs"})}, {"cursor", integer(args, "cursor", 0, 1000000, true, 0)}};
    if (op == "system.pkg_meta" || op == "system.pkg_files" || op == "system.package_remove") {
        auto id = text(args, "id", 1, 160);
        if (!identifierCharacters(id, ".+-_")) fail("invalid_argument");
        json result = {{"id", id}};
        if (op == "system.pkg_files") result["cursor"] = integer(args, "cursor", 0, 10000000, true, 0);
        return result;
    }
    if (op == "system.owner") return {{"path", absolutePath(args, "path")}};
    if (op == "talk.route.set") return {{"mode", choice(args, "mode", {"speaker", "mic", "both"})}};
    if (op == "camera.live.position") return {{"position", choice(args, "position", {"front", "back"})}};
    if (op == "capture.download") return {{"kind", choice(args, "kind", {"microphone", "camera"})}};
    // Destructive shapes are validated at confirmation issue time as well, so a
    // token is never spent on arguments the device would refuse.
    if (op == "system.tweak_toggle") {
        auto name = text(args, "name", 1, 160);
        if (!identifierCharacters(name, ".-_") || name.find("..") != std::string::npos) fail("invalid_argument");
        return {{"name", name}, {"enabled", boolean(args, "enabled")}};
    }
    if (op == "files.delete") return {{"path", absolutePath(args, "path")}};
    if (op == "media.delete") return {{"id", text(args, "id", 1, 128)}};
    if (op == "files.upload.begin") {
        auto it = args.find("overwrite");
        if (it != args.end() && !it->is_boolean()) fail("invalid_argument");
        return {{"path", absolutePath(args, "path")}, {"size", integer(args, "size", 0, (int64_t)kMaxSafeInteger)},
                {"overwrite", it != args.end() && it->get<bool>()}};
    }
    if (op == "terminal.open" || op == "terminal.resize")
        return {{"cols", integer(args, "cols", 20, 500)}, {"rows", integer(args, "rows", 5, 200)}};
    // files.read: offsets and etags resume a transfer; they never reach the adapter.
    if (op == "files.list") return {{"path", absolutePath(args, "path")}, {"cursor", integer(args, "cursor", 0, 10000000, true, 0)}};
    if (op == "files.stat") return {{"path", absolutePath(args, "path")}};
    if (op == "files.open")
        return {{"path", absolutePath(args, "path")}, {"offset", integer(args, "offset", 0, (int64_t)kMaxSafeInteger, true, 0)},
                {"etag", text(args, "etag", 0, 128, true)}};
    if (op == "media.browse") {
        json normalized = {{"type", choice(args, "type", {"all", "photo", "video"}, true, "all")},
                           {"cursor", integer(args, "cursor", 0, 1000000, true, 0)}};
        std::string query = text(args, "q", 0, 256, true);
        auto isSpace = [](unsigned char c) { return c == ' ' || c == '\t' || c == '\r' || c == '\n'; };
        while (!query.empty() && isSpace((unsigned char)query.front())) query.erase(query.begin());
        while (!query.empty() && isSpace((unsigned char)query.back())) query.pop_back();
        for (unsigned char c : query) if (c < 0x20 || c == 0x7F) fail("invalid_argument");
        if (!query.empty()) normalized["q"] = std::move(query);
        if (args.contains("refresh")) {
            if (!args["refresh"].is_boolean()) fail("invalid_argument");
            if (args["refresh"].get<bool>()) normalized["refresh"] = true;
        }
        return normalized;
    }
    if (op == "media.preview") return {{"id", text(args, "id", 1, 128)}, {"rendition", choice(args, "rendition", {"preview", "thumb"}, true, "preview")}};
    if (op == "media.original")
        return {{"id", text(args, "id", 1, 128)}, {"offset", integer(args, "offset", 0, (int64_t)kMaxSafeInteger, true, 0)},
                {"etag", text(args, "etag", 0, 128, true)}};
    if (op == "camera.snapshot") return {{"position", choice(args, "position", {"front", "back"}, true, "back")}};
    if (op == "files.upload.commit") {
        auto digest = text(args, "sha256", 64, 64);
        for (unsigned char c : digest) if (!std::isxdigit(c)) fail("invalid_argument");
        return {{"transfer", text(args, "transfer", 1, 64)}, {"sha256", digest}};
    }
    if (op == "files.upload.cancel" || op == "transfer.status" || op == "transfer.finish" || op == "transfer.cancel")
        return {{"transfer", text(args, "transfer", 1, 64)}};
    return json::object();   // operations without arguments
}

bool needsConfirmation(const spec::Operation &operation, const json &args) {
    if (operation.confirm == spec::Confirm::Always) return true;
    if (operation.confirm == spec::Confirm::Overwrite) {
        auto it = args.find("overwrite");
        return it != args.end() && it->is_boolean() && it->get<bool>();
    }
    return false;
}

std::string_view requiredScope(const spec::Operation &operation, const json &args) {
    if (operation.rule == spec::ScopeRule::Fixed) return operation.scope;
    if (operation.rule == spec::ScopeRule::Kind) {
        auto kind = text(args, "kind", 1, 32);
        for (const auto &entry : spec::kindScopes)
            if (entry.operation == operation.name && entry.kind == kind) return entry.scope;
        fail("invalid_argument");
    }
    return {};
}

// Operations whose effect needs a channel beyond controller-operations on this
// PeerConnection: listening delivers packets on `audio`/`room-mic`, and a
// recording can only leave the device over controller-transfer. The camera
// PeerConnection has none of them. With a relay-attested identity the
// recording belongs to the controller principal, whose screen PeerConnection
// exports it, so the camera PeerConnection may record; without one a
// recording there would be discarded with that session, so it is refused.
int requiredChannel(std::string_view op, bool identified) {
    if (op == "audio.playback.start") return RCTL_CONTROLLER_AUDIO;
    if (op == "audio.microphone.start") return RCTL_CONTROLLER_ROOM_MIC;
    if (!identified && (op.rfind("audio.record.", 0) == 0 || op.rfind("camera.record.", 0) == 0)) return RCTL_CONTROLLER_TRANSFER;
    return -1;
}

// files.write is confined to the user data tree. A target outside it (after
// symlink resolution) needs the terminal scope, which is root-equivalent
// already, and a confirmation token bound to that target. Protected paths are
// refused for everyone before a token can be spent on them. Returns true for
// an authorized write outside the user area.
bool writesFiles(std::string_view op) { return op == "files.upload.begin" || op == "files.delete"; }
bool systemWrite(const Session &session, const json &canonical) {
    bool outside = false;
    if (const char *error = writeClassifier(canonical["path"].get<std::string>(), outside)) fail(error);
    if (outside && !session.has("terminal")) fail("outside_user_area");
    return outside;
}
// The text a token binds: the operation's canonical (flat, bounded) arguments,
// marked when they write outside the user area, so a token issued for a user
// file cannot authorize the same name after it was swapped for a system link.
std::string confirmationText(const json &canonical, bool system) {
    if (!system) return canonical.dump();
    json bound = canonical;
    bound["_area"] = "system";
    return bound.dump();
}

// --- Execution ----------------------------------------------------------------

json invokeDevice(const Session &session, const std::string &op, const json &arguments) {
    if (!deviceAction) fail("operation_unavailable");
    int status = 200;
    std::unique_ptr<char, decltype(&free)> raw(deviceAction(session.owner.c_str(), op.c_str(), arguments.dump().c_str(), &status), free);
    if (!raw) fail("operation_failed");
    json result = json::parse(raw.get(), nullptr, false);
    if (result.is_discarded() || !result.is_object()) fail("operation_failed");
    if (status >= 400 || result.contains("error")) {
        auto error = result.value("error", std::string("operation_failed"));
        throw OperationError(contractError(error));
    }
    return result;
}

void requireCurrent(const Session &session) {
    if (session.ended.load() || !rctl_webrtc_controller_operations_current(session.owner.c_str())) fail("access_ended");
}

// A descriptor the adapter handed over; closed unless the engine takes it.
struct OwnedDescriptor {
    int fd = -1;
    explicit OwnedDescriptor(int value) : fd(value) {}
    ~OwnedDescriptor() { if (fd >= 0) close(fd); }
    OwnedDescriptor(const OwnedDescriptor &) = delete;
    OwnedDescriptor &operator=(const OwnedDescriptor &) = delete;
    int release() { int value = fd; fd = -1; return value; }
};
int descriptorField(const json &result, const char *key) {
    auto it = result.find(key);
    return it != result.end() && it->is_number_integer() ? it->get<int>() : -1;
}

void schedulePump(const std::shared_ptr<Session> &session) {
    if (!session->pumpQueue || session->pumpQueued.exchange(true)) return;
    auto *context = new std::shared_ptr<Session>(session);
    dispatch_async_f(session->pumpQueue, context, [](void *raw) {
        std::unique_ptr<std::shared_ptr<Session>> owned(static_cast<std::shared_ptr<Session> *>(raw));
        Session &target = **owned;
        target.pumpQueued.store(false);
        if (!target.ended.load() && target.transferSink) target.transfers.pump(*target.transferSink);
    });
}
json issueConfirmation(Session &session, const json &args) {
    auto targetName = text(args, "operation", 1, 64);
    auto it = args.find("args");
    if (it == args.end() || !it->is_object()) fail("invalid_confirmation");
    const json &targetArgs = *it;
    const auto *target = findOperation(targetName);
    if (!target || (target->confirm == spec::Confirm::Never && !writesFiles(targetName))) fail("invalid_confirmation");
    rejectReserved(targetArgs);
    if (targetArgs.contains("token")) fail("invalid_argument");
    // Issuing a token never widens access: it requires the target's scope and
    // a device that serves the target, and validates the target's arguments.
    auto scope = requiredScope(*target, targetArgs);
    if (scope.empty() || !session.has(scope)) fail("permission_denied");
    if (!session.serves(target->feature)) fail("operation_unavailable");
    const json canonical = normalize(targetName, targetArgs);
    const bool system = writesFiles(targetName) && systemWrite(session, canonical);
    if (!needsConfirmation(*target, targetArgs) && !system) fail("invalid_confirmation");
    std::lock_guard<std::mutex> lock(session.state);
    auto token = session.confirmation.issue(targetName, confirmationText(canonical, system), clock(), spec::confirmationSeconds);
    return {{"token", token}, {"expires_in", (int)spec::confirmationSeconds}};
}

json transferOperation(Session &session, const std::string &op, const std::string &handle) {
    if (op == "transfer.status") return session.transfers.status(handle);
    // Rehashing a resumed download reads the whole object; it stops as soon
    // as the session retires instead of holding up its drain.
    if (op == "transfer.finish")
        return session.transfers.finish(handle, [&] {
            return session.ended.load() || !rctl_webrtc_controller_operations_current(session.owner.c_str());
        });
    return session.transfers.cancel(handle, op == "files.upload.cancel");
}

json terminalOperation(Session &session, const std::string &op, const json &arguments) {
    if (!session.terminal || !session.serves(spec::Feature::TerminalV1)) fail("operation_unavailable");
    if (op == "terminal.status") return session.terminal->status();
    if (op == "terminal.close") { session.terminal->close(); return {{"ok", true}}; }
    const auto cols = (uint16_t)arguments["cols"].get<int>(), rows = (uint16_t)arguments["rows"].get<int>();
    if (const char *error = op == "terminal.open" ? session.terminal->open(cols, rows) : session.terminal->resize(cols, rows)) fail(error);
    return {{"ok", true}};
}

json run(const std::shared_ptr<Session> &owned, const Envelope &request) {
    Session &session = *owned;
    requireCurrent(session);
    const auto *operation = findOperation(request.op);
    if (!operation) fail("unknown_operation");
    rejectReserved(request.args);
    if (request.op == "confirmation.issue") return issueConfirmation(session, request.args);
    if (operation->rule == spec::ScopeRule::Transfer) {
        // Handles exist only with the transfer feature; their scope is the
        // creating operation's, attached when the handle was opened.
        if (!session.serves(operation->feature)) fail("operation_unavailable");
        auto it = request.args.find("transfer");
        if (it == request.args.end() || !it->is_string() || it->get<std::string>().empty() || it->get<std::string>().size() > 64)
            fail("unknown_transfer");
        const auto handle = it->get<std::string>();
        const auto scope = session.transfers.scopeOf(handle);
        if (scope.empty()) fail("unknown_transfer");
        if (!session.has(scope)) fail("permission_denied");
        requireCurrent(session);
        json result = transferOperation(session, request.op, handle);
        requireCurrent(session);
        return result;
    }
    auto scope = requiredScope(*operation, request.args);
    if (!session.has(scope)) fail("permission_denied");
    if (!session.serves(operation->feature)) fail("operation_unavailable");
    if (const int channel = requiredChannel(request.op, session.identified); channel >= 0 && !session.carries(channel)) fail("operation_unavailable");
    // Arguments before confirmation (contract order of checks). The raw
    // arguments are never copied or serialized: the canonical ones are flat,
    // bounded, and what a confirmation token binds.
    json canonical = normalize(request.op, request.args);
    const bool system = writesFiles(request.op) && systemWrite(session, canonical);
    if (needsConfirmation(*operation, request.args) || system) {
        auto it = request.args.find("token");
        if (it == request.args.end()) fail("confirmation_required");
        if (!it->is_string() || it->get<std::string>().size() > 64) fail("invalid_or_expired_confirmation");
        std::lock_guard<std::mutex> lock(session.state);
        if (!session.confirmation.consume(it->get<std::string>(), request.op, confirmationText(canonical, system), clock()))
            fail("invalid_or_expired_confirmation");
    }
    // Only a confirmed terminal holder reaches here for a system path; the
    // adapter checks the area again against the descriptors it opens.
    if (system) canonical["_system_write"] = true;
    requireCurrent(session);
    json result;
    if (request.op == "files.upload.commit") {
        result = session.transfers.commit(canonical["transfer"].get<std::string>(), canonical["sha256"].get<std::string>(),
                                          [&] { requireCurrent(session); });
    } else if (request.op == "files.upload.cancel") {
        result = transferOperation(session, request.op, canonical["transfer"].get<std::string>());
    } else if (request.op.rfind("terminal.", 0) == 0) {
        result = terminalOperation(session, request.op, canonical);
    } else if (operation->transfer == spec::Transfer::Read) {
        const uint64_t offset = canonical.value("offset", (uint64_t)0);
        const std::string etag = canonical.value("etag", std::string());
        canonical.erase("offset");
        canonical.erase("etag");
        json opened = invokeDevice(session, request.op, canonical);
        OwnedDescriptor fd(descriptorField(opened, "_fd"));
        if (fd.fd < 0) fail("operation_failed");
        requireCurrent(session);
        if (!session.serves(operation->feature)) fail("operation_unavailable");
        result = session.transfers.openRead(fd.release(), opened.value("name", std::string("download")), std::string(scope), offset, etag);
        schedulePump(owned);
    } else if (operation->transfer == spec::Transfer::Write) {
        json prepared = invokeDevice(session, request.op, canonical);
        OwnedDescriptor directory(descriptorField(prepared, "_dir_fd"));
        if (directory.fd < 0) fail("operation_failed");
        requireCurrent(session);
        if (!session.serves(operation->feature)) fail("operation_unavailable");
        rctl::transfer::UploadTarget target;
        target.name = prepared.value("name", std::string());
        target.path = prepared.value("path", std::string());
        target.overwrite = canonical["overwrite"].get<bool>();
        target.directory = directory.release();
        result = session.transfers.openWrite(std::move(target), canonical["size"].get<uint64_t>(), std::string(scope));
    } else {
        result = invokeDevice(session, request.op, canonical);
    }
    requireCurrent(session);
    return result;
}

struct Task {
    std::shared_ptr<Session> session;
    Envelope request;
    rctl_controller_reply reply;
    void *context;
};

void execute(void *raw) {
    std::unique_ptr<Task> task(static_cast<Task *>(raw));
    json reply;
    try {
        reply = {{"id", task->request.id}, {"result", run(task->session, task->request)}};
    } catch (const OperationError &error) {
        reply = {{"id", task->request.id}, {"error", contractError(error.what())}};
    } catch (const rctl::transfer::Failure &error) {
        reply = {{"id", task->request.id}, {"error", contractError(error.what())}};
    } catch (const json::exception &) {
        reply = {{"id", task->request.id}, {"error", "invalid_argument"}};
    } catch (const std::exception &) {
        reply = {{"id", task->request.id}, {"error", "operation_failed"}};
    }
    auto value = rctl::ops::serializeReply(reply, task->request.id, spec::replyBytes);
    deviceInFlight.fetch_sub(1);
    task->session->release();
    task->reply(task->context, value.c_str());
}

void scheduleChannelRelease(std::shared_ptr<Session> session, int channel) {
    struct Work { std::shared_ptr<Session> session; int channel; };
    dispatch_async_f(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), new Work{std::move(session), channel}, [](void *raw) {
        std::unique_ptr<Work> work(static_cast<Work *>(raw));
        if (work->channel == RCTL_CONTROLLER_TRANSFER) (void)work->session->transfers.closeAll("operation_unavailable");
        else if (work->session->terminal) work->session->terminal->retire();
    });
}

// Reconciles a published session against a fresh bridge mask obtained AFTER
// insertion. Monotonic: closed bits are only added, never cleared.
void applyClosedChannels(const std::shared_ptr<Session> &session, unsigned liveChannels) {
    constexpr unsigned kCloseable = (1u << RCTL_CONTROLLER_TRANSFER) | (1u << RCTL_CONTROLLER_TERMINAL);
    const unsigned missing = (session->channels & kCloseable) & ~liveChannels;
    if (!missing) return;
    const unsigned prev = session->closedChannels.fetch_or(missing, std::memory_order_acq_rel);
    const unsigned newlyClosed = missing & ~prev;
    if (newlyClosed & (1u << RCTL_CONTROLLER_TRANSFER)) scheduleChannelRelease(session, RCTL_CONTROLLER_TRANSFER);
    if (newlyClosed & (1u << RCTL_CONTROLLER_TERMINAL)) scheduleChannelRelease(session, RCTL_CONTROLLER_TERMINAL);
}

std::shared_ptr<Session> liveSession(const char *owner);

// `channels` are the channels the bridge created for this session and
// `identified` whether it has a controller principal. They are queried before
// sessionsMutex is taken: the bridge's lock is held around transport sends,
// whose callbacks reach liveSession().
std::shared_ptr<Session> sessionFor(const char *owner, const char *scopes, unsigned channels, bool identified, bool &created) {
    created = false;
    std::lock_guard<std::mutex> lock(sessionsMutex);
    auto &slot = sessions[owner];
    if (!slot) {
        if (sessions.size() > kSessionLimit) { sessions.erase(owner); return nullptr; }
        json parsed = json::parse(scopes ? scopes : "[]", nullptr, false);
        if (!parsed.is_array()) { sessions.erase(owner); return nullptr; }
        unsigned preClosed = 0;
        if (auto closed = closedBeforeSession.find(owner); closed != closedBeforeSession.end()) {
            preClosed = closed->second;
            closedBeforeSession.erase(closed);
        }
        slot = std::make_shared<Session>();
        slot->owner = owner;
        for (const auto &scope : parsed)
            if (scope.is_string()) slot->scopes.insert(scope.get<std::string>());
        slot->channels = channels;
        slot->closedChannels.store(preClosed, std::memory_order_relaxed);
        slot->identified = identified;
        slot->transferSink = std::make_unique<TransferSink>(owner);
        slot->pumpQueue = dispatch_queue_create("com.greatlove.rctl.controller-transfer", DISPATCH_QUEUE_SERIAL);
        if (slot->carries(RCTL_CONTROLLER_TERMINAL) && slot->has("terminal")) slot->terminal = std::make_shared<rctl::terminal::Terminal>(std::make_shared<TerminalSink>(owner));
        created = true;
    }
    return slot;
}

void request(const char *owner, const char *scopes, const char *body, size_t length, rctl_controller_reply reply, void *context) {
    Envelope envelope;
    if (!owner || !body) { reply(context, errorReply(0, "invalid_request").c_str()); return; }
    if (length > spec::requestBytes) { reply(context, errorReply(0, "request_too_large").c_str()); return; }
    if (const char *error = parseEnvelope(body, length, envelope)) { reply(context, errorReply(envelope.id, error).c_str()); return; }
    // Check the lease before creating state: a retired owner gets no session.
    if (!rctl_webrtc_controller_operations_current(owner)) { reply(context, errorReply(envelope.id, "access_ended").c_str()); return; }
    bool created = false;
    auto session = liveSession(owner);
    if (!session) {
        char principal[128];
        const bool identified = rctl_webrtc_controller_principal(owner, principal, sizeof principal);
        session = sessionFor(owner, scopes, rctl_webrtc_controller_channels(owner), identified, created);
    }
    if (!session) { reply(context, errorReply(envelope.id, "busy").c_str()); return; }
    if (session->ended.load()) {
        reply(context, errorReply(envelope.id, "access_ended").c_str());
        return;
    }
    // The lease may have been retired, or a channel closed/errored, between
    // the pre-insertion snapshot and sessionFor() publishing the session —
    // before end() or channelClosed() could see it. Every thread arriving
    // before verification finishes reconciles against fresh bridge state
    // outside sessionsMutex, so neither the first request nor concurrent
    // requests can observe a stale channel or leak a retired session.
    if (!session->verified.load(std::memory_order_acquire)) {
        if (!rctl_webrtc_controller_operations_current(owner)) {
            session->ended.store(true);
            if (session->pending.load() == 0) {
                std::lock_guard<std::mutex> lock(sessionsMutex);
                auto it = sessions.find(owner);
                if (it != sessions.end() && it->second == session) sessions.erase(it);
            }
            reply(context, errorReply(envelope.id, "access_ended").c_str());
            return;
        }
        applyClosedChannels(session, rctl_webrtc_controller_channels(owner));
        session->verified.store(true, std::memory_order_release);
    }
    if (session->ended.load()) {
        reply(context, errorReply(envelope.id, "access_ended").c_str());
        return;
    }
    {
        std::lock_guard<std::mutex> lock(session->state);
        if (!session->rate.admit(clock(), spec::requestsPerSecond)) { reply(context, errorReply(envelope.id, "rate_limited").c_str()); return; }
    }
    if (!session->admit(spec::inFlight)) { reply(context, errorReply(envelope.id, "busy").c_str()); return; }
    if (deviceInFlight.fetch_add(1) >= kDeviceInFlight) {
        deviceInFlight.fetch_sub(1);
        session->release();
        reply(context, errorReply(envelope.id, "busy").c_str());
        return;
    }
    if (session->ended.load()) {
        deviceInFlight.fetch_sub(1);
        session->release();
        reply(context, errorReply(envelope.id, "access_ended").c_str());
        return;
    }
    auto *task = new Task{std::move(session), std::move(envelope), reply, context};
    dispatch_async_f(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), task, execute);
}

// The device adapter releases what the owner holds. A failure keeps
// retirement pending.
bool endOnDevice(const char *owner) {
    if (!deviceAction) return true;
    int status = 200;
    free(deviceAction(owner, "session.end", "{}", &status));
    return status < 400;
}

// Retire first (no new admissions), drain admitted work, then release what the
// owner holds. Any unconfirmed step keeps the session for a later retry.
bool end(const char *owner) {
    if (!owner) return true;
    std::shared_ptr<Session> session;
    {
        std::lock_guard<std::mutex> lock(sessionsMutex);
        closedBeforeSession.erase(owner);
        auto it = sessions.find(owner);
        if (it != sessions.end()) session = it->second;
    }
    // No request reached this session, but it may be the last session of a
    // controller principal whose other session acquired camera control or a
    // recording; the adapter decides.
    if (!session) return endOnDevice(owner);
    if (!session->ended.exchange(true)) {
        // Work that waits on the device (a camera still) is told to stop
        // first, so the drain does not wait for its whole timeout.
        if (deviceAction) {
            int status = 200;
            free(deviceAction(owner, "session.cancel", "{}", &status));
        }
        session->drain(kDrainTimeout);
    }
    if (session->pending.load() != 0) return false;
    // Transfers and the PTY first: descriptors close, temporary uploads are
    // deleted and the shell's process group is hung up and reaped.
    if (session->terminal) session->terminal->close();
    if (!session->transfers.closeAll()) return false;
    if (!endOnDevice(owner)) return false;
    {
        std::lock_guard<std::mutex> lock(session->state);
        session->confirmation.clear();
    }
    std::lock_guard<std::mutex> lock(sessionsMutex);
    auto it = sessions.find(owner);
    if (it != sessions.end() && it->second == session) sessions.erase(it);
    return true;
}

std::shared_ptr<Session> liveSession(const char *owner) {
    std::lock_guard<std::mutex> lock(sessionsMutex);
    auto it = sessions.find(owner ? owner : "");
    if (it == sessions.end() || it->second->ended.load()) return nullptr;
    return it->second;
}

void channelMessage(const char *owner, int channel, const uint8_t *data, size_t length, bool binary) {
    if (!owner) return;
    auto session = liveSession(owner);
    if (session && !session->carries(channel)) return;
    if (channel == RCTL_CONTROLLER_TERMINAL) {
        if (session && session->terminal) session->terminal->input(data, length, binary);
        return;
    }
    if (channel != RCTL_CONTROLLER_TRANSFER || !binary) return;   // text is not part of transfer v2
    if (session && session->transferSink) { session->transfers.receive(data, length, *session->transferSink); return; }
    // No session yet means no transfer exists: answer the frame like any
    // other one naming an unknown transfer.
    rctl::transfer::Receiver none;
    rctl::transfer::Frame frame;
    bool headerRead = false;
    const char *error = none.accept(data, length, rctl::transfer::Side::Controller, &frame, &headerRead);
    // Like the engine's own error frames, dropped rather than queued once the
    // peer stops reading.
    if (error && headerRead && frame.number &&
        rctl_webrtc_controller_channel_buffered(owner, RCTL_CONTROLLER_TRANSFER) <= rctl::transfer::controlQueueLimit) {
        auto reply = rctl::transfer::encode(rctl::transfer::FlagError, frame.number, 0, error, strlen(error));
        rctl_webrtc_controller_channel_send(owner, RCTL_CONTROLLER_TRANSFER, reply.data(), reply.size(), true);
    }
}

// The controller closed controller-transfer or controller-terminal. What the
// channel carried is released now rather than when the PeerConnection ends:
// every transfer's descriptor, slot and temporary upload (the session-end
// path, answering operation_unavailable from then on), or the PTY (hung up
// and reaped, and never opened again). The transport thread only marks the
// channel (or remembers the close if no session exists yet) and schedules the
// work; it never blocks or calls back into the bridge. Both releases are
// idempotent against a session end racing them.
void channelClosed(const char *owner, int channel) {
    if (!owner || (channel != RCTL_CONTROLLER_TRANSFER && channel != RCTL_CONTROLLER_TERMINAL)) return;
    const unsigned bit = 1u << channel;
    std::shared_ptr<Session> session;
    {
        std::lock_guard<std::mutex> lock(sessionsMutex);
        auto it = sessions.find(owner);
        if (it == sessions.end()) {
            if (closedBeforeSession.size() < kPendingClosedLimit || closedBeforeSession.count(owner))
                closedBeforeSession[owner] |= bit;
            return;
        }
        if (it->second->ended.load()) return;
        session = it->second;
    }
    if (!(session->channels & bit)) return;
    if (session->closedChannels.fetch_or(bit, std::memory_order_acq_rel) & bit) return;
    scheduleChannelRelease(std::move(session), channel);
}

void channelWritable(const char *owner, int channel) {
    auto session = liveSession(owner);
    if (!session || !session->carries(channel)) return;
    if (channel == RCTL_CONTROLLER_TRANSFER) schedulePump(session);
    else if (channel == RCTL_CONTROLLER_TERMINAL && session->terminal) session->terminal->writable();
}

} // namespace

extern "C" void rctl_controller_dispatcher_init(rctl_controller_device_action action) {
    deviceAction = action;
    featureMask = (1u << unsigned(spec::Feature::OperationsV1)) | (1u << unsigned(spec::Feature::TransferV2)) |
                  (1u << unsigned(spec::Feature::TerminalV1));
    rctl_webrtc_set_controller_channels(channelMessage, channelWritable, rctl::transfer::lowWater);
    rctl_webrtc_set_controller_channel_closed(channelClosed);
    rctl_webrtc_set_controller_operations(request, end);
}
