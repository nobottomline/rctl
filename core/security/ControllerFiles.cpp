// Native controller file access. See ControllerFiles.h.
#include "security/ControllerFiles.h"
#include "net/ControllerTransfer.h"
#include "security/DestructiveActions.h"
#include <dirent.h>
#include <fcntl.h>
#include <strings.h>
#include <sys/mount.h>
#include <sys/param.h>
#include <sys/stat.h>
#include <unistd.h>
#include <algorithm>
#include <cctype>
#include <cerrno>
#include <climits>
#include <cstring>
#include <memory>
#include <vector>

namespace rctl::files {
namespace {

using json = nlohmann::json;
constexpr size_t kPageBudget = 48 * 1024;
constexpr size_t kPageEntries = 500;
constexpr size_t kListedEntries = 20000;
constexpr int kLinkDepth = 32;
constexpr const char kUploadPrefix[] = ".rctl-upload-";

struct Descriptor {
    int fd = -1;
    explicit Descriptor(int value = -1) : fd(value) {}
    ~Descriptor() { if (fd >= 0) close(fd); }
    Descriptor(const Descriptor &) = delete;
    Descriptor &operator=(const Descriptor &) = delete;
    int release() { int value = fd; fd = -1; return value; }
};

std::string parentOf(const std::string &path) {
    auto slash = path.find_last_of('/');
    return slash == 0 || slash == std::string::npos ? std::string("/") : path.substr(0, slash);
}
std::string baseName(const std::string &path) {
    auto slash = path.find_last_of('/');
    return slash == std::string::npos ? path : path.substr(slash + 1);
}
std::string join(const std::string &directory, const std::string &name) {
    return directory == "/" ? "/" + name : directory + "/" + name;
}
bool temporaryUpload(const std::string &name) { return name.compare(0, sizeof kUploadPrefix - 1, kUploadPrefix) == 0; }

// The same refusal as writeAllowed without the temporary-upload name rule: an
// orphaned temporary upload stays removable.
bool protectedTarget(const std::string &path) {
    char reason[96];
    return !rctl_destructive_path_allowed(path.c_str(), reason, sizeof reason) ||
           !rctl_destructive_read_allowed(path.c_str(), reason, sizeof reason);
}

std::vector<std::string> userAreaRoots = {"/var/mobile", "/private/var/mobile"};

// Where a write target really lands. The path is resolved component by
// component like the kernel does, following every link (also a final or a
// dangling one) and keeping components below a missing one lexically. Each
// link, the path it names and the result are checked against protectedTarget().
// A component that cannot be inspected for any reason other than not existing,
// or more than kLinkDepth links, leaves the walk unresolved: callers fail closed.
struct WriteWalk {
    std::string resolved;
    bool protectedHop = false, unresolved = false;
};
WriteWalk walkWrite(const std::string &normalized) {
    WriteWalk walk;
    std::vector<std::string> pending;   // components still to resolve; back() is next
    auto push = [&](const std::string &path) {
        std::vector<std::string> parts;
        for (size_t start = 0; start <= path.size();) {
            size_t end = path.find('/', start);
            if (end == std::string::npos) end = path.size();
            if (end > start) parts.push_back(path.substr(start, end - start));
            start = end + 1;
        }
        pending.insert(pending.end(), parts.rbegin(), parts.rend());
    };
    auto stop = [&](const std::string &at) {
        // The rest of the path, as named, still must not be protected.
        std::string rest = at;
        for (auto it = pending.rbegin(); it != pending.rend(); ++it) rest = join(rest, *it);
        walk.unresolved = true;
        walk.resolved = lexical(rest);
        walk.protectedHop = walk.protectedHop || walk.resolved.empty() || protectedTarget(walk.resolved);
        return walk;
    };
    push(normalized);
    std::string current = "/";
    bool belowMissing = false;
    int links = 0;
    while (!pending.empty()) {
        const std::string name = pending.back();
        pending.pop_back();
        if (name == ".") continue;
        if (name == "..") { current = parentOf(current); continue; }
        const std::string next = join(current, name);
        if (belowMissing) { current = next; continue; }
        struct stat own {};
        if (lstat(next.c_str(), &own) != 0) {
            if (errno != ENOENT) return stop(next);
            belowMissing = true;
            current = next;
            continue;
        }
        if (!S_ISLNK(own.st_mode)) { current = next; continue; }
        char target[PATH_MAX];
        const ssize_t length = ++links > kLinkDepth ? -1 : readlink(next.c_str(), target, sizeof target - 1);
        if (length <= 0) return stop(next);
        target[length] = 0;
        const std::string named = lexical(target[0] == '/' ? std::string(target) : join(current, target));
        if (named.empty()) return stop(next);
        if (protectedTarget(next) || protectedTarget(named)) walk.protectedHop = true;
        if (target[0] == '/') current = "/";
        push(target);
    }
    walk.resolved = current;
    if (protectedTarget(current)) walk.protectedHop = true;
    return walk;
}
bool landsInsideUserArea(const WriteWalk &walk) { return !walk.unresolved && insideUserArea(walk.resolved); }

// The relay credential is refused by path, and also by identity, so a hard
// link or a swapped path still cannot reach it.
bool credentialObject(const struct stat &object) {
    static const char *const files[] = {
        "/var/mobile/Library/Preferences/com.greatlove.rctl.relay.plist",
        "/tmp/com.greatlove.rctl.relay.plist.rctl-preserve",
    };
    for (const char *file : files) {
        struct stat st {};
        if (::stat(file, &st) == 0 && st.st_dev == object.st_dev && st.st_ino == object.st_ino) return true;
    }
    return false;
}

// Where an open descriptor actually points, after every rename or swap.
bool descriptorPath(int fd, std::string &path) {
    char buffer[MAXPATHLEN];
    if (fcntl(fd, F_GETPATH, buffer) != 0) return false;
    path = buffer;
    return true;
}

const char *missing(int error) { return error == EACCES || error == EPERM ? "file_unavailable" : "not_found"; }

// Resolves the parent with realpath and follows a final symlink by hand, so a
// dangling link into a protected path is refused instead of reported missing.
const char *resolveMissing(const std::string &path, int depth) {
    if (depth > kLinkDepth) return "not_found";
    char parent[PATH_MAX];
    if (!realpath(parentOf(path).c_str(), parent)) return missing(errno);
    const std::string candidate = join(parent, baseName(path));
    if (!readAllowed(candidate)) return "protected_path";
    char target[PATH_MAX];
    ssize_t length = readlink(candidate.c_str(), target, sizeof target - 1);
    if (length < 0) return "not_found";
    target[length] = 0;
    std::string next = lexical(target[0] == '/' ? std::string(target) : join(parent, target));
    if (next.empty()) return "not_found";
    if (!readAllowed(next)) return "protected_path";
    char resolved[PATH_MAX];
    if (realpath(next.c_str(), resolved)) return readAllowed(resolved) ? "not_found" : "protected_path";
    return resolveMissing(next, depth + 1);
}

struct Entry {
    std::string name;
    bool directory;
    int64_t size, mtime;
};

} // namespace

std::string lexical(const std::string &path) {
    if (path.empty() || path[0] != '/' || path.find('\0') != std::string::npos || path.size() >= PATH_MAX) return {};
    std::vector<std::string> parts;
    size_t start = 1;
    while (start <= path.size()) {
        size_t end = path.find('/', start);
        if (end == std::string::npos) end = path.size();
        std::string part = path.substr(start, end - start);
        if (part == "..") { if (!parts.empty()) parts.pop_back(); }
        else if (!part.empty() && part != ".") parts.push_back(std::move(part));
        start = end + 1;
    }
    std::string result;
    for (const auto &part : parts) result += "/" + part;
    return result.empty() ? "/" : result;
}

bool readAllowed(const std::string &normalized) {
    char reason[96];
    return rctl_destructive_read_allowed(normalized.c_str(), reason, sizeof reason) && !temporaryUpload(baseName(normalized));
}

bool validUTF8(const std::string &text) {
    const auto *p = reinterpret_cast<const unsigned char *>(text.data());
    const auto *end = p + text.size();
    while (p < end) {
        const unsigned char c = *p;
        size_t extra = 0;
        uint32_t code = 0;
        if (c < 0x80) { ++p; continue; }
        if (c >= 0xC2 && c <= 0xDF) { extra = 1; code = c & 0x1F; }
        else if (c >= 0xE0 && c <= 0xEF) { extra = 2; code = c & 0x0F; }
        else if (c >= 0xF0 && c <= 0xF4) { extra = 3; code = c & 0x07; }
        else return false;
        if ((size_t)(end - p) <= extra) return false;
        for (size_t i = 1; i <= extra; ++i) {
            if ((p[i] & 0xC0) != 0x80) return false;
            code = (code << 6) | (p[i] & 0x3F);
        }
        if ((extra == 2 && (code < 0x800 || (code >= 0xD800 && code <= 0xDFFF))) || (extra == 3 && (code < 0x10000 || code > 0x10FFFF)))
            return false;
        p += extra + 1;
    }
    return true;
}

bool writeAllowed(const std::string &normalized) {
    char reason[96];
    return readAllowed(normalized) && rctl_destructive_path_allowed(normalized.c_str(), reason, sizeof reason);
}

bool insideUserArea(const std::string &normalized) {
    for (const auto &root : userAreaRoots)
        if (normalized.size() > root.size() && normalized.compare(0, root.size(), root) == 0 && normalized[root.size()] == '/') return true;
    return false;
}

void setUserAreaRootsForTesting(std::vector<std::string> roots) { userAreaRoots = std::move(roots); }

const char *classifyWrite(const std::string &path, bool &outside) {
    const std::string normalized = lexical(path);
    if (normalized.empty()) return "invalid_argument";
    if (protectedTarget(normalized)) return "protected_path";
    const WriteWalk walk = walkWrite(normalized);
    if (walk.protectedHop) return "protected_path";
    outside = !insideUserArea(normalized) || !landsInsideUserArea(walk);
    return nullptr;
}

const char *resolveRead(const std::string &path, std::string &resolved) {
    const std::string normalized = lexical(path);
    if (normalized.empty()) return "invalid_argument";
    if (!readAllowed(normalized)) return "protected_path";
    char buffer[PATH_MAX];
    if (!realpath(normalized.c_str(), buffer)) {
        const int error = errno;
        const char *code = resolveMissing(normalized, 0);
        return strcmp(code, "not_found") ? code : missing(error);
    }
    if (!readAllowed(buffer)) return "protected_path";
    resolved = buffer;
    return nullptr;
}

const char *list(const std::string &path, int64_t cursor, json &result) {
    std::string resolved;
    if (const char *error = resolveRead(path, resolved)) return error;
    Descriptor directory(open(resolved.c_str(), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC));
    if (directory.fd < 0) return errno == ENOTDIR ? "file_unavailable" : missing(errno);
    std::string actual;
    if (!descriptorPath(directory.fd, actual) || !readAllowed(actual)) return "protected_path";
    int scan = fcntl(directory.fd, F_DUPFD_CLOEXEC, 0);
    if (scan < 0) return "file_unavailable";
    std::unique_ptr<DIR, decltype(&closedir)> stream(fdopendir(scan), closedir);
    if (!stream) { close(scan); return "file_unavailable"; }
    std::vector<Entry> entries;
    bool truncated = false;
    auto hasControl = [](const std::string &s) {
        for (unsigned char c : s) if (c < 0x20 || c == 0x7F) return true;
        return false;
    };
    while (auto *item = readdir(stream.get())) {
        const std::string name = item->d_name;
        if (name == "." || name == ".." || !validUTF8(name) || hasControl(name)) continue;   // omit invalid/control names
        // Credential artifacts are not listed at all; other protected entries
        // are, and refuse access when opened.
        if (rctl_relay_credential_path(join(actual, name).c_str())) continue;
        struct stat own {};
        if (fstatat(directory.fd, name.c_str(), &own, AT_SYMLINK_NOFOLLOW) != 0) continue;
        bool isDirectory = S_ISDIR(own.st_mode);
        struct stat target {};
        if (S_ISLNK(own.st_mode) && fstatat(directory.fd, name.c_str(), &target, 0) == 0) isDirectory = S_ISDIR(target.st_mode);
        if (entries.size() >= kListedEntries) { truncated = true; break; }
        entries.push_back({name, isDirectory, (int64_t)own.st_size, (int64_t)own.st_mtimespec.tv_sec});
    }
    std::sort(entries.begin(), entries.end(), [](const Entry &a, const Entry &b) {
        if (a.directory != b.directory) return a.directory;
        int order = strcasecmp(a.name.c_str(), b.name.c_str());
        return order ? order < 0 : a.name < b.name;
    });
    json items = json::array();
    size_t index = (size_t)std::max<int64_t>(cursor, 0), budget = 0;
    for (; index < entries.size() && items.size() < kPageEntries; ++index) {
        const auto &entry = entries[index];
        json item = {{"name", entry.name}, {"directory", entry.directory}, {"size", entry.size}, {"mtime", entry.mtime}};
        const size_t size = item.dump(-1, ' ', false, json::error_handler_t::replace).size() + 1;
        if (!items.empty() && budget + size > kPageBudget) break;
        budget += size;
        items.push_back(std::move(item));
    }
    result = {{"items", std::move(items)}, {"next", index < entries.size() ? json(index) : json(nullptr)}};
    if (truncated) result["truncated"] = true;
    return nullptr;
}

const char *stat(const std::string &path, json &result) {
    std::string resolved;
    if (const char *error = resolveRead(path, resolved)) return error;
    struct stat st {};
    if (::stat(resolved.c_str(), &st) != 0) return missing(errno);
    if (credentialObject(st)) return "protected_path";
    const std::string normalized = lexical(path);
    result = {{"name", normalized == "/" ? std::string("/") : baseName(normalized)}, {"directory", S_ISDIR(st.st_mode)},
              {"size", (int64_t)st.st_size}, {"mtime", (int64_t)st.st_mtimespec.tv_sec}, {"etag", rctl::transfer::etagFor(st)}};
    return nullptr;
}

const char *openRead(const std::string &path, int &fd, std::string &name) {
    fd = -1;
    std::string resolved;
    if (const char *error = resolveRead(path, resolved)) return error;
    // O_NONBLOCK: a FIFO swapped in cannot block the open; O_NOFOLLOW: neither
    // can a symlink swapped in after resolution.
    Descriptor file(open(resolved.c_str(), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC));
    if (file.fd < 0) return errno == ELOOP ? "protected_path" : missing(errno);
    struct stat st {};
    if (fstat(file.fd, &st) != 0 || !S_ISREG(st.st_mode)) return "file_unavailable";
    std::string actual;
    if (!descriptorPath(file.fd, actual) || !readAllowed(actual) || credentialObject(st)) return "protected_path";
    name = baseName(actual);
    if (!validUTF8(name)) name = baseName(lexical(path));   // a link may resolve to a name JSON cannot carry
    fd = file.release();
    return nullptr;
}

const char *prepareUpload(const std::string &path, uint64_t size, bool overwrite, bool allowSystem, Destination &out) {
    const std::string normalized = lexical(path);
    if (normalized.empty() || normalized == "/") return "invalid_argument";
    const std::string name = baseName(normalized);
    if (name.empty() || name.size() > NAME_MAX) return "invalid_argument";
    if (!writeAllowed(normalized)) return "protected_path";
    if (!allowSystem && !insideUserArea(normalized)) return "outside_user_area";
    char parent[PATH_MAX];
    if (!realpath(parentOf(normalized).c_str(), parent)) return missing(errno);
    const std::string entry = join(parent, name);
    if (!writeAllowed(entry)) return "protected_path";
    const WriteWalk walk = walkWrite(entry);
    if (walk.protectedHop) return "protected_path";
    if (!allowSystem && !landsInsideUserArea(walk)) return "outside_user_area";
    Descriptor directory(open(parent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC));
    if (directory.fd < 0) return missing(errno);
    std::string actual;
    if (!descriptorPath(directory.fd, actual) || !writeAllowed(join(actual, name))) return "protected_path";
    if (!allowSystem && !insideUserArea(join(actual, name))) return "outside_user_area";
    struct stat existing {};
    if (fstatat(directory.fd, name.c_str(), &existing, AT_SYMLINK_NOFOLLOW) == 0) {
        if (!overwrite) return "target_exists";
        if (!S_ISREG(existing.st_mode)) return "file_unavailable";
        if (credentialObject(existing)) return "protected_path";   // a hard link to the relay credential
    } else if (errno != ENOENT) {
        return "file_unavailable";
    }
    struct statfs disk {};
    if (fstatfs(directory.fd, &disk) != 0) return "file_unavailable";
    const uint64_t available = (uint64_t)disk.f_bavail * (uint64_t)disk.f_bsize;
    if (available < size || available - size < rctl::transfer::spaceMargin) return "insufficient_space";
    out.directory = directory.release();
    out.name = name;
    out.path = join(actual, name);
    if (!validUTF8(out.path)) out.path = normalized;   // reported to the controller as JSON
    return nullptr;
}

const char *remove(const std::string &path, bool allowSystem) {
    const std::string normalized = lexical(path);
    if (normalized.empty()) return "invalid_argument";
    const std::string name = baseName(normalized);
    // An orphaned temporary upload stays removable; it is only unreadable.
    const bool temporary = temporaryUpload(name);
    auto refused = [&](const std::string &candidate) {
        char reason[96];
        return !rctl_destructive_path_allowed(candidate.c_str(), reason, sizeof reason) ||
               !rctl_destructive_read_allowed(candidate.c_str(), reason, sizeof reason) ||
               (!temporary && temporaryUpload(baseName(candidate)));
    };
    if (refused(normalized)) return "protected_path";
    if (!allowSystem && !insideUserArea(normalized)) return "outside_user_area";
    char parent[PATH_MAX];
    if (!realpath(parentOf(normalized).c_str(), parent)) return missing(errno);
    Descriptor directory(open(parent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC));
    if (directory.fd < 0) return missing(errno);
    std::string actual;
    if (!descriptorPath(directory.fd, actual)) return "file_unavailable";
    const std::string entry = join(actual, name);
    if (refused(entry)) return "protected_path";
    if (!allowSystem && !insideUserArea(entry)) return "outside_user_area";
    struct stat own {};
    if (fstatat(directory.fd, name.c_str(), &own, AT_SYMLINK_NOFOLLOW) != 0) return missing(errno);
    if (S_ISLNK(own.st_mode)) {
        // Removing a link does not touch its target, but a link into a
        // protected path, or out of the user area, is refused like the LAN
        // delete: fail safe.
        // A dangling link counts too: every link it leads through is checked.
        char target[PATH_MAX];
        const WriteWalk walk = walkWrite(entry);
        if (walk.protectedHop || (realpath(entry.c_str(), target) && !writeAllowed(target))) return "protected_path";
        if (!allowSystem && !landsInsideUserArea(walk)) return "outside_user_area";
    } else if (credentialObject(own)) {
        return "protected_path";
    }
    if (unlinkat(directory.fd, name.c_str(), S_ISDIR(own.st_mode) ? AT_REMOVEDIR : 0) != 0)
        return errno == ENOENT ? "not_found" : "operation_failed";
    return nullptr;
}

json perform(const std::string &operation, const json &arguments) {
    auto check = [](const char *error) { if (error) throw rctl::transfer::Failure(error); };
    const std::string path = arguments.value("path", std::string());
    json result;
    if (operation == "files.list") { check(list(path, arguments.value("cursor", (int64_t)0), result)); return result; }
    if (operation == "files.stat") { check(stat(path, result)); return result; }
    if (operation == "files.open") {
        int fd = -1;
        std::string name;
        check(openRead(path, fd, name));
        return {{"_fd", fd}, {"name", name}};
    }
    const bool allowSystem = arguments.value("_system_write", false);
    if (operation == "files.upload.begin") {
        Destination destination;
        check(prepareUpload(path, arguments.value("size", (uint64_t)0), arguments.value("overwrite", false), allowSystem, destination));
        return {{"_dir_fd", destination.directory}, {"name", destination.name}, {"path", destination.path}};
    }
    if (operation == "files.delete") { check(remove(path, allowSystem)); return {{"ok", true}}; }
    throw rctl::transfer::Failure("operation_unavailable");
}

const char *tweakToggleRefusal(const std::string &name) {
    std::string lower = name;
    std::transform(lower.begin(), lower.end(), lower.begin(), [](unsigned char c) { return (char)std::tolower(c); });
    return lower.rfind("rctl", 0) == 0 || lower.find("com.greatlove.rctl") != std::string::npos ? "protected_package" : nullptr;
}

int openTweakDirectory(const std::string &root) {
    char base[PATH_MAX], resolved[PATH_MAX];
    if (root.empty() || !realpath(root.c_str(), base)) return -1;
    const std::string jailbreak = base;
    const std::string named = join(jailbreak, "Library/MobileSubstrate/DynamicLibraries");
    if (!realpath(named.c_str(), resolved)) return -1;
    // The directory itself, or the one ElleKit and libhooker alias it to.
    const std::string target = resolved;
    if (target != named && target != join(jailbreak, "usr/lib/TweakInject")) return -1;
    Descriptor directory(open(resolved, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC));
    std::string actual;
    // A component swapped after resolution shows up in the descriptor's path.
    if (directory.fd < 0 || !descriptorPath(directory.fd, actual) || actual != target) return -1;
    return directory.release();
}

const char *packageRemovalRefusal(const std::string &id, const char *statusDatabase) {
    char reason[96] = {};
    if (rctl_remote_package_removal_allowed(id.c_str(), statusDatabase, reason, sizeof reason)) return nullptr;
    if (!strcmp(reason, "protected_package")) return "protected_package";
    if (!strcmp(reason, "package_not_installed")) return "not_found";
    if (!strcmp(reason, "invalid_package_id")) return "invalid_argument";
    return "operation_failed";
}

} // namespace rctl::files
