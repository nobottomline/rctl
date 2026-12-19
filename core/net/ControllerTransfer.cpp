// Controller transfer v2 engine. See ControllerTransfer.h and
// protocol/datachannel/controller-transfer-v2.md.
#include "net/ControllerTransfer.h"
#include "net/OperationDispatch.h"
#include "protocol/ControllerOperations.generated.h"
#include <algorithm>
#include <cctype>
#include <cerrno>
#include <cinttypes>
#include <cstdio>
#include <climits>
#include <cstring>
#include <dirent.h>
#include <fcntl.h>
#include <memory>
#include <vector>
#include <set>
#include <unistd.h>

namespace rctl::transfer {
namespace {

void putBigEndian(uint8_t *out, uint64_t value, int bytes) {
    for (int i = bytes - 1; i >= 0; --i) { out[i] = uint8_t(value); value >>= 8; }
}
uint64_t getBigEndian(const uint8_t *in, int bytes) {
    uint64_t value = 0;
    for (int i = 0; i < bytes; ++i) value = (value << 8) | in[i];
    return value;
}
std::string hex(const uint8_t *data, size_t length) {
    static const char digits[] = "0123456789abcdef";
    std::string out(length * 2, '0');
    for (size_t i = 0; i < length; ++i) { out[2 * i] = digits[data[i] >> 4]; out[2 * i + 1] = digits[data[i] & 15]; }
    return out;
}
std::string digest(CC_SHA256_CTX context) {   // by value: finalizing does not end the running hash
    uint8_t bytes[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(bytes, &context);
    return hex(bytes, sizeof bytes);
}
bool sameObject(const struct stat &a, const struct stat &b) {
    return a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_size == b.st_size &&
           a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec;
}
const char *writeError(int error) { return error == ENOSPC || error == EDQUOT ? "insufficient_space" : "file_unavailable"; }
bool writeAll(int fd, const uint8_t *data, size_t length, uint64_t offset) {
    while (length) {
        ssize_t written = pwrite(fd, data, length, (off_t)offset);
        if (written < 0 && errno == EINTR) continue;
        if (written <= 0) { if (written == 0) errno = EIO; return false; }
        data += written; length -= (size_t)written; offset += (uint64_t)written;
    }
    return true;
}
int syncFile(int fd) {
    int rc;
    do { rc = fsync(fd); } while (rc < 0 && errno == EINTR);
    return rc;
}
struct Descriptor {
    int fd;
    ~Descriptor() { if (fd >= 0) ::close(fd); }
};
constexpr size_t kTombstones = 16;
constexpr char kUploadPrefix[] = ".rctl-upload-";
constexpr char kUploadSuffix[] = ".part";

std::mutex journalMutex;
std::string journalDirectory;

std::string lowercaseToken() {
    std::string token = rctl::ops::opaqueToken();
    std::transform(token.begin(), token.end(), token.begin(), [](unsigned char c) { return (char)std::tolower(c); });
    return token;
}
// Records the absolute path of a temporary upload; returns the entry name, or
// empty when journaling is off or the record could not be made durable.
std::string journalRecord(const std::string &path) {
    std::lock_guard<std::mutex> lock(journalMutex);
    if (journalDirectory.empty()) return {};
    const std::string entry = lowercaseToken();
    Descriptor fd{open((journalDirectory + "/" + entry).c_str(), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600)};
    if (fd.fd < 0) return {};
    if (!writeAll(fd.fd, reinterpret_cast<const uint8_t *>(path.data()), path.size(), 0) || syncFile(fd.fd) != 0) {
        unlink((journalDirectory + "/" + entry).c_str());
        return {};
    }
    return entry;
}
void journalForget(std::string &entry) {
    if (entry.empty()) return;
    std::lock_guard<std::mutex> lock(journalMutex);
    if (!journalDirectory.empty()) unlink((journalDirectory + "/" + entry).c_str());
    entry.clear();
}
bool temporaryUploadName(const std::string &name) {
    return name.size() > sizeof kUploadPrefix + sizeof kUploadSuffix - 2 &&
           name.compare(0, sizeof kUploadPrefix - 1, kUploadPrefix) == 0 &&
           name.compare(name.size() - (sizeof kUploadSuffix - 1), sizeof kUploadSuffix - 1, kUploadSuffix) == 0;
}

} // namespace

void setJournalDirectory(const std::string &directory) {
    std::lock_guard<std::mutex> lock(journalMutex);
    if (!directory.empty()) mkdir(directory.c_str(), 0700);
    journalDirectory = directory;
}

unsigned recoverJournal() {
    std::lock_guard<std::mutex> lock(journalMutex);
    if (journalDirectory.empty()) return 0;
    Descriptor directory{open(journalDirectory.c_str(), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)};
    if (directory.fd < 0) return 0;
    int scan = fcntl(directory.fd, F_DUPFD_CLOEXEC, 0);
    if (scan < 0) return 0;
    std::unique_ptr<DIR, decltype(&closedir)> stream(fdopendir(scan), closedir);
    if (!stream) { ::close(scan); return 0; }
    std::vector<std::string> entries;
    while (auto *item = readdir(stream.get()))
        if (item->d_name[0] != '.') entries.emplace_back(item->d_name);
    unsigned removed = 0;
    for (const auto &entry : entries) {
        char path[PATH_MAX] = {};
        Descriptor record{openat(directory.fd, entry.c_str(), O_RDONLY | O_NOFOLLOW | O_CLOEXEC)};
        ssize_t length = record.fd < 0 ? -1 : pread(record.fd, path, sizeof path - 1, 0);
        // Only a file that is unmistakably a temporary upload is deleted, and
        // never through a link.
        if (length > 0 && path[0] == '/') {
            std::string target(path, (size_t)length);
            const auto slash = target.find_last_of('/');
            struct stat st {};
            if (temporaryUploadName(target.substr(slash + 1)) && lstat(target.c_str(), &st) == 0 && S_ISREG(st.st_mode) &&
                unlink(target.c_str()) == 0) ++removed;
        }
        unlinkat(directory.fd, entry.c_str(), 0);
    }
    return removed;
}

std::string encode(uint8_t flags, uint32_t number, uint64_t offset, const void *payload, size_t length) {
    std::string frame(headerBytes + length, '\0');
    auto *bytes = reinterpret_cast<uint8_t *>(&frame[0]);
    bytes[0] = 2;
    bytes[1] = flags;
    putBigEndian(bytes + 2, number, 4);
    putBigEndian(bytes + 6, offset, 8);
    if (length) memcpy(bytes + headerBytes, payload, length);
    return frame;
}

bool knownError(std::string_view code) {
    static const std::set<std::string_view> errors(std::begin(rctl::controller::errors), std::end(rctl::controller::errors));
    return errors.count(code) != 0;
}

std::string etagFor(const struct stat &st) {
    char text[96];
    snprintf(text, sizeof text, "%llx-%llx-%llx-%llx.%lx", (unsigned long long)st.st_dev, (unsigned long long)st.st_ino,
             (unsigned long long)st.st_size, (unsigned long long)st.st_mtimespec.tv_sec, (unsigned long)st.st_mtimespec.tv_nsec);
    return text;
}

// --- Receiver -----------------------------------------------------------------

void Receiver::expect(uint32_t number, Kind kind, uint64_t size, uint64_t offset) {
    states[number] = State{kind, size, offset, 0, offset};
}
void Receiver::end(uint32_t number) {
    auto it = states.find(number);
    if (it != states.end()) it->second.ended = true;
}
void Receiver::forget(uint32_t number) { states.erase(number); }

const char *Receiver::accept(const uint8_t *bytes, size_t length, Side from, Frame *parsed, bool *headerRead) {
    if (headerRead) *headerRead = false;
    if (!bytes || length < headerBytes) return "invalid_frame";
    Frame frame;
    frame.flags = bytes[1];
    frame.number = (uint32_t)getBigEndian(bytes + 2, 4);
    frame.offset = getBigEndian(bytes + 6, 8);
    frame.payload = bytes + headerBytes;
    frame.length = length - headerBytes;
    if (parsed) *parsed = frame;
    if (headerRead) *headerRead = true;
    if (bytes[0] != 2 || (frame.flags & ~7) || bytes[14] || bytes[15]) return "invalid_frame";
    const bool eof = frame.flags & FlagEof, error = frame.flags & FlagError, ack = frame.flags & FlagAck;
    if ((error && (eof || ack)) || (ack && eof) || frame.length > maxPayload) return "invalid_frame";
    if (ack && frame.length) return "invalid_frame";
    if (error && (frame.length > 64 || !knownError(std::string_view(reinterpret_cast<const char *>(frame.payload), frame.length))))
        return "invalid_frame";
    auto it = states.find(frame.number);
    if (frame.number == 0 || it == states.end() || it->second.ended) return "unknown_transfer";
    State &state = it->second;
    if (error) { state.ended = true; return nullptr; }
    if (ack) {
        if (from != Side::Device || state.kind != Kind::Write) return "invalid_frame";
        if (frame.offset < state.acked || frame.offset > state.written) return "offset_mismatch";
        state.acked = frame.offset;
        return nullptr;
    }
    const Side sender = state.kind == Kind::Read ? Side::Device : Side::Controller;
    if (from != sender) return "invalid_frame";
    // An upload's eof frame was its last: anything after it, even an empty
    // frame at the end offset, lies beyond the declared size.
    if (state.eof) return "size_mismatch";
    if (frame.offset != state.next) return "offset_mismatch";
    if (frame.length > state.size - state.next) return "size_mismatch";
    state.next += frame.length;
    state.written = state.next;
    if (eof) {
        if (state.next != state.size) return "size_mismatch";
        if (state.kind == Kind::Read) state.ended = true;
        else state.eof = true;
    }
    return nullptr;
}

// --- Engine -------------------------------------------------------------------

Engine::~Engine() { closeAll(); }

Engine::Pointer Engine::find(const std::string &handle) {
    auto it = handles.find(handle);
    if (it == handles.end()) throw Failure("unknown_transfer");
    return it->second;
}

uint32_t Engine::allocateNumber() {
    for (;;) {
        uint32_t number = nextNumber++;
        if (nextNumber == 0) nextNumber = 1;
        if (number != 0 && !numbers.count(number)) return number;
    }
}

unsigned Engine::holding(Kind kind) {
    unsigned count = 0;
    for (const auto &entry : handles)
        if (entry.second->kind == kind && entry.second->state != State::Failed) ++count;
    return count;
}

bool Engine::removeTemporary(Transfer &transfer) {
    if (transfer.temp.empty()) { journalForget(transfer.journal); return true; }
    if (transfer.directory >= 0 && unlinkat(transfer.directory, transfer.temp.c_str(), 0) != 0 && errno != ENOENT) return false;
    transfer.temp.clear();
    journalForget(transfer.journal);
    return true;
}

// Closes descriptors and deletes a temporary upload. A temporary file that
// cannot be removed keeps its directory open for the session-end retry.
void Engine::release(const Pointer &transfer) {
    if (transfer->fd >= 0) { ::close(transfer->fd); transfer->fd = -1; }
    if (!removeTemporary(*transfer)) {
        if (std::find(pendingCleanup.begin(), pendingCleanup.end(), transfer) == pendingCleanup.end()) pendingCleanup.push_back(transfer);
        return;
    }
    if (transfer->directory >= 0) { ::close(transfer->directory); transfer->directory = -1; }
}

void Engine::erase(const Pointer &transfer) {
    release(transfer);
    handles.erase(transfer->handle);
    auto number = numbers.find(transfer->number);
    if (number != numbers.end() && number->second == transfer) numbers.erase(number);
    receiver.forget(transfer->number);
    tombstones.erase(std::remove(tombstones.begin(), tombstones.end(), transfer->handle), tombstones.end());
}

// Ends a transfer and frees what it holds; its handle stays readable through
// transfer.status until the session cancels it or the tombstones roll over.
void Engine::fail(const Pointer &transfer, const std::string &code) {
    if (transfer->state == State::Failed) return;
    transfer->state = State::Failed;
    transfer->error = code;
    release(transfer);
    receiver.end(transfer->number);
    tombstones.push_back(transfer->handle);
    while (tombstones.size() > kTombstones) {
        auto oldest = handles.find(tombstones.front());
        tombstones.pop_front();
        if (oldest != handles.end() && oldest->second->state == State::Failed) erase(oldest->second);
    }
}

void Engine::reject(Sink &sink, uint32_t number, const char *code) {
    if (!number || sink.buffered() > controlQueueLimit) return;
    uint64_t offset = 0;
    auto it = numbers.find(number);
    if (it != numbers.end()) offset = it->second->offset;
    sink.send(encode(FlagError, number, offset, code, strlen(code)));
}

nlohmann::json Engine::openRead(int fd, const std::string &name, const std::string &scope, uint64_t offset, const std::string &etag) {
    Descriptor guard{fd};
    std::lock_guard<std::mutex> lock(mutex);
    if (closed) throw Failure(closedCode);
    struct stat st {};
    if (fd < 0 || fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 0) throw Failure("file_unavailable");
    const auto tag = etagFor(st);
    if (!etag.empty() && etag != tag) throw Failure("etag_mismatch");
    if (offset > (uint64_t)st.st_size) throw Failure("invalid_argument");
    if (holding(Kind::Read) >= maxReads) throw Failure("transfer_limit");
    auto transfer = std::make_shared<Transfer>();
    transfer->kind = Kind::Read;
    transfer->handle = rctl::ops::opaqueToken();
    transfer->scope = scope;
    transfer->name = name;
    transfer->etag = tag;
    transfer->number = allocateNumber();
    transfer->size = (uint64_t)st.st_size;
    transfer->start = transfer->offset = offset;
    transfer->identity = st;
    transfer->hashing = offset == 0;
    if (transfer->hashing) CC_SHA256_Init(&transfer->sha);
    transfer->fd = fd;
    guard.fd = -1;
    handles[transfer->handle] = transfer;
    numbers[transfer->number] = transfer;
    receiver.expect(transfer->number, Kind::Read, transfer->size, offset);
    return {{"transfer", transfer->handle}, {"transfer_num", transfer->number}, {"size", transfer->size},
            {"name", name}, {"etag", tag}};
}

nlohmann::json Engine::openWrite(UploadTarget target, uint64_t size, const std::string &scope) {
    Descriptor guard{target.directory};
    std::lock_guard<std::mutex> lock(mutex);
    if (closed) throw Failure(closedCode);
    if (holding(Kind::Write) >= maxUploads) throw Failure("upload_in_progress");
    if (target.directory < 0 || target.name.empty()) throw Failure("operation_failed");
    auto transfer = std::make_shared<Transfer>();
    transfer->kind = Kind::Write;
    transfer->handle = rctl::ops::opaqueToken();
    transfer->scope = scope;
    transfer->name = target.name;
    transfer->target = target.name;
    transfer->path = target.path;
    transfer->overwrite = target.overwrite;
    transfer->size = size;
    transfer->temp = kUploadPrefix + lowercaseToken() + kUploadSuffix;
    // A private file next to the target, so the commit is a same-directory
    // link or rename. O_EXCL|O_NOFOLLOW never opens an existing entry.
    int fd = openat(target.directory, transfer->temp.c_str(), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd < 0) throw Failure(errno == ENOSPC || errno == EDQUOT ? "insufficient_space" : "operation_failed");
    transfer->fd = fd;
    transfer->directory = target.directory;
    guard.fd = -1;
    const auto slash = target.path.find_last_of('/');
    if (slash != std::string::npos) transfer->journal = journalRecord(target.path.substr(0, slash + 1) + transfer->temp);
    transfer->number = allocateNumber();
    transfer->hashing = true;
    CC_SHA256_Init(&transfer->sha);
    handles[transfer->handle] = transfer;
    numbers[transfer->number] = transfer;
    receiver.expect(transfer->number, Kind::Write, size, 0);
    return {{"transfer", transfer->handle}, {"transfer_num", transfer->number}, {"offset", 0}, {"size", size},
            {"name", target.name}};
}

std::string Engine::scopeOf(const std::string &handle) {
    std::lock_guard<std::mutex> lock(mutex);
    auto it = handles.find(handle);
    return it == handles.end() || closed ? std::string() : it->second->scope;
}

nlohmann::json Engine::status(const std::string &handle) {
    std::lock_guard<std::mutex> lock(mutex);
    if (closed) throw Failure(closedCode);
    auto transfer = find(handle);
    const char *state = transfer->state == State::Active ? "active" : transfer->state == State::Complete ? "complete" : "failed";
    nlohmann::json result = {{"offset", transfer->offset}, {"size", transfer->size}, {"state", state}};
    if (transfer->state == State::Failed) result["error"] = transfer->error;
    return result;
}

nlohmann::json Engine::finish(const std::string &handle, const std::function<bool()> &cancelled) {
    Pointer transfer;
    Descriptor copy{-1};
    std::string sha;
    {
        std::lock_guard<std::mutex> lock(mutex);
        if (closed) throw Failure(closedCode);
        transfer = find(handle);
        if (transfer->kind != Kind::Read) throw Failure("invalid_argument");
        if (transfer->state == State::Failed) {
            const auto code = transfer->error;
            erase(transfer);
            throw Failure(code);
        }
        if (transfer->state != State::Complete) throw Failure("size_mismatch");
        if (transfer->hashing) sha = digest(transfer->sha);
        // The digest covers bytes 0..size even for a resumed transfer. Hash a
        // duplicate outside the lock so a large rehash never stalls frames.
        copy.fd = fcntl(transfer->fd, F_DUPFD_CLOEXEC, 0);
        if (copy.fd < 0) { fail(transfer, "file_unavailable"); erase(transfer); throw Failure("file_unavailable"); }
    }
    bool readable = true;
    if (sha.empty()) {
        CC_SHA256_CTX context;
        CC_SHA256_Init(&context);
        static thread_local uint8_t buffer[maxPayload];
        for (uint64_t offset = 0; offset < transfer->size && readable;) {
            // Poll every 1 MiB: session end, lease loss and closeAll stop a
            // multi-gigabyte rehash promptly.
            if (offset % (1u << 20) == 0) {
                const char *stop = cancelled && cancelled() ? "access_ended" : nullptr;
                if (!stop) { std::lock_guard<std::mutex> lock(mutex); if (closed) stop = closedCode; }
                if (stop) throw Failure(stop);
            }
            size_t want = (size_t)std::min<uint64_t>(sizeof buffer, transfer->size - offset);
            ssize_t got;
            do { got = pread(copy.fd, buffer, want, (off_t)offset); } while (got < 0 && errno == EINTR);
            if (got <= 0) { readable = false; break; }
            CC_SHA256_Update(&context, buffer, (CC_LONG)got);
            offset += (uint64_t)got;
        }
        if (readable) sha = digest(context);
    }
    struct stat now {};
    const bool unchanged = fstat(copy.fd, &now) == 0 && sameObject(now, transfer->identity);
    std::lock_guard<std::mutex> lock(mutex);
    if (closed) throw Failure(closedCode);
    auto current = handles.find(handle);
    if (current == handles.end() || current->second != transfer) throw Failure("unknown_transfer");
    // An object that changed while it was read would verify against torn bytes.
    const char *error = !readable ? "file_unavailable" : !unchanged ? "etag_mismatch" : nullptr;
    if (error) { fail(transfer, error); erase(transfer); throw Failure(error); }
    const uint64_t size = transfer->size;
    erase(transfer);
    return {{"size", size}, {"sha256", sha}};
}

nlohmann::json Engine::cancel(const std::string &handle, bool uploadOnly) {
    std::lock_guard<std::mutex> lock(mutex);
    if (closed) throw Failure(closedCode);
    auto transfer = find(handle);
    if (uploadOnly && transfer->kind != Kind::Write) throw Failure("unknown_transfer");
    erase(transfer);
    return {{"ok", true}};
}

nlohmann::json Engine::commit(const std::string &handle, const std::string &sha256, const std::function<void()> &beforeEffect) {
    std::lock_guard<std::mutex> lock(mutex);
    if (closed) throw Failure(closedCode);
    auto transfer = find(handle);
    if (transfer->kind != Kind::Write) throw Failure("unknown_transfer");
    auto abandon = [&](const char *code) { fail(transfer, code); erase(transfer); throw Failure(code); };
    if (transfer->state == State::Failed) {
        const auto code = transfer->error;
        erase(transfer);
        throw Failure(code);
    }
    if (transfer->offset != transfer->size) throw Failure("size_mismatch");
    std::string expected = sha256;
    std::transform(expected.begin(), expected.end(), expected.begin(), [](unsigned char c) { return (char)std::tolower(c); });
    if (digest(transfer->sha) != expected) abandon("integrity_mismatch");
    if (syncFile(transfer->fd) != 0) abandon("operation_failed");
    struct stat existing {};
    const bool exists = fstatat(transfer->directory, transfer->target.c_str(), &existing, AT_SYMLINK_NOFOLLOW) == 0;
    if (exists && !transfer->overwrite) abandon("target_exists");
    if (exists && !S_ISREG(existing.st_mode)) abandon("file_unavailable");
    // The lease is checked before the private temporary file is opened up.
    beforeEffect();
    // A confirmed overwrite keeps the replaced file's owner and permission
    // bits, never setuid, setgid or sticky; a new file gets the LAN upload's
    // 0644. The owner changes first: chown would clear set-id bits anyway.
    if (exists) {
        (void)fchown(transfer->fd, existing.st_uid, existing.st_gid);
        (void)fchmod(transfer->fd, existing.st_mode & 0777);
    } else {
        (void)fchmod(transfer->fd, 0644);
    }
    const char *temp = transfer->temp.c_str(), *target = transfer->target.c_str();
    // linkat refuses an existing name: a racing file cannot turn upload
    // authority into overwrite authority.
    const int rc = transfer->overwrite ? renameat(transfer->directory, temp, transfer->directory, target)
                                       : linkat(transfer->directory, temp, transfer->directory, target, 0);
    if (rc != 0) abandon(errno == EEXIST ? "target_exists" : "operation_failed");
    if (transfer->overwrite) { transfer->temp.clear(); journalForget(transfer->journal); }
    (void)syncFile(transfer->directory);
    const auto path = transfer->path;
    erase(transfer);
    return {{"ok", true}, {"path", path}};
}

void Engine::pump(Sink &sink) {
    static thread_local uint8_t buffer[sendPayload];
    for (;;) {
        // One chunk per lock: an upload frame arriving on the transport's
        // callback thread never waits behind a whole burst of sends.
        std::lock_guard<std::mutex> lock(mutex);
        if (closed) return;
        Pointer next;
        for (auto it = numbers.upper_bound(lastServed); it != numbers.end() && !next; ++it)
            if (it->second->kind == Kind::Read && it->second->state == State::Active) next = it->second;
        for (auto it = numbers.begin(); it != numbers.end() && !next; ++it)
            if (it->second->kind == Kind::Read && it->second->state == State::Active) next = it->second;
        if (!next) return;
        const size_t queued = sink.buffered();
        if (queued == SIZE_MAX || queued > queueLimit) return;
        lastServed = next->number;
        const size_t want = (size_t)std::min<uint64_t>(next->size - next->offset, sendPayload);
        ssize_t got = 0;
        if (want) {
            do { got = pread(next->fd, buffer, want, (off_t)next->offset); } while (got < 0 && errno == EINTR);
            if (got <= 0) {   // read error or a file truncated under the transfer
                reject(sink, next->number, "file_unavailable");
                fail(next, "file_unavailable");
                continue;
            }
        }
        const bool eof = next->offset + (uint64_t)got == next->size;
        const auto frame = encode(eof ? FlagEof : 0, next->number, next->offset, buffer, (size_t)got);
        if (!sink.send(frame)) return;   // the channel closed; nothing advanced
        // The engine's own frames follow the same rules it enforces.
        if (receiver.accept(reinterpret_cast<const uint8_t *>(frame.data()), frame.size(), Side::Device)) {
            fail(next, "operation_failed");
            continue;
        }
        if (next->hashing) CC_SHA256_Update(&next->sha, buffer, (CC_LONG)got);
        next->offset += (uint64_t)got;
        if (eof) next->state = State::Complete;
    }
}

void Engine::receive(const uint8_t *bytes, size_t length, Sink &sink) {
    std::lock_guard<std::mutex> lock(mutex);
    if (closed) return;
    Frame frame;
    bool headerRead = false;
    if (const char *error = receiver.accept(bytes, length, Side::Controller, &frame, &headerRead)) {
        if (!headerRead || !frame.number) return;
        reject(sink, frame.number, error);
        // A rejected frame ends a live transfer; one that already ended stays
        // as it is (a completed read still answers transfer.finish).
        auto it = numbers.find(frame.number);
        if (strcmp(error, "unknown_transfer") != 0 && it != numbers.end()) fail(it->second, error);
        return;
    }
    auto it = numbers.find(frame.number);
    if (it == numbers.end()) return;
    auto transfer = it->second;
    if (frame.flags & FlagError) {   // the controller aborts this transfer
        fail(transfer, std::string(reinterpret_cast<const char *>(frame.payload), frame.length));
        return;
    }
    if (frame.length) {
        if (!writeAll(transfer->fd, frame.payload, frame.length, frame.offset)) {
            const char *code = writeError(errno);
            reject(sink, transfer->number, code);
            fail(transfer, code);
            return;
        }
        CC_SHA256_Update(&transfer->sha, frame.payload, (CC_LONG)frame.length);
    }
    transfer->offset += frame.length;
    const bool eof = frame.flags & FlagEof;
    if (eof) transfer->state = State::Complete;
    if ((transfer->offset - transfer->acked >= ackBytes || eof) && sink.buffered() <= controlQueueLimit) {
        const auto ack = encode(FlagAck, transfer->number, transfer->offset);
        if (sink.send(ack)) {
            receiver.accept(reinterpret_cast<const uint8_t *>(ack.data()), ack.size(), Side::Device);
            transfer->acked = transfer->offset;
        }
    }
}

bool Engine::closeAll(const char *code) {
    std::lock_guard<std::mutex> lock(mutex);
    if (!closed) closedCode = code;
    closed = true;
    for (auto &entry : handles) release(entry.second);
    handles.clear();
    numbers.clear();
    tombstones.clear();
    for (auto it = pendingCleanup.begin(); it != pendingCleanup.end();) {
        auto &transfer = **it;
        if (!removeTemporary(transfer)) { ++it; continue; }
        if (transfer.directory >= 0) { ::close(transfer.directory); transfer.directory = -1; }
        it = pendingCleanup.erase(it);
    }
    return pendingCleanup.empty();
}

size_t Engine::openDescriptors() {
    std::lock_guard<std::mutex> lock(mutex);
    size_t count = 0;
    for (const auto &entry : handles) count += (entry.second->fd >= 0) + (entry.second->directory >= 0);
    for (const auto &transfer : pendingCleanup) count += transfer->directory >= 0;
    return count;
}

} // namespace rctl::transfer
