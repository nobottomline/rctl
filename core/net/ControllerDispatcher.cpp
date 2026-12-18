// Native controller operations dispatcher (protocol/controller-operations-v1.md).
//
// The bridge hands every message of a session's `controller-operations`
// DataChannel here with the relay-asserted scopes. This file owns envelope
// parsing, admission, authorization against the generated scope table,
// argument validation and confirmation tokens. Device effects live in the
// daemon adapter; nothing here touches the device before a request is
// authorized and valid. Guest sessions never reach this code.
#include "net/ControllerDispatcher.h"
#include <streambuf>
#include "net/OperationDispatch.h"
#include "protocol/ControllerOperations.generated.h"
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

namespace {
using json = nlohmann::json;
namespace spec = rctl::controller;

constexpr unsigned kDeviceInFlight = 24;   // all controller sessions together
constexpr size_t kSessionLimit = 64;
constexpr auto kDrainTimeout = std::chrono::milliseconds(1500);
constexpr uint64_t kMaxSafeInteger = 9007199254740991ULL;

rctl_controller_device_action deviceAction = nullptr;
double (*clock)() = rctl::ops::continuousSeconds;
// Stage 1 serves the operations feature only. Transfer and terminal operations
// are part of the contract and answer operation_unavailable until their data
// paths and features ship.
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

struct Session : rctl::ops::RequestGate {
    std::string owner;
    std::set<std::string> scopes;
    std::mutex state;                 // rate window and confirmation slot
    rctl::ops::RateWindow rate;
    rctl::ops::ConfirmationSlot confirmation;
    bool has(std::string_view scope) const { return scopes.count(std::string(scope)) != 0; }
};
std::mutex sessionsMutex;
std::map<std::string, std::shared_ptr<Session>> sessions;

// --- Envelope -----------------------------------------------------------------

struct Envelope {
    uint64_t id = 0;
    std::string op;
    json args;
};

// The id is recorded as soon as it is valid, so later envelope errors still
// correlate. Errors before a valid id are sent without one.
const char *parseEnvelope(const char *body, size_t length, Envelope &out) {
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
    if (op == "terminal.open") return {{"cols", integer(args, "cols", 20, 500)}, {"rows", integer(args, "rows", 5, 200)}};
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

json issueConfirmation(Session &session, const json &args) {
    auto targetName = text(args, "operation", 1, 64);
    auto it = args.find("args");
    if (it == args.end() || !it->is_object()) fail("invalid_confirmation");
    const json &targetArgs = *it;
    const auto *target = findOperation(targetName);
    if (!target || !needsConfirmation(*target, targetArgs)) fail("invalid_confirmation");
    rejectReserved(targetArgs);
    if (targetArgs.contains("token")) fail("invalid_argument");
    // Issuing a token never widens access: it requires the target's scope and
    // a device that serves the target.
    auto scope = requiredScope(*target, targetArgs);
    if (scope.empty() || !session.has(scope)) fail("permission_denied");
    if (!available(target->feature)) fail("operation_unavailable");
    (void)normalize(targetName, targetArgs);
    std::lock_guard<std::mutex> lock(session.state);
    auto token = session.confirmation.issue(targetName, targetArgs.dump(), clock(), spec::confirmationSeconds);
    return {{"token", token}, {"expires_in", (int)spec::confirmationSeconds}};
}

json run(Session &session, const Envelope &request) {
    requireCurrent(session);
    const auto *operation = findOperation(request.op);
    if (!operation) fail("unknown_operation");
    rejectReserved(request.args);
    if (request.op == "confirmation.issue") return issueConfirmation(session, request.args);
    if (operation->rule == spec::ScopeRule::Transfer) {
        // Handles exist only with the transfer feature; their scope is the
        // creating operation's, attached when the handle was opened.
        if (!available(operation->feature)) fail("operation_unavailable");
        fail("unknown_transfer");
    }
    auto scope = requiredScope(*operation, request.args);
    if (!session.has(scope)) fail("permission_denied");
    if (!available(operation->feature)) fail("operation_unavailable");
    json arguments = request.args;
    std::string token;
    const bool confirm = needsConfirmation(*operation, arguments);
    if (confirm) {
        auto it = arguments.find("token");
        if (it == arguments.end()) fail("confirmation_required");
        if (!it->is_string() || it->get<std::string>().size() > 64) fail("invalid_or_expired_confirmation");
        token = it->get<std::string>();
        arguments.erase("token");
    }
    json canonical = normalize(request.op, arguments);
    if (confirm) {
        std::lock_guard<std::mutex> lock(session.state);
        if (!session.confirmation.consume(token, request.op, arguments.dump(), clock())) fail("invalid_or_expired_confirmation");
    }
    requireCurrent(session);
    json result = invokeDevice(session, request.op, canonical);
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
        reply = {{"id", task->request.id}, {"result", run(*task->session, task->request)}};
    } catch (const OperationError &error) {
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

std::shared_ptr<Session> sessionFor(const char *owner, const char *scopes) {
    std::lock_guard<std::mutex> lock(sessionsMutex);
    auto &slot = sessions[owner];
    if (!slot) {
        if (sessions.size() > kSessionLimit) { sessions.erase(owner); return nullptr; }
        json parsed = json::parse(scopes ? scopes : "[]", nullptr, false);
        if (!parsed.is_array()) { sessions.erase(owner); return nullptr; }
        slot = std::make_shared<Session>();
        slot->owner = owner;
        for (const auto &scope : parsed)
            if (scope.is_string()) slot->scopes.insert(scope.get<std::string>());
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
    auto session = sessionFor(owner, scopes);
    if (!session) { reply(context, errorReply(envelope.id, "busy").c_str()); return; }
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

// Retire first (no new admissions), drain admitted work, then release what the
// owner holds. Any unconfirmed step keeps the session for a later retry.
bool end(const char *owner) {
    std::shared_ptr<Session> session;
    {
        std::lock_guard<std::mutex> lock(sessionsMutex);
        auto it = sessions.find(owner ? owner : "");
        if (it == sessions.end()) return true;
        session = it->second;
    }
    if (!session->ended.exchange(true)) session->drain(kDrainTimeout);
    if (session->pending.load() != 0) return false;
    if (deviceAction) {
        int status = 200;
        free(deviceAction(owner, "session.end", "{}", &status));
        if (status >= 400) return false;
    }
    {
        std::lock_guard<std::mutex> lock(session->state);
        session->confirmation.clear();
    }
    std::lock_guard<std::mutex> lock(sessionsMutex);
    auto it = sessions.find(owner);
    if (it != sessions.end() && it->second == session) sessions.erase(it);
    return true;
}

} // namespace

extern "C" void rctl_controller_dispatcher_init(rctl_controller_device_action action) {
    deviceAction = action;
    rctl_webrtc_set_controller_operations(request, end);
}
