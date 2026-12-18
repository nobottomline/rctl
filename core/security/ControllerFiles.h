#pragma once
// Whole-filesystem file access for native controllers (files.read and
// files.write in protocol/controller-operations-v1.md), with the protected
// paths of DestructiveActions enforced on the lexical path, again after every
// symlink is resolved, and on the opened descriptor itself. Results are
// contract error codes (nullptr on success); descriptors handed out belong to
// the caller.
#include <streambuf>
#include <nlohmann/json.hpp>
#include <cstdint>
#include <string>
#include <vector>

namespace rctl::files {

// Absolute path with "", "." and ".." components removed; empty when `path`
// is relative, contains NUL or does not fit PATH_MAX.
std::string lexical(const std::string &path);
bool readAllowed(const std::string &normalized);
bool writeAllowed(const std::string &normalized);
// Replies are strict JSON: a name that is not UTF-8 cannot be encoded and
// would fail the whole reply, so listings skip such entries.
bool validUTF8(const std::string &text);

// files.write without the terminal scope changes only the user data tree:
// entries strictly below /var/mobile (or /private/var/mobile). Tests replace
// the roots before any request runs.
bool insideUserArea(const std::string &normalized);
void setUserAreaRootsForTesting(std::vector<std::string> roots);
// Where a files.upload.begin or files.delete target lives, checked on the
// lexical path and again after its parent and a final link (also a dangling
// one) are resolved: nullptr with `outside` set, or "invalid_argument" or
// "protected_path" (refused for every session). Missing directories leave the
// lexical answer; execution checks again against the descriptors it opens.
const char *classifyWrite(const std::string &path, bool &outside);

// Resolves symlinks (also a dangling final link, by hand) and refuses a
// protected path before and after resolution.
const char *resolveRead(const std::string &path, std::string &resolved);

// {items:[{name, directory, size, mtime}], next}: directories first, then by
// name; pages stay below the reply budget.
const char *list(const std::string &path, int64_t cursor, nlohmann::json &result);
// {name, directory, size, mtime, etag}
const char *stat(const std::string &path, nlohmann::json &result);
// A read-only descriptor of a regular file and its display name.
const char *openRead(const std::string &path, int &fd, std::string &name);

// The open parent directory of an upload target (the caller owns it) and the
// entry name inside it.
struct Destination {
    int directory = -1;
    std::string name, path;
};
// `allowSystem`: the dispatcher authorized a target outside the user area
// (terminal scope and a confirmation token); otherwise such a target is
// "outside_user_area".
const char *prepareUpload(const std::string &path, uint64_t size, bool overwrite, bool allowSystem, Destination &out);
// Removes the named entry itself (a symlink, not its target; an empty
// directory). Refuses a protected entry or a link into a protected path, and
// without `allowSystem` an entry or link target outside the user area.
const char *remove(const std::string &path, bool allowSystem);

// The device adapter's files.* operations with canonical dispatcher
// arguments ("_system_write" marks an authorized write outside the user
// area). Transfer openers return internal descriptors: files.open gives
// {"_fd", "name"}, files.upload.begin {"_dir_fd", "name", "path"}. Throws
// rctl::transfer::Failure with a contract code.
nlohmann::json perform(const std::string &operation, const nlohmann::json &arguments);

// system.package_remove policy for native controllers: nullptr when dpkg may
// run, else "protected_package", "not_found" or "operation_failed".
const char *packageRemovalRefusal(const std::string &id, const char *statusDatabase = nullptr);
// system.tweak_toggle: rctl's own tweaks belong to the protected rctl package.
const char *tweakToggleRefusal(const std::string &name);
// The tweak directory below the jailbreak root `root` ("/" on rootful), opened
// O_DIRECTORY|O_NOFOLLOW, or -1. Library/MobileSubstrate/DynamicLibraries may
// be a link (rootless ElleKit points it at usr/lib/TweakInject); only those
// two resolved directories inside the resolved root are accepted.
int openTweakDirectory(const std::string &root);

} // namespace rctl::files
