// controller-transfer v2 and controller-terminal v1 below the dispatcher: the
// framing receiver against the golden frame corpora, the transfer engine
// (streaming, backpressure, resume, integrity, uploads and cleanup), the
// protected-path policy for controller file access, and the root shell's
// group teardown. Everything runs in a private temporary directory.
#undef NDEBUG
#include "net/ControllerTerminal.h"
#include "net/ControllerTransfer.h"
#include "net/RootShell.h"
#include "security/ControllerFiles.h"
#include "security/DestructiveActions.h"
#include <CommonCrypto/CommonDigest.h>
#include <cassert>
#include <cerrno>
#include <chrono>
#include <climits>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <dirent.h>
#include <fcntl.h>
#include <fstream>
#include <functional>
#include <memory>
#include <mutex>
#include <set>
#include <iostream>
#include <signal.h>
#include <sys/stat.h>
#include <thread>
#include <unistd.h>
#include <vector>

using json = nlohmann::json;
namespace transfer = rctl::transfer;

namespace {

std::string sandbox;

std::string hexBytes(const std::string &hexText) {
    std::string out;
    for (size_t i = 0; i + 1 < hexText.size(); i += 2) out.push_back((char)std::stoi(hexText.substr(i, 2), nullptr, 16));
    return out;
}
std::string frameBytes(const json &frame) {
    json object = frame.is_string() ? json{{"hex", frame}} : frame;
    std::string bytes = hexBytes(object.value("hex", std::string()));
    if (object.contains("payload_fill"))
        bytes.append(object["payload_fill"]["count"].get<size_t>(), (char)object["payload_fill"]["byte"].get<int>());
    return bytes;
}
std::string sha256(const std::string &data) {
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.data(), (CC_LONG)data.size(), digest);
    static const char hex[] = "0123456789abcdef";
    std::string out;
    for (uint8_t byte : digest) { out.push_back(hex[byte >> 4]); out.push_back(hex[byte & 15]); }
    return out;
}
std::string randomBytes(size_t length) {
    std::string data(length, '\0');
    arc4random_buf(&data[0], length);
    return data;
}
void writeFile(const std::string &path, const std::string &data) {
    std::ofstream out(path, std::ios::binary | std::ios::trunc);
    out.write(data.data(), (std::streamsize)data.size());
    assert(out.good());
}
std::string readFile(const std::string &path) {
    std::ifstream in(path, std::ios::binary);
    return std::string(std::istreambuf_iterator<char>(in), {});
}
bool exists(const std::string &path) { struct stat st; return lstat(path.c_str(), &st) == 0; }
unsigned temporaries(const std::string &directory) {
    unsigned count = 0;
    std::unique_ptr<DIR, decltype(&closedir)> dir(opendir(directory.c_str()), closedir);
    while (auto *entry = readdir(dir.get())) count += strncmp(entry->d_name, ".rctl-upload-", 13) == 0;
    return count;
}

// A channel that records frames and reports a controllable buffered amount.
struct RecordingSink : transfer::Sink {
    std::vector<std::string> frames;
    size_t queued = 0;
    bool open = true, accumulate = true;
    size_t buffered() override { return open ? queued : SIZE_MAX; }
    bool send(const std::string &frame) override {
        if (!open) return false;
        frames.push_back(frame);
        if (accumulate) queued += frame.size();
        return true;
    }
};
transfer::Frame decode(const std::string &frame) {
    transfer::Receiver any;
    transfer::Frame parsed;
    bool header = false;
    any.accept(reinterpret_cast<const uint8_t *>(frame.data()), frame.size(), transfer::Side::Device, &parsed, &header);
    assert(header);
    return parsed;
}
std::string errorCode(const std::string &frame) {
    auto parsed = decode(frame);
    assert(parsed.flags == transfer::FlagError);
    return std::string(reinterpret_cast<const char *>(parsed.payload), parsed.length);
}

// --- Framing ------------------------------------------------------------------

struct Outcome { std::string error; int frame = -1; };

Outcome replay(const json &testCase) {
    transfer::Receiver receiver;
    for (const auto &t : testCase["transfers"])
        receiver.expect(t["transfer_num"].get<uint32_t>(), t["kind"] == "read" ? transfer::Kind::Read : transfer::Kind::Write,
                        t["size"].get<uint64_t>(), t.value("offset", (uint64_t)0));
    int index = 0;
    for (const auto &frame : testCase["frames"]) {
        std::string from = frame.is_object() && frame.contains("from") ? frame["from"].get<std::string>()
                         : testCase["direction"] == "device_to_controller" ? "device" : "controller";
        auto bytes = frameBytes(frame);
        if (const char *error = receiver.accept(reinterpret_cast<const uint8_t *>(bytes.data()), bytes.size(),
                                                from == "device" ? transfer::Side::Device : transfer::Side::Controller))
            return {error, index};
        ++index;
    }
    return {};
}

void testTransferFixtures(const std::string &path) {
    json corpus = json::parse(std::ifstream(path));
    unsigned cases = 0;
    for (const auto &testCase : corpus["cases"]) {
        auto outcome = replay(testCase);
        const auto &expect = testCase["expect"];
        bool ok = expect.value("valid", false) ? outcome.error.empty()
                                               : outcome.error == expect["error"].get<std::string>() && outcome.frame == expect["frame"].get<int>();
        if (!ok) { std::cerr << testCase["name"] << ": " << outcome.error << " at " << outcome.frame << "\n"; assert(false); }
        ++cases;
    }
    // The encoder produces exactly the golden bytes.
    assert(transfer::encode(transfer::FlagEof, 7, 5, "world", 5) == hexBytes("02010000000700000000000000050000776f726c64"));
    assert(transfer::encode(transfer::FlagAck, 9, 3) == hexBytes("02040000000900000000000000030000"));
    std::cout << "transfer framing matches " << cases << " golden frame cases\n";
}

// The engine's receive side against every golden case that has controller
// frames: an upload (or read) is opened with the case's size and each frame is
// renumbered to the engine's transfer number; the first device error frame
// must name the expected code at the expected input frame.
void testEngineAgainstFixtures(const std::string &path) {
    json corpus = json::parse(std::ifstream(path));
    unsigned cases = 0;
    for (const auto &testCase : corpus["cases"]) {
        if (testCase["direction"] == "device_to_controller") continue;
        const auto &declared = testCase["transfers"][0];
        const std::string directory = sandbox + "/fixture-" + testCase["name"].get<std::string>();
        mkdir(directory.c_str(), 0700);
        transfer::Engine engine;
        json opened;
        if (declared["kind"] == "write") {
            transfer::UploadTarget target;
            target.directory = open(directory.c_str(), O_RDONLY | O_DIRECTORY);
            target.name = "object";
            target.path = directory + "/object";
            opened = engine.openWrite(target, declared["size"].get<uint64_t>(), "files.write");
        } else {
            writeFile(directory + "/object", std::string(declared["size"].get<size_t>(), 'r'));
            opened = engine.openRead(open((directory + "/object").c_str(), O_RDONLY), "object", "files.read", 0, "");
        }
        const uint32_t number = opened["transfer_num"].get<uint32_t>();
        RecordingSink sink;
        int index = 0;
        Outcome outcome;
        for (const auto &frame : testCase["frames"]) {
            if (frame.is_object() && frame.value("from", std::string("controller")) == "device") continue;
            auto bytes = frameBytes(frame);
            if (bytes.size() >= 6) {
                uint32_t original = (uint32_t(uint8_t(bytes[2])) << 24) | (uint32_t(uint8_t(bytes[3])) << 16) |
                                    (uint32_t(uint8_t(bytes[4])) << 8) | uint8_t(bytes[5]);
                if (original == declared["transfer_num"].get<uint32_t>()) {
                    bytes[2] = char(number >> 24); bytes[3] = char(number >> 16); bytes[4] = char(number >> 8); bytes[5] = char(number);
                }
            }
            const size_t before = sink.frames.size();
            engine.receive(reinterpret_cast<const uint8_t *>(bytes.data()), bytes.size(), sink);
            for (size_t i = before; i < sink.frames.size() && outcome.error.empty(); ++i)
                if (decode(sink.frames[i]).flags == transfer::FlagError) outcome = {errorCode(sink.frames[i]), index};
            if (!outcome.error.empty()) break;
            ++index;
        }
        // Map back from controller-frame index to the corpus index.
        int corpusIndex = -1, controllerIndex = 0, position = 0;
        for (const auto &frame : testCase["frames"]) {
            if (!(frame.is_object() && frame.value("from", std::string("controller")) == "device")) {
                if (controllerIndex == outcome.frame) { corpusIndex = position; break; }
                ++controllerIndex;
            }
            ++position;
        }
        const auto &expect = testCase["expect"];
        // A short header carries no transfer number, so it is dropped silently.
        const bool silent = expect.value("error", std::string()) == "invalid_frame" && frameBytes(testCase["frames"][expect["frame"].get<int>()]).size() < 16;
        bool ok = expect.value("valid", false) || silent ? outcome.error.empty()
                : outcome.error == expect["error"].get<std::string>() && corpusIndex == expect["frame"].get<int>();
        // ack-beyond-written is a device-side error the engine never produces.
        if (testCase["name"] == "ack-beyond-written") ok = outcome.error.empty();
        if (!ok) { std::cerr << "engine " << testCase["name"] << ": " << outcome.error << " at " << corpusIndex << "\n"; assert(false); }
        assert(engine.closeAll() && temporaries(directory) == 0);
        ++cases;
    }
    std::cout << "transfer engine rejects golden controller frames as specified: " << cases << " cases\n";
}

void testTerminalFixtures(const std::string &path) {
    json corpus = json::parse(std::ifstream(path));
    unsigned cases = 0;
    for (const auto &testCase : corpus["cases"]) {
        if (testCase["from"] != "controller") continue;
        int index = 0, failedAt = -1;
        for (const auto &frame : testCase["frames"]) {
            auto bytes = frameBytes(frame);
            rctl::terminal::FrameKind kind;
            uint16_t cols, rows;
            if (rctl::terminal::parse(reinterpret_cast<const uint8_t *>(bytes.data()), bytes.size(), kind, cols, rows)) { failedAt = index; break; }
            ++index;
        }
        const auto &expect = testCase["expect"];
        assert(expect.value("valid", false) ? failedAt < 0 : failedAt == expect["frame"].get<int>());
        ++cases;
    }
    std::cout << "terminal framing matches " << cases << " golden controller frame cases\n";
}

// --- Engine -------------------------------------------------------------------

std::string download(transfer::Engine &engine, RecordingSink &sink, uint32_t number, uint64_t size, uint64_t offset = 0) {
    transfer::Receiver controller;
    controller.expect(number, transfer::Kind::Read, size, offset);
    std::string received;
    size_t seen = 0;
    for (int rounds = 0; rounds < 100000; ++rounds) {
        engine.pump(sink);
        bool done = false;
        for (; seen < sink.frames.size(); ++seen) {
            const auto &frame = sink.frames[seen];
            transfer::Frame parsed;
            const char *error = controller.accept(reinterpret_cast<const uint8_t *>(frame.data()), frame.size(), transfer::Side::Device, &parsed);
            if (error) { std::cerr << "device frame rejected: " << error << "\n"; assert(false); }
            assert(parsed.length <= transfer::sendPayload);
            received.append(reinterpret_cast<const char *>(parsed.payload), parsed.length);
            done |= (parsed.flags & transfer::FlagEof) != 0;
        }
        if (done) return received;
        sink.queued = 0;   // the controller drained the channel
    }
    assert(false);
    return {};
}

void testDownloads() {
    const std::string path = sandbox + "/download.bin";
    const std::string content = randomBytes(300 * 1024 + 123);
    writeFile(path, content);
    transfer::Engine engine;
    RecordingSink sink;

    // Backpressure: a pump stops as soon as the channel queues a frame above
    // the transport's own buffer, and sends everything while nothing is queued.
    auto opened = engine.openRead(open(path.c_str(), O_RDONLY), "download.bin", "files.read", 0, "");
    assert(opened["size"] == content.size() && opened["name"] == "download.bin" && opened["transfer_num"] == 1);
    engine.pump(sink);
    assert(sink.frames.size() == 1 && sink.queued == transfer::sendPayload + transfer::headerBytes);
    engine.pump(sink);
    assert(sink.frames.size() == 1);
    assert(engine.status(opened["transfer"])["state"] == "active");
    // finish before the last byte is a size mismatch and keeps the transfer.
    try { engine.finish(opened["transfer"]); assert(false); } catch (const transfer::Failure &e) { assert(std::string(e.what()) == "size_mismatch"); }
    sink.queued = 0;
    std::string rest = download(engine, sink, 1, content.size());
    std::string all;
    for (const auto &frame : sink.frames) { auto parsed = decode(frame); all.append(reinterpret_cast<const char *>(parsed.payload), parsed.length); }
    assert(all == content);
    auto status = engine.status(opened["transfer"]);
    assert(status["state"] == "complete" && status["offset"] == content.size());
    auto finished = engine.finish(opened["transfer"]);
    assert(finished["size"] == content.size() && finished["sha256"] == sha256(content));
    // finish releases the handle and its descriptor.
    try { engine.status(opened["transfer"]); assert(false); } catch (const transfer::Failure &e) { assert(std::string(e.what()) == "unknown_transfer"); }
    assert(engine.openDescriptors() == 0);

    // Resume at an offset with the previous etag: bytes from there, digest of the whole object.
    sink = RecordingSink();
    const uint64_t offset = 100001;
    auto resumed = engine.openRead(open(path.c_str(), O_RDONLY), "download.bin", "files.read", offset, opened["etag"]);
    assert(resumed["etag"] == opened["etag"]);
    auto tail = download(engine, sink, resumed["transfer_num"], content.size(), offset);
    assert(tail == content.substr(offset));
    assert(engine.finish(resumed["transfer"])["sha256"] == sha256(content));
    // A changed object refuses the stale etag.
    try { engine.openRead(open(path.c_str(), O_RDONLY), "x", "files.read", 5, "0-0-0-0.0"); assert(false); }
    catch (const transfer::Failure &e) { assert(std::string(e.what()) == "etag_mismatch"); }
    try { engine.openRead(open(path.c_str(), O_RDONLY), "x", "files.read", content.size() + 1, ""); assert(false); }
    catch (const transfer::Failure &e) { assert(std::string(e.what()) == "invalid_argument"); }

    // An object modified while it was read fails integrity at finish.
    const std::string changing = sandbox + "/changing.bin";
    writeFile(changing, std::string(40000, 'a'));
    sink = RecordingSink();
    auto torn = engine.openRead(open(changing.c_str(), O_RDONLY), "changing.bin", "files.read", 0, "");
    download(engine, sink, torn["transfer_num"], 40000);
    { int fd = open(changing.c_str(), O_WRONLY | O_APPEND); assert(write(fd, "zz", 2) == 2); close(fd); }
    try { engine.finish(torn["transfer"]); assert(false); } catch (const transfer::Failure &e) { assert(std::string(e.what()) == "etag_mismatch"); }

    // An empty object is one zero-length eof frame.
    const std::string empty = sandbox + "/empty.bin";
    writeFile(empty, "");
    sink = RecordingSink();
    auto none = engine.openRead(open(empty.c_str(), O_RDONLY), "empty.bin", "files.read", 0, "");
    assert(download(engine, sink, none["transfer_num"], 0).empty() && sink.frames.size() == 1);
    assert(engine.finish(none["transfer"])["sha256"] == sha256(""));

    // At most four reads; a cancelled one frees its slot. Round robin serves all.
    std::vector<json> reads;
    for (int i = 0; i < 4; ++i) reads.push_back(engine.openRead(open(path.c_str(), O_RDONLY), "r", "files.read", 0, ""));
    try { engine.openRead(open(path.c_str(), O_RDONLY), "r", "files.read", 0, ""); assert(false); }
    catch (const transfer::Failure &e) { assert(std::string(e.what()) == "transfer_limit"); }
    sink = RecordingSink();
    for (int i = 0; i < 4; ++i) {
        sink.queued = 0;   // room for exactly one chunk per pump
        engine.pump(sink);
    }
    std::set<uint32_t> served;
    for (const auto &frame : sink.frames) served.insert(decode(frame).number);
    assert(sink.frames.size() == 4 && served.size() == 4);
    assert(engine.cancel(reads[0]["transfer"], false)["ok"] == true);
    reads[0] = engine.openRead(open(path.c_str(), O_RDONLY), "r", "files.read", 0, "");
    try { engine.cancel(reads[1]["transfer"], true); assert(false); } catch (const transfer::Failure &e) { assert(std::string(e.what()) == "unknown_transfer"); }

    // A read that fails (file truncated under it) sends an error frame and frees its slot.
    const std::string shrinking = sandbox + "/shrinking.bin";
    writeFile(shrinking, std::string(50000, 's'));
    transfer::Engine second;
    sink = RecordingSink();
    auto failing = second.openRead(open(shrinking.c_str(), O_RDONLY), "s", "files.read", 0, "");
    assert(truncate(shrinking.c_str(), 1000) == 0);
    for (int i = 0; i < 10; ++i) { second.pump(sink); sink.queued = 0; }
    assert(errorCode(sink.frames.back()) == "file_unavailable");
    auto failed = second.status(failing["transfer"]);
    assert(failed["state"] == "failed" && failed["error"] == "file_unavailable" && second.openDescriptors() == 0);
    try { second.finish(failing["transfer"]); assert(false); } catch (const transfer::Failure &e) { assert(std::string(e.what()) == "file_unavailable"); }

    // closeAll closes every descriptor; nothing is sent afterwards.
    assert(engine.openDescriptors() == 4);
    const size_t sent = sink.frames.size();
    assert(engine.closeAll() && engine.openDescriptors() == 0);
    engine.pump(sink);
    assert(sink.frames.size() == sent);
    try { engine.status(reads[1]["transfer"]); assert(false); } catch (const transfer::Failure &e) { assert(std::string(e.what()) == "access_ended"); }
    std::cout << "downloads: backpressure, round robin, resume with etag, whole-object SHA-256, torn and failed reads passed\n";
}

std::string data(uint32_t number, uint64_t offset, const std::string &bytes, bool eof) {
    return transfer::encode(eof ? transfer::FlagEof : 0, number, offset, bytes.data(), bytes.size());
}
void feed(transfer::Engine &engine, RecordingSink &sink, const std::string &frame) {
    engine.receive(reinterpret_cast<const uint8_t *>(frame.data()), frame.size(), sink);
}
json beginUpload(transfer::Engine &engine, const std::string &directory, const std::string &name, uint64_t size, bool overwrite = false) {
    transfer::UploadTarget target;
    target.directory = open(directory.c_str(), O_RDONLY | O_DIRECTORY);
    target.name = name;
    target.path = directory + "/" + name;
    target.overwrite = overwrite;
    return engine.openWrite(target, size, "files.write");
}
std::string expectFailure(const std::function<void()> &call) {
    try { call(); } catch (const transfer::Failure &e) { return e.what(); }
    assert(false);
    return {};
}

void testUploads() {
    const std::string directory = sandbox + "/uploads";
    mkdir(directory.c_str(), 0700);
    const std::string content = randomBytes((3 << 20) + 4567);
    transfer::Engine engine;
    RecordingSink sink;
    auto noop = [] {};

    auto upload = beginUpload(engine, directory, "large.bin", content.size());
    const uint32_t number = upload["transfer_num"];
    assert(upload["offset"] == 0 && temporaries(directory) == 1);
    // One upload per session.
    assert(expectFailure([&] { beginUpload(engine, directory, "other.bin", 1); }) == "upload_in_progress");
    assert(temporaries(directory) == 1);
    for (uint64_t offset = 0; offset < content.size(); offset += transfer::maxPayload) {
        auto chunk = content.substr(offset, transfer::maxPayload);
        feed(engine, sink, data(number, offset, chunk, offset + chunk.size() == content.size()));
        if (offset == 0) assert(expectFailure([&] { engine.commit(upload["transfer"], sha256(content), noop); }) == "size_mismatch");
    }
    // Acks: at least every MiB and after eof, monotonic, never beyond what was written.
    transfer::Receiver view;
    view.expect(number, transfer::Kind::Write, content.size());
    std::vector<uint64_t> acks;
    for (const auto &frame : sink.frames) {
        auto parsed = decode(frame);
        assert(parsed.flags == transfer::FlagAck && parsed.length == 0);
        acks.push_back(parsed.offset);
    }
    assert(acks.size() == 4 && acks.back() == content.size());
    for (size_t i = 1; i < acks.size(); ++i) assert(acks[i] > acks[i - 1] && acks[i] - acks[i - 1] <= transfer::ackBytes + transfer::maxPayload);
    assert(engine.status(upload["transfer"])["state"] == "complete");
    // Integrity is checked before anything appears at the target.
    assert(expectFailure([&] { engine.commit(upload["transfer"], std::string(64, 'a'), noop); }) == "integrity_mismatch");
    assert(!exists(directory + "/large.bin") && temporaries(directory) == 0);

    // A clean upload lands atomically with mode 0644.
    upload = beginUpload(engine, directory, "large.bin", content.size());
    for (uint64_t offset = 0; offset < content.size(); offset += transfer::maxPayload) {
        auto chunk = content.substr(offset, transfer::maxPayload);
        feed(engine, sink, data(upload["transfer_num"], offset, chunk, offset + chunk.size() == content.size()));
    }
    bool checked = false;
    auto committed = engine.commit(upload["transfer"], sha256(content), [&] { checked = true; assert(!exists(directory + "/large.bin")); });
    assert(checked && committed["ok"] == true && committed["path"] == directory + "/large.bin");
    assert(readFile(directory + "/large.bin") == content && temporaries(directory) == 0);
    struct stat st;
    assert(stat((directory + "/large.bin").c_str(), &st) == 0 && (st.st_mode & 07777) == 0644);
    assert(engine.openDescriptors() == 0);

    // No-replace: an existing target is refused and the old file stays intact.
    upload = beginUpload(engine, directory, "large.bin", 3);
    feed(engine, sink, data(upload["transfer_num"], 0, "new", true));
    assert(expectFailure([&] { engine.commit(upload["transfer"], sha256("new"), noop); }) == "target_exists");
    assert(readFile(directory + "/large.bin") == content && temporaries(directory) == 0);
    // A confirmed overwrite replaces it and keeps the old mode.
    chmod((directory + "/large.bin").c_str(), 0600);
    upload = beginUpload(engine, directory, "large.bin", 3, true);
    feed(engine, sink, data(upload["transfer_num"], 0, "new", true));
    assert(engine.commit(upload["transfer"], sha256("new"), noop)["ok"] == true);
    assert(readFile(directory + "/large.bin") == "new" && temporaries(directory) == 0);
    assert(stat((directory + "/large.bin").c_str(), &st) == 0 && (st.st_mode & 07777) == 0600);
    // ...but never its setuid, setgid or sticky bits.
    assert(chmod((directory + "/large.bin").c_str(), 04755) == 0);
    upload = beginUpload(engine, directory, "large.bin", 3, true);
    feed(engine, sink, data(upload["transfer_num"], 0, "set", true));
    assert(engine.commit(upload["transfer"], sha256("set"), noop)["ok"] == true);
    assert(stat((directory + "/large.bin").c_str(), &st) == 0 && (st.st_mode & 07777) == 0755);

    // A failing lease check before the link changes nothing on disk; the
    // session end then removes the temporary file.
    upload = beginUpload(engine, directory, "lease.bin", 2);
    feed(engine, sink, data(upload["transfer_num"], 0, "ok", true));
    try { engine.commit(upload["transfer"], sha256("ok"), [] { throw std::runtime_error("access_ended"); }); assert(false); }
    catch (const std::runtime_error &) {}
    assert(!exists(directory + "/lease.bin") && temporaries(directory) == 1);
    assert(engine.cancel(upload["transfer"], true)["ok"] == true && temporaries(directory) == 0);

    // Out-of-order, oversized and aborted uploads end with an error frame and no temporary file.
    upload = beginUpload(engine, directory, "gap.bin", 6);
    sink.frames.clear();
    feed(engine, sink, data(upload["transfer_num"], 0, "abc", false));
    feed(engine, sink, data(upload["transfer_num"], 4, "ef", true));
    assert(errorCode(sink.frames.back()) == "offset_mismatch" && temporaries(directory) == 0);
    auto status = engine.status(upload["transfer"]);
    assert(status["state"] == "failed" && status["error"] == "offset_mismatch");
    assert(expectFailure([&] { engine.commit(upload["transfer"], sha256("abcdef"), noop); }) == "offset_mismatch");
    // The failed upload no longer holds the slot.
    upload = beginUpload(engine, directory, "big.bin", 2);
    feed(engine, sink, data(upload["transfer_num"], 0, "abc", true));
    assert(errorCode(sink.frames.back()) == "size_mismatch" && temporaries(directory) == 0);
    upload = beginUpload(engine, directory, "abort.bin", 4);
    feed(engine, sink, data(upload["transfer_num"], 0, "ab", false));
    feed(engine, sink, transfer::encode(transfer::FlagError, upload["transfer_num"], 2, "access_ended", 12));
    assert(temporaries(directory) == 0 && engine.status(upload["transfer"])["error"] == "access_ended");
    // A frame for a number this session never opened is answered, nothing else changes.
    upload = beginUpload(engine, directory, "ok.bin", 2);
    sink.frames.clear();
    feed(engine, sink, data(999, 0, "zz", true));
    assert(errorCode(sink.frames.back()) == "unknown_transfer" && decode(sink.frames.back()).number == 999);
    feed(engine, sink, data(upload["transfer_num"], 0, "ok", true));
    assert(engine.commit(upload["transfer"], sha256("ok"), noop)["path"] == directory + "/ok.bin");

    // Crash recovery: a temporary upload is journaled until it is committed or
    // deleted; a daemon that died mid-upload leaves it for recoverJournal().
    const std::string journal = sandbox + "/journal";
    transfer::setJournalDirectory(journal);
    auto entries = [&] {
        unsigned count = 0;
        std::unique_ptr<DIR, decltype(&closedir)> dir(opendir(journal.c_str()), closedir);
        while (auto *entry = readdir(dir.get())) count += entry->d_name[0] != '.';
        return count;
    };
    upload = beginUpload(engine, directory, "journaled.bin", 2);
    assert(entries() == 1);
    feed(engine, sink, data(upload["transfer_num"], 0, "ok", true));
    assert(engine.commit(upload["transfer"], sha256("ok"), noop)["ok"] == true && entries() == 0);
    upload = beginUpload(engine, directory, "journaled.bin", 2, true);
    assert(entries() == 1 && engine.cancel(upload["transfer"], true)["ok"] == true && entries() == 0);
    auto *crashed = new transfer::Engine();   // never destroyed: the daemon died
    beginUpload(*crashed, directory, "crashed.bin", 100);
    assert(temporaries(directory) == 1 && entries() == 1);
    writeFile(journal + "/planted", directory + "/journaled.bin");   // not a temporary upload: kept
    assert(transfer::recoverJournal() == 1);
    assert(temporaries(directory) == 0 && entries() == 0 && readFile(directory + "/journaled.bin") == "ok");
    transfer::setJournalDirectory("");

    // Session end mid-upload deletes the temporary file and closes the directory.
    upload = beginUpload(engine, directory, "partial.bin", 10);
    feed(engine, sink, data(upload["transfer_num"], 0, "12345", false));
    assert(temporaries(directory) == 1 && engine.openDescriptors() == 2);
    assert(engine.closeAll());
    assert(temporaries(directory) == 0 && engine.openDescriptors() == 0 && !exists(directory + "/partial.bin"));
    feed(engine, sink, data(upload["transfer_num"], 5, "67890", true));
    assert(temporaries(directory) == 0);
    std::cout << "uploads: acks, integrity, atomic no-replace, confirmed overwrite, aborts, session-end cleanup and crash recovery passed\n";
}

// --- Protected paths -----------------------------------------------------------

void testFilePolicy() {
    namespace files = rctl::files;
    assert(files::lexical("/a//b/./c/../d") == "/a/b/d" && files::lexical("/../..") == "/" && files::lexical("rel").empty());
    assert(files::lexical(std::string("/a\0b", 4)).empty());
    for (const char *path : {"/etc/hosts", "/private/etc/hosts", "/usr/bin/true", "/System", "/var/mobile/rctl/index.html",
                             "/var/mobile/Library/Preferences/com.greatlove.rctl.relay.plist",
                             "/private/var/mobile/Library/Preferences/com.greatlove.rctl.relay.plist.Ab12Cd",
                             "/private/var/tmp/com.greatlove.rctl.relay.plist.rctl-preserve", "/var/lib/dpkg/status"})
        assert(!files::readAllowed(path));
    assert(files::readAllowed("/") && files::readAllowed("/var") && files::readAllowed("/var/mobile/Media/DCIM/a.jpg"));
    assert(!files::writeAllowed("/") && files::writeAllowed("/var/mobile/Media/DCIM/a.jpg"));

    json result;
    assert(!strcmp(files::stat("/var/mobile/Library/Preferences/com.greatlove.rctl.relay.plist", result), "protected_path"));
    assert(!strcmp(files::stat("/etc/../etc/hosts", result), "protected_path"));
    // Symlinks are resolved before the check, existing or dangling.
    const std::string links = sandbox + "/links";
    mkdir(links.c_str(), 0700);
    symlink("/etc/hosts", (links + "/hosts").c_str());
    symlink("/var/mobile/Library/Preferences/com.greatlove.rctl.relay.plist", (links + "/credential").c_str());
    symlink((links + "/credential").c_str(), (links + "/chain").c_str());
    symlink("/private/etc", (links + "/etcdir").c_str());
    int fd = -1;
    std::string name;
    assert(!strcmp(files::openRead(links + "/hosts", fd, name), "protected_path") && fd < 0);
    assert(!strcmp(files::openRead(links + "/credential", fd, name), "protected_path"));
    assert(!strcmp(files::openRead(links + "/chain", fd, name), "protected_path"));
    assert(!strcmp(files::openRead(links + "/etcdir/hosts", fd, name), "protected_path"));
    assert(!strcmp(files::list(links + "/etcdir", 0, result), "protected_path"));
    assert(!strcmp(files::openRead(links + "/missing", fd, name), "not_found"));

    // Ordinary files and links to them work like the LAN browser.
    writeFile(links + "/plain.txt", "plain");
    symlink((links + "/plain.txt").c_str(), (links + "/alias").c_str());
    assert(files::openRead(links + "/alias", fd, name) == nullptr && fd >= 0 && name == "plain.txt");
    char buffer[8] = {};
    assert(pread(fd, buffer, sizeof buffer, 0) == 5 && !strcmp(buffer, "plain"));
    close(fd);
    assert(!strcmp(files::openRead(links, fd, name), "file_unavailable"));
    assert(files::stat(links + "/alias", result) == nullptr && result["name"] == "alias" && result["size"] == 5 && result["directory"] == false);
    assert(files::list("/", 0, result) == nullptr && !result["items"].empty());

    // Listing: directories first, links to directories are directories, pages bounded.
    const std::string many = sandbox + "/many";
    mkdir(many.c_str(), 0700);
    mkdir((many + "/zdir").c_str(), 0700);
    symlink("/private", (many + "/linkdir").c_str());
    for (int i = 0; i < 1200; ++i) writeFile(many + "/file-" + std::to_string(i), "x");
    assert(files::list(many, 0, result) == nullptr);
    assert(result["items"][0]["name"] == "linkdir" && result["items"][0]["directory"] == true && result["items"][1]["name"] == "zdir");
    size_t total = 0;
    json next = 0;
    while (!next.is_null()) {
        assert(files::list(many, next.get<int64_t>(), result) == nullptr);
        assert(result.dump().size() < 60 * 1024 && result["items"].size() <= 500);
        total += result["items"].size();
        next = result["next"];
    }
    assert(total == 1202);

    // Uploads and deletes refuse protected targets before touching anything,
    // also for a confirmed write outside the user area (allowSystem).
    files::Destination destination;
    assert(!strcmp(files::prepareUpload("/usr/local/bin/tool", 1, false, true, destination), "protected_path"));
    assert(!strcmp(files::prepareUpload(links + "/etcdir/evil", 1, false, true, destination), "protected_path"));
    assert(!strcmp(files::prepareUpload("/var/mobile/Library/Preferences/com.greatlove.rctl.relay.plist", 1, true, true, destination), "protected_path"));
    assert(!strcmp(files::prepareUpload(links + "/.rctl-upload-x.part", 1, true, true, destination), "protected_path"));
    assert(!strcmp(files::prepareUpload(sandbox + "/absent/file", 1, false, true, destination), "not_found"));
    assert(!strcmp(files::prepareUpload(links + "/plain.txt", 1, false, true, destination), "target_exists"));
    // A link is not a file; one into a protected tree is refused as such.
    assert(!strcmp(files::prepareUpload(links + "/etcdir", 1, true, true, destination), "protected_path"));
    assert(!strcmp(files::prepareUpload(links + "/alias", 1, true, true, destination), "file_unavailable"));
    assert(!strcmp(files::prepareUpload(sandbox + "/many", 1, true, true, destination), "file_unavailable"));
    assert(!strcmp(files::prepareUpload(links + "/new.txt", 1ULL << 60, false, true, destination), "insufficient_space"));
    assert(files::prepareUpload(links + "/new.txt", 4, false, true, destination) == nullptr && destination.directory >= 0);
    assert(destination.name == "new.txt" && destination.path.size() > 8);
    close(destination.directory);

    assert(!strcmp(files::remove("/", true), "protected_path"));
    assert(!strcmp(files::remove("/etc/hosts", true), "protected_path"));
    assert(!strcmp(files::remove(links + "/hosts", true), "protected_path"));   // a link into a protected tree
    assert(!strcmp(files::remove(links + "/missing", true), "not_found"));
    assert(!strcmp(files::remove(many, true), "operation_failed"));             // not empty
    assert(files::remove(links + "/alias", true) == nullptr && !exists(links + "/alias") && exists(links + "/plain.txt"));
    assert(files::remove(many + "/zdir", true) == nullptr && !exists(many + "/zdir"));
    writeFile(links + "/.rctl-upload-orphan.part", "x");
    assert(!strcmp(files::openRead(links + "/.rctl-upload-orphan.part", fd, name), "protected_path"));
    assert(files::remove(links + "/.rctl-upload-orphan.part", true) == nullptr);

    // The adapter entry points return internal descriptors only for openers.
    json opened = files::perform("files.open", {{"path", links + "/plain.txt"}});
    assert(opened["_fd"].get<int>() >= 0 && opened["name"] == "plain.txt");
    close(opened["_fd"].get<int>());
    try { files::perform("files.stat", {{"path", "/etc/hosts"}}); assert(false); }
    catch (const transfer::Failure &e) { assert(std::string(e.what()) == "protected_path"); }

    // Package removal: the shared guest list, essential and required packages.
    const std::string database = sandbox + "/status";
    writeFile(database, "Package: essential.test\nEssential: yes\nStatus: install ok installed\n\n"
                        "Package: required.test\nPriority: required\nStatus: install ok installed\n\n"
                        "Package: removed.test\nStatus: deinstall ok config-files\n\n"
                        "Package: ordinary.test\nStatus: install ok installed\n\n");
    for (const char *id : {"com.greatlove.rctl", "dpkg", "apt", "firmware", "ellekit", "mobilesubstrate", "openssh", "essential.test", "required.test"})
        assert(!strcmp(files::packageRemovalRefusal(id, database.c_str()), "protected_package"));
    assert(files::packageRemovalRefusal("ordinary.test", database.c_str()) == nullptr);
    assert(!strcmp(files::packageRemovalRefusal("removed.test", database.c_str()), "not_found"));
    assert(!strcmp(files::packageRemovalRefusal("absent.test", database.c_str()), "not_found"));
    assert(rctl_package_name_protected("openssh") && !rctl_package_name_protected("openssh-extra"));
    assert(!strcmp(files::tweakToggleRefusal("rctlsbcap"), "protected_package") && !strcmp(files::tweakToggleRefusal("RCTLAudio"), "protected_package"));
    assert(files::tweakToggleRefusal("ExampleTweak") == nullptr);
    std::cout << "protected paths (lexical, resolved, dangling, by descriptor), listing pages, upload/delete targets and package policy passed\n";
}

// --- Terminal -----------------------------------------------------------------

struct TerminalOutput : rctl::terminal::Sink {
    std::mutex mutex;
    std::string binary;
    std::vector<std::string> text;
    size_t queued = 0;
    bool open = true;
    size_t buffered() override { std::lock_guard<std::mutex> lock(mutex); return open ? queued : SIZE_MAX; }
    bool send(const void *data, size_t length, bool isBinary) override {
        std::lock_guard<std::mutex> lock(mutex);
        assert(length <= rctl::terminal::frameBytes || !isBinary);
        if (isBinary) binary.append(static_cast<const char *>(data), length);
        else text.emplace_back(static_cast<const char *>(data), length);
        return true;
    }
    bool waitFor(const std::function<bool()> &condition, int milliseconds = 5000) {
        auto until = std::chrono::steady_clock::now() + std::chrono::milliseconds(milliseconds);
        while (std::chrono::steady_clock::now() < until) {
            { std::lock_guard<std::mutex> lock(mutex); if (condition()) return true; }
            std::this_thread::sleep_for(std::chrono::milliseconds(10));
        }
        return false;
    }
};
void type(rctl::terminal::Terminal &terminal, const std::string &line) {
    std::string frame = "\x01" + line;
    terminal.input(reinterpret_cast<const uint8_t *>(frame.data()), frame.size(), true);
}

void testTerminal() {
    auto output = std::make_shared<TerminalOutput>();
    rctl::terminal::Terminal terminal(output);
    const unsigned baseline = rctl_root_shell_count();
    type(terminal, "echo dropped\n");   // before open: dropped
    assert(terminal.status() == json({{"open", false}, {"exit", nullptr}}));
    assert(!strcmp(terminal.resize(80, 24), "terminal_not_open"));
    assert(terminal.open(80, 24) == nullptr);
    assert(!strcmp(terminal.open(80, 24), "terminal_already_open"));
    assert(rctl_root_shell_count() == baseline + 1);
    const pid_t shell = terminal.shell();
    type(terminal, "echo rctl-$((40+2))\n");
    assert(output->waitFor([&] { return output->binary.find("rctl-42") != std::string::npos; }));
    assert(shell > 0 && getpgid(shell) == shell);   // its own session and process group
    assert(output->binary.find("dropped") == std::string::npos);
    // Resize by frame and by operation reach the PTY.
    const std::string resize = std::string("\x02\x00\x78\x00\x28", 5);   // 120 x 40
    terminal.input(reinterpret_cast<const uint8_t *>(resize.data()), resize.size(), true);
    type(terminal, "stty size\n");
    assert(output->waitFor([&] { return output->binary.find("40 120") != std::string::npos; }));
    assert(terminal.resize(100, 30) == nullptr);
    // Text and malformed frames are ignored.
    terminal.input(reinterpret_cast<const uint8_t *>("echo text\n"), 10, false);
    const std::string bad = std::string("\x02\x00\x10\x00\x05", 5);   // 16 columns: out of range
    terminal.input(reinterpret_cast<const uint8_t *>(bad.data()), bad.size(), true);

    // Backpressure: a congested channel stops PTY reads instead of buffering.
    { std::lock_guard<std::mutex> lock(output->mutex); output->queued = 1; output->binary.clear(); }
    type(terminal, "echo paused-output\n");
    std::this_thread::sleep_for(std::chrono::milliseconds(400));
    { std::lock_guard<std::mutex> lock(output->mutex); assert(output->binary.find("paused-output") == std::string::npos); output->queued = 0; }
    terminal.writable();
    assert(output->waitFor([&] { return output->binary.find("paused-output") != std::string::npos; }));

    // A background job in the shell's process group is hung up with it
    // (without job control it stays in that group).
    auto jobPid = [&]() -> pid_t {
        for (size_t at = output->binary.find("job="); at != std::string::npos; at = output->binary.find("job=", at + 1))
            if (isdigit((unsigned char)output->binary[at + 4])) return (pid_t)atoi(output->binary.c_str() + at + 4);
        return 0;
    };
    type(terminal, "set +m; sleep 300 & echo job=$!\n");
    assert(output->waitFor([&] { return jobPid() > 0; }));
    pid_t job = 0;
    { std::lock_guard<std::mutex> lock(output->mutex); job = jobPid(); }
    assert(job > 0 && kill(job, 0) == 0);
    terminal.close();
    assert(kill(shell, 0) == -1 && errno == ESRCH);
    assert(output->waitFor([&] { return kill(job, 0) == -1; }));
    assert(rctl_root_shell_count() == baseline);
    // The hangup ends the shell by the signal (exit null) or it exits on the
    // hangup itself; either way it is reaped and reported exactly once.
    auto status = terminal.status();
    assert(status["open"] == false && (status["exit"].is_null() || status["exit"].is_number_integer()));
    assert(output->text.size() == 1 && json::parse(output->text[0]) == json({{"v", 1}, {"exit", status["exit"]}}));
    terminal.close();   // idempotent

    // A shell that exits on its own is reaped once and reports its status.
    assert(terminal.open(80, 24) == nullptr);
    type(terminal, "exit 3\n");
    assert(output->waitFor([&] { return output->text.size() == 2; }));
    assert(output->text[1] == "{\"v\":1,\"exit\":3}");
    assert(terminal.status() == json({{"open", false}, {"exit", 3}}));
    assert(rctl_root_shell_count() == baseline);

    // The device-wide cap counts LAN shells but refuses only controllers.
    for (unsigned i = rctl_root_shell_count(); i < RCTL_ROOT_SHELL_LIMIT; ++i) assert(rctl_root_shell_reserve(false));
    assert(!strcmp(terminal.open(80, 24), "terminal_limit"));
    assert(rctl_root_shell_reserve(false));   // a LAN terminal still opens
    while (rctl_root_shell_count() > baseline) rctl_root_shell_release();
    assert(terminal.open(80, 24) == nullptr);
    const pid_t last = terminal.shell();
    terminal.close();
    assert(kill(last, 0) == -1 && rctl_root_shell_count() == baseline);
    std::cout << "terminal: open, frames, resize, backpressure, group hangup, natural exit and the shared cap passed\n";
}


// --- Review round 1 -------------------------------------------------------------

// files.write confinement: the user area on the lexical path, after the parent
// and a final link (also a dangling one) are resolved, and by descriptor.
void testWriteArea() {
    namespace files = rctl::files;
    const std::string mobile = sandbox + "/area/mobile", root = sandbox + "/area/root";
    for (const auto &directory : {sandbox + "/area", mobile, mobile + "/Documents", root}) mkdir(directory.c_str(), 0700);
    files::setUserAreaRootsForTesting({mobile});
    writeFile(mobile + "/Documents/own.txt", "own");
    writeFile(root + "/secret.txt", "root");
    symlink(root.c_str(), (mobile + "/Documents/rootlink").c_str());                  // directory link out
    symlink((root + "/secret.txt").c_str(), (mobile + "/Documents/rootfile").c_str());  // file link out
    symlink((root + "/missing/x").c_str(), (mobile + "/Documents/dangling").c_str());   // dangling link out
    symlink((mobile + "/Documents/own.txt").c_str(), (mobile + "/Documents/inner").c_str());
    symlink((mobile + "/Documents/rootfile").c_str(), (mobile + "/Documents/chain").c_str());   // inside, then out

    auto classify = [](const std::string &path, bool &outside) { outside = false; return files::classifyWrite(path, outside); };
    bool outside = false;
    assert(classify(mobile + "/Documents/new.txt", outside) == nullptr && !outside);
    assert(classify(mobile + "/Documents/inner", outside) == nullptr && !outside);
    assert(classify(mobile + "/absent-dir/new.txt", outside) == nullptr && !outside);   // lexical answer; execution decides
    for (const auto &path : {root + "/new.txt", mobile, mobile + "/Documents/rootlink/new.txt", mobile + "/Documents/rootlink",
                             mobile + "/Documents/rootfile", mobile + "/Documents/dangling", mobile + "/Documents/chain",
                             mobile + "/../root/x"})
        assert(classify(path, outside) == nullptr && outside);
    assert(!strcmp(classify("/usr/local/bin/tool", outside), "protected_path"));
    assert(!strcmp(classify("/var/mobile/Library/Preferences/com.greatlove.rctl.relay.plist", outside), "protected_path"));
    assert(!strcmp(classify("relative", outside), "invalid_argument"));

    // Execution without the terminal authority refuses the same targets.
    files::Destination destination;
    assert(files::prepareUpload(mobile + "/Documents/new.txt", 4, false, false, destination) == nullptr);
    close(destination.directory);
    assert(!strcmp(files::prepareUpload(root + "/new.txt", 4, false, false, destination), "outside_user_area"));
    assert(!strcmp(files::prepareUpload(mobile + "/Documents/rootlink/new.txt", 4, false, false, destination), "outside_user_area"));
    assert(!strcmp(files::prepareUpload(mobile + "/../root/new.txt", 4, false, false, destination), "outside_user_area"));
    assert(!strcmp(files::remove(mobile + "/Documents/rootfile", false), "outside_user_area") && exists(mobile + "/Documents/rootfile"));
    assert(!strcmp(files::remove(mobile + "/Documents/dangling", false), "outside_user_area"));
    assert(!strcmp(files::remove(mobile + "/Documents/chain", false), "outside_user_area"));
    assert(!strcmp(files::remove(root + "/secret.txt", false), "outside_user_area") && exists(root + "/secret.txt"));
    // Protected targets stay refused for an authorized system write too.
    assert(!strcmp(files::prepareUpload("/usr/local/bin/tool", 4, false, true, destination), "protected_path"));
    // A confirmed terminal holder writes outside; removing a link never touches its target.
    assert(files::prepareUpload(mobile + "/Documents/rootlink/new.txt", 4, false, true, destination) == nullptr);
    close(destination.directory);
    assert(files::remove(mobile + "/Documents/rootfile", true) == nullptr && exists(root + "/secret.txt"));
    assert(files::remove(mobile + "/Documents/inner", false) == nullptr && exists(mobile + "/Documents/own.txt"));
    assert(files::remove(mobile + "/Documents/own.txt", false) == nullptr);
    // The adapter entry point honors only the dispatcher's marker.
    try { files::perform("files.upload.begin", {{"path", root + "/x"}, {"size", 1}}); assert(false); }
    catch (const transfer::Failure &e) { assert(std::string(e.what()) == "outside_user_area"); }
    json prepared = files::perform("files.upload.begin", {{"path", root + "/x"}, {"size", 1}, {"_system_write", true}});
    close(prepared["_dir_fd"].get<int>());

    // Round 2: a dangling link into a protected path is refused like a
    // resolving one, for every session; a component that cannot be inspected
    // (no search permission) fails closed instead of counting as inside.
    symlink("/usr/local/bin/absent-tool", (mobile + "/Documents/protected-dangling").c_str());
    symlink((mobile + "/Documents/protected-dangling").c_str(), (mobile + "/Documents/protected-chain").c_str());
    for (const char *name : {"/Documents/protected-dangling", "/Documents/protected-chain"}) {
        assert(!strcmp(classify(mobile + name, outside), "protected_path"));
        assert(!strcmp(files::remove(mobile + name, true), "protected_path") && exists(mobile + name));
    }
    assert(!strcmp(classify(mobile + "/Documents/protected-dangling/x", outside), "protected_path"));
    mkdir((mobile + "/Documents/locked").c_str(), 0700);
    mkdir((mobile + "/Documents/locked/inner").c_str(), 0700);
    chmod((mobile + "/Documents/locked").c_str(), 0);
    if (access((mobile + "/Documents/locked/inner").c_str(), F_OK) != 0) {   // not running as root
        assert(classify(mobile + "/Documents/locked/inner/new.txt", outside) == nullptr && outside);
        assert(!strcmp(files::prepareUpload(mobile + "/Documents/locked/new.txt", 4, false, false, destination), "outside_user_area"));
    }
    chmod((mobile + "/Documents/locked").c_str(), 0700);
    // An overwrite never replaces a hard link to the relay credential. Its
    // device path is fixed; a placeholder (never a real credential) is used
    // only when nothing exists there on this host.
    const std::string preserve = "/tmp/com.greatlove.rctl.relay.plist.rctl-preserve";
    if (!exists(preserve)) {
        writeFile(preserve, "placeholder");
        assert(link(preserve.c_str(), (mobile + "/Documents/credential-link").c_str()) == 0);
        assert(!strcmp(files::prepareUpload(mobile + "/Documents/credential-link", 4, true, false, destination), "protected_path"));
        ::unlink((mobile + "/Documents/credential-link").c_str());
        ::unlink(preserve.c_str());
    }
    files::setUserAreaRootsForTesting({"/var/mobile", "/private/var/mobile"});
    assert(files::insideUserArea("/var/mobile/Media/a.jpg") && files::insideUserArea("/private/var/mobile/Documents") &&
           !files::insideUserArea("/var/mobile") && !files::insideUserArea("/var/mobilex/a") && !files::insideUserArea("/var/root/a"));
    std::cout << "files.write user area: lexical, resolved parent, final and dangling links, chains, protected dangling links, unreadable components, credential links, descriptors and the terminal marker passed\n";
}

// Rootless ElleKit links DynamicLibraries to TweakInject; only that alias, or
// the real directory, inside the resolved jailbreak root is accepted.
void testTweakDirectory() {
    namespace files = rctl::files;
    auto layout = [](const std::string &name) {
        const std::string jb = sandbox + "/" + name;
        for (const auto &directory : {jb, jb + "/Library", jb + "/Library/MobileSubstrate", jb + "/usr", jb + "/usr/lib",
                                      jb + "/usr/lib/TweakInject", jb + "/elsewhere"})
            mkdir(directory.c_str(), 0700);
        return jb;
    };
    auto pathOf = [](int fd) { char buffer[PATH_MAX] = {}; assert(fcntl(fd, F_GETPATH, buffer) == 0); close(fd); return std::string(buffer); };
    const std::string rootful = layout("rootful");
    mkdir((rootful + "/Library/MobileSubstrate/DynamicLibraries").c_str(), 0700);
    int fd = files::openTweakDirectory(rootful);
    assert(fd >= 0 && pathOf(fd) == rootful + "/Library/MobileSubstrate/DynamicLibraries");
    const std::string rootless = layout("rootless");
    symlink((rootless + "/usr/lib/TweakInject").c_str(), (rootless + "/Library/MobileSubstrate/DynamicLibraries").c_str());
    fd = files::openTweakDirectory(rootless + "/");
    assert(fd >= 0 && pathOf(fd) == rootless + "/usr/lib/TweakInject");
    // A jailbreak root reached through a link resolves the same way.
    symlink(rootless.c_str(), (sandbox + "/jb-alias").c_str());
    fd = files::openTweakDirectory(sandbox + "/jb-alias");
    assert(fd >= 0 && pathOf(fd) == rootless + "/usr/lib/TweakInject");
    const std::string redirected = layout("redirected");
    symlink((redirected + "/elsewhere").c_str(), (redirected + "/Library/MobileSubstrate/DynamicLibraries").c_str());
    assert(files::openTweakDirectory(redirected) == -1);
    const std::string escaping = layout("escaping");
    symlink((rootless + "/usr/lib/TweakInject").c_str(), (escaping + "/Library/MobileSubstrate/DynamicLibraries").c_str());
    assert(files::openTweakDirectory(escaping) == -1);   // another tree's TweakInject
    const std::string missing = layout("missing");
    assert(files::openTweakDirectory(missing) == -1 && files::openTweakDirectory("") == -1);
    std::cout << "tweak directory: rootful directory, rootless TweakInject alias and rejected redirections passed\n";
}

// A peer that floods frames and stops reading: acks and error frames stop at
// the control bound instead of growing the send queue.
void testControlFrameBound() {
    const std::string directory = sandbox + "/flood";
    mkdir(directory.c_str(), 0700);
    transfer::Engine engine;
    transfer::UploadTarget target;
    target.directory = open(directory.c_str(), O_RDONLY | O_DIRECTORY);
    target.name = "object";
    target.path = directory + "/object";
    auto opened = engine.openWrite(target, 8, "files.write");
    RecordingSink sink;   // accumulates: nothing is ever read
    const auto bogus = transfer::encode(0, 999, 0, "x", 1);
    for (int i = 0; i < 20000; ++i) engine.receive(reinterpret_cast<const uint8_t *>(bogus.data()), bogus.size(), sink);
    assert(sink.queued <= transfer::controlQueueLimit + transfer::headerBytes + 64);
    assert(sink.frames.size() < 20000 / 4);
    // The upload itself is unaffected; with room again its ack goes out.
    sink.queued = 0;
    sink.frames.clear();
    const auto data = transfer::encode(transfer::FlagEof, opened["transfer_num"], 0, "12345678", 8);
    engine.receive(reinterpret_cast<const uint8_t *>(data.data()), data.size(), sink);
    assert(sink.frames.size() == 1 && decode(sink.frames[0]).flags == transfer::FlagAck);
    // A repeated eof is refused once and ends the upload; later frames name an
    // ended transfer and stop at the bound as well.
    sink.frames.clear();
    const auto again = transfer::encode(transfer::FlagEof, opened["transfer_num"], 8, nullptr, 0);
    engine.receive(reinterpret_cast<const uint8_t *>(again.data()), again.size(), sink);
    assert(sink.frames.size() == 1 && errorCode(sink.frames[0]) == "size_mismatch");
    assert(engine.status(opened["transfer"])["state"] == "failed" && temporaries(directory) == 0);
    sink.queued = transfer::controlQueueLimit + 1;
    sink.frames.clear();
    for (int i = 0; i < 100; ++i) engine.receive(reinterpret_cast<const uint8_t *>(again.data()), again.size(), sink);
    assert(sink.frames.empty());
    assert(engine.closeAll());
    std::cout << "control frames: flood bounded, acks resume with room, repeated eof refused once\n";
}

// finish() rehashes a resumed download from byte 0; it stops when asked.
void testFinishCancellation() {
    const std::string path = sandbox + "/rehash.bin";
    writeFile(path, randomBytes(3 * 1024 * 1024 + 7));
    transfer::Engine engine;
    RecordingSink sink;
    auto opened = engine.openRead(open(path.c_str(), O_RDONLY), "rehash.bin", "files.read", 2 * 1024 * 1024, "");
    download(engine, sink, opened["transfer_num"], 3 * 1024 * 1024 + 7, 2 * 1024 * 1024);
    unsigned polls = 0;
    try { engine.finish(opened["transfer"], [&] { return ++polls > 1; }); assert(false); }
    catch (const transfer::Failure &e) { assert(std::string(e.what()) == "access_ended"); }
    assert(polls == 2);   // stopped at the second 1 MiB boundary, not after 3 MiB
    // The transfer stays; an uncancelled finish completes it.
    assert(engine.finish(opened["transfer"], [] { return false; })["size"] == 3 * 1024 * 1024 + 7);
    std::cout << "finish: a resumed download's rehash stops promptly when cancelled\n";
}

// Closing the transfer channel ends the engine with its own answer: every
// descriptor and temporary upload goes, later operations say why, and the
// session end that follows changes nothing.
void testCloseWithReason() {
    const std::string directory = sandbox + "/close-reason";
    mkdir(directory.c_str(), 0700);
    writeFile(directory + "/object", "abc");
    transfer::Engine engine;
    auto read = engine.openRead(open((directory + "/object").c_str(), O_RDONLY), "object", "files.read", 0, "");
    transfer::UploadTarget target;
    target.directory = open(directory.c_str(), O_RDONLY | O_DIRECTORY);
    target.name = "upload";
    target.path = directory + "/upload";
    engine.openWrite(target, 4, "files.write");
    assert(engine.openDescriptors() == 3 && temporaries(directory) == 1);
    assert(engine.closeAll("operation_unavailable") && engine.openDescriptors() == 0 && temporaries(directory) == 0);
    assert(engine.closeAll());   // the session end afterwards: idempotent, keeps the first answer
    try { engine.status(read["transfer"]); assert(false); } catch (const transfer::Failure &e) { assert(std::string(e.what()) == "operation_unavailable"); }
    try { engine.openRead(open((directory + "/object").c_str(), O_RDONLY), "object", "files.read", 0, ""); assert(false); }
    catch (const transfer::Failure &e) { assert(std::string(e.what()) == "operation_unavailable"); }
    std::cout << "engine closed by its channel: everything released, later operations answer operation_unavailable\n";
}

// The lease check precedes loosening the temporary file's permissions.
void testCommitChecksBeforeEffect() {
    const std::string directory = sandbox + "/commit-order";
    mkdir(directory.c_str(), 0700);
    transfer::Engine engine;
    transfer::UploadTarget target;
    target.directory = open(directory.c_str(), O_RDONLY | O_DIRECTORY);
    target.name = "object";
    target.path = directory + "/object";
    auto opened = engine.openWrite(target, 3, "files.write");
    RecordingSink sink;
    const auto data = transfer::encode(transfer::FlagEof, opened["transfer_num"], 0, "abc", 3);
    engine.receive(reinterpret_cast<const uint8_t *>(data.data()), data.size(), sink);
    struct Retired {};
    try { engine.commit(opened["transfer"], sha256("abc"), [] { throw Retired(); }); assert(false); } catch (const Retired &) {}
    std::unique_ptr<DIR, decltype(&closedir)> dir(opendir(directory.c_str()), closedir);
    unsigned checked = 0;
    while (auto *entry = readdir(dir.get())) {
        if (strncmp(entry->d_name, ".rctl-upload-", 13)) continue;
        struct stat st {};
        assert(stat((directory + "/" + entry->d_name).c_str(), &st) == 0 && (st.st_mode & 07777) == 0600);
        ++checked;
    }
    assert(checked == 1 && !exists(directory + "/object"));
    assert(engine.closeAll() && temporaries(directory) == 0);
    std::cout << "commit: a retired lease leaves the private temporary file untouched\n";
}

// A file name that is not UTF-8 is skipped instead of failing the listing.
void testNonUTF8Listing() {
    const std::string directory = sandbox + "/names";
    mkdir(directory.c_str(), 0700);
    writeFile(directory + "/plain.txt", "x");
    namespace files = rctl::files;
    assert(files::validUTF8("plain") && files::validUTF8("caf\xc3\xa9") && files::validUTF8("\xf0\x9f\x93\x84"));
    for (const char *bad : {"\xff", "\xc3", "\xc0\xaf", "\xe0\x80\xaf", "\xed\xa0\x80", "\xf4\x90\x80\x80", "a\x80" "b"})
        assert(!files::validUTF8(bad));
    const std::string bad = directory + "/bad-\xff\xfe.txt";
    int fd = open(bad.c_str(), O_WRONLY | O_CREAT, 0600);
    if (fd < 0) {   // the host filesystem refuses such names: nothing to list
        std::cout << "non-UTF-8 names: validator passed; the host filesystem refuses such names, listing skip not exercised\n";
        return;
    }
    close(fd);
    json result;
    assert(rctl::files::list(directory, 0, result) == nullptr);
    assert(result["items"].size() == 1 && result["items"][0]["name"] == "plain.txt");
    assert(!result.dump().empty());   // strict serialization succeeds
    std::cout << "non-UTF-8 names are skipped in listings\n";
}

} // namespace

int main(int argc, char **argv) {
    char base[] = "/tmp/rctl-controller-channels.XXXXXX";
    assert(mkdtemp(base));
    char resolved[PATH_MAX];
    assert(realpath(base, resolved));
    sandbox = resolved;
    const std::string fixtures = argc > 1 ? argv[1] : "protocol/fixtures";
    signal(SIGPIPE, SIG_IGN);
    testTransferFixtures(fixtures + "/controller-transfer-v2.json");
    testEngineAgainstFixtures(fixtures + "/controller-transfer-v2.json");
    testTerminalFixtures(fixtures + "/controller-terminal-v1.json");
    testDownloads();
    testUploads();
    testFilePolicy();
    testWriteArea();
    testTweakDirectory();
    testControlFrameBound();
    testFinishCancellation();
    testCommitChecksBeforeEffect();
    testCloseWithReason();
    testNonUTF8Listing();
    testTerminal();
    std::string command = "rm -rf '" + sandbox + "'";
    (void)system(command.c_str());
    std::cout << "controller channel tests passed\n";
    return 0;
}
