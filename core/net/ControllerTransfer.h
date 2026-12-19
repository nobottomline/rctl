#pragma once
// Controller transfer v2 (protocol/datachannel/controller-transfer-v2.md):
// the 16-byte framing, a receiver of its rules usable from either side, and
// the per-session engine that streams owned descriptors into the channel and
// writes uploads to a private temporary file. No device policy lives here: the
// adapter resolves and authorizes paths and hands over open descriptors.
#include <streambuf>
#include <nlohmann/json.hpp>
#include <CommonCrypto/CommonDigest.h>
#include <sys/stat.h>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <stdexcept>
#include <string>
#include <string_view>

namespace rctl::transfer {

inline constexpr size_t headerBytes = 16;
inline constexpr size_t maxPayload = 65536;     // receivers accept up to file_chunk_bytes
inline constexpr size_t sendPayload = 16384;    // what the device sends, see the contract
// libdatachannel's bufferedAmount counts only what it had to queue above
// usrsctp's own send buffer (1 MiB per association), in one FIFO shared by
// every channel of the PeerConnection. The pump stops as soon as anything is
// queued there, so the transport's buffer is the in-flight window and a
// control or audio message never waits behind more than one transfer frame.
inline constexpr size_t queueLimit = 0;   // stop reading once more than this is queued
inline constexpr size_t lowWater = 0;     // channel threshold that resumes the pump
// Acks and error frames answer the controller's own frames. A peer that sends
// them faster than it reads would otherwise grow the association's shared
// send queue without bound; above this many queued bytes they are dropped.
inline constexpr size_t controlQueueLimit = 64 * 1024;
inline constexpr uint64_t ackBytes = 1 << 20;
inline constexpr unsigned maxReads = 4;
inline constexpr unsigned maxUploads = 1;
inline constexpr uint64_t spaceMargin = 64ULL << 20;

enum : uint8_t { FlagEof = 1, FlagError = 2, FlagAck = 4 };
enum class Side : uint8_t { Device, Controller };
enum class Kind : uint8_t { Read, Write };

struct Frame {
    uint8_t flags = 0;
    uint32_t number = 0;
    uint64_t offset = 0;
    const uint8_t *payload = nullptr;
    size_t length = 0;
};

std::string encode(uint8_t flags, uint32_t number, uint64_t offset, const void *payload = nullptr, size_t length = 0);
bool knownError(std::string_view code);

// The framing rules of the contract for one association, from either side.
// It mirrors protocol/check.mjs: a frame is valid only if it is well formed,
// names a live transfer and continues it from the right sender at the right
// offset (an upload's eof frame is its last). accept() returns nullptr for a
// valid frame or the contract error.
class Receiver {
public:
    void expect(uint32_t number, Kind kind, uint64_t size, uint64_t offset = 0);
    void end(uint32_t number);
    void forget(uint32_t number);
    // `parsed` is filled whenever the header was readable, also on rejection.
    const char *accept(const uint8_t *bytes, size_t length, Side from, Frame *parsed = nullptr, bool *headerRead = nullptr);

private:
    struct State {
        Kind kind;
        uint64_t size, next, acked, written;
        bool ended = false, eof = false;
    };
    std::map<uint32_t, State> states;
};

// A contract error code raised by an engine operation.
struct Failure : std::runtime_error { using std::runtime_error::runtime_error; };

// The session's controller-transfer channel.
struct Sink {
    virtual ~Sink() = default;
    // Bytes queued in the channel; SIZE_MAX while it cannot send (not open,
    // retired or closed).
    virtual size_t buffered() = 0;
    virtual bool send(const std::string &frame) = 0;
};

// An authorized upload destination: an open directory and the entry name in
// it. The engine owns `directory` from the moment it is passed in.
struct UploadTarget {
    int directory = -1;
    std::string name, path;
    bool overwrite = false;
};

class Engine {
public:
    Engine() = default;
    Engine(const Engine &) = delete;
    Engine &operator=(const Engine &) = delete;
    ~Engine();

    // Takes ownership of `fd` (closed on failure). Throws Failure.
    nlohmann::json openRead(int fd, const std::string &name, const std::string &scope, uint64_t offset, const std::string &etag);
    nlohmann::json openWrite(UploadTarget target, uint64_t size, const std::string &scope);
    // The opening operation's scope, or empty for a handle this session does not own.
    std::string scopeOf(const std::string &handle);
    nlohmann::json status(const std::string &handle);
    // `cancelled` is polled while a resumed download is rehashed; when it
    // returns true the call ends with access_ended and the transfer stays.
    nlohmann::json finish(const std::string &handle, const std::function<bool()> &cancelled = {});
    // `uploadOnly` refuses a read handle (files.upload.cancel).
    nlohmann::json cancel(const std::string &handle, bool uploadOnly);
    // `beforeEffect` runs immediately before the file is linked into place and
    // may throw (a lease check); nothing changes on disk in that case.
    nlohmann::json commit(const std::string &handle, const std::string &sha256, const std::function<void()> &beforeEffect);

    // Streams read transfers round robin until the channel queues a frame.
    void pump(Sink &sink);
    // One controller-to-device frame.
    void receive(const uint8_t *bytes, size_t length, Sink &sink);
    // Ends the session, or its controller-transfer channel: closes every
    // descriptor and deletes temporary uploads, and from then on every
    // operation fails with `code`. Idempotent; false while a temporary file
    // could not be removed, and a later call retries it.
    bool closeAll(const char *code = "access_ended");

    // Diagnostics for tests.
    size_t openDescriptors();

private:
    enum class State : uint8_t { Active, Complete, Failed };
    struct Transfer {
        Kind kind = Kind::Read;
        State state = State::Active;
        std::string handle, scope, name, etag, error;
        uint32_t number = 0;
        uint64_t size = 0, start = 0, offset = 0, acked = 0;
        int fd = -1;
        CC_SHA256_CTX sha{};
        bool hashing = false;
        struct stat identity {};
        int directory = -1;
        std::string temp, target, path, journal;
        bool overwrite = false;
    };
    using Pointer = std::shared_ptr<Transfer>;

    Pointer find(const std::string &handle);
    uint32_t allocateNumber();
    void release(const Pointer &transfer);
    void fail(const Pointer &transfer, const std::string &code);
    void erase(const Pointer &transfer);
    bool removeTemporary(Transfer &transfer);
    void reject(Sink &sink, uint32_t number, const char *code);
    unsigned holding(Kind kind);

    std::mutex mutex;
    bool closed = false;
    const char *closedCode = "access_ended";   // what operations answer once closed
    uint32_t nextNumber = 1, lastServed = 0;
    Receiver receiver;
    std::map<std::string, Pointer> handles;
    std::map<uint32_t, Pointer> numbers;
    std::deque<std::string> tombstones;     // failed handles kept for status
    std::deque<Pointer> pendingCleanup;     // temporary files a retry must remove
};

// Lowercase hex identity of an object version: device, inode, size, mtime.
std::string etagFor(const struct stat &st);

// Crash recovery for temporary uploads. While a journal directory is set, each
// temporary file is recorded there until it is committed or deleted, so a
// daemon that died mid-upload leaves nothing behind once recoverJournal() runs
// at the next start. Creates the directory (0700) if needed.
void setJournalDirectory(const std::string &directory);
// Deletes temporary uploads recorded by a previous process; returns how many.
unsigned recoverJournal();

} // namespace rctl::transfer
