#import "DestructiveActions.h"
#import "platform/Paths.h"

#import <Foundation/Foundation.h>
#import <errno.h>
#import <fcntl.h>
#import <limits.h>
#import <pthread.h>
#import <stdlib.h>
#import <string.h>
#import <sys/stat.h>
#import <time.h>
#import <unistd.h>

namespace {

constexpr time_t kTokenLifetimeSeconds = 30;
constexpr size_t kMaximumTokens = 32;

struct Confirmation {
    char token[65];
    char action[32];
    char target[PATH_MAX];
    time_t expires_at;
    bool used;
};

Confirmation gConfirmations[kMaximumTokens] = {};
pthread_mutex_t gConfirmationLock = PTHREAD_MUTEX_INITIALIZER;

time_t monotonic_seconds_now(void) {
    struct timespec ts = {};
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec;
}

bool constant_time_eq64(const char *a, const char *b) {
    uint8_t diff = 0;
    for (size_t i = 0; i < 64; ++i) {
        diff |= (uint8_t)((unsigned char)a[i] ^ (unsigned char)b[i]);
    }
    return diff == 0;
}

void set_reason(char *out, size_t len, const char *value) {
    if (!out || len == 0) return;
    snprintf(out, len, "%s", value ?: "rejected");
}

struct PathEntry {
    const char *path;
    size_t len;
};

#define PATH_ENTRY(lit) { lit, sizeof(lit) - 1 }

constexpr PathEntry kProtectedTrees[] = {
    PATH_ENTRY("/System"),
    PATH_ENTRY("/Library"),
    PATH_ENTRY("/usr"),
    PATH_ENTRY("/bin"),
    PATH_ENTRY("/sbin"),
    PATH_ENTRY("/Applications"),
    PATH_ENTRY("/etc"),
    PATH_ENTRY("/private/etc"),
    PATH_ENTRY("/var/lib/dpkg"),
    PATH_ENTRY("/private/var/lib/dpkg"),
    PATH_ENTRY("/var/jb/var/lib/dpkg"),
    PATH_ENTRY("/var/lib/apt"),
    PATH_ENTRY("/private/var/lib/apt"),
    PATH_ENTRY("/var/jb/var/lib/apt"),
    PATH_ENTRY("/var/cache/apt"),
    PATH_ENTRY("/private/var/cache/apt"),
    PATH_ENTRY("/var/jb/var/cache/apt"),
    PATH_ENTRY("/var/mobile/rctl"),
    PATH_ENTRY("/private/var/mobile/rctl"),
    PATH_ENTRY("/var/mobile/Library/Caches/com.greatlove.rctl"),
    PATH_ENTRY("/private/var/mobile/Library/Caches/com.greatlove.rctl"),
};

constexpr PathEntry kProtectedFiles[] = {
    PATH_ENTRY("/var/mobile/Library/Preferences/com.greatlove.rctl.relay.plist"),
    PATH_ENTRY("/private/var/mobile/Library/Preferences/com.greatlove.rctl.relay.plist"),
};

// Relay credential artifacts that remote file access must never read or
// replace: the configuration (and its atomic-write temporaries, which share
// the prefix) and the copy postinst/prerm preserve across an upgrade.
constexpr PathEntry kCredentialPrefixes[] = {
    PATH_ENTRY("/var/mobile/Library/Preferences/com.greatlove.rctl.relay.plist"),
    PATH_ENTRY("/private/var/mobile/Library/Preferences/com.greatlove.rctl.relay.plist"),
    PATH_ENTRY("/tmp/com.greatlove.rctl.relay.plist.rctl-preserve"),
    PATH_ENTRY("/private/tmp/com.greatlove.rctl.relay.plist.rctl-preserve"),
    PATH_ENTRY("/var/tmp/com.greatlove.rctl.relay.plist.rctl-preserve"),
    PATH_ENTRY("/private/var/tmp/com.greatlove.rctl.relay.plist.rctl-preserve"),
};

// Packages no remote principal (guest or native controller) may remove: rctl
// itself, the package manager, firmware, the tweak loaders and remote access.
constexpr const char *kRemoteProtectedPackages[] = {
    "com.greatlove.rctl", "dpkg", "apt", "firmware", "ellekit", "mobilesubstrate", "openssh",
};

inline bool is_at_or_below_c(const char *path, size_t path_len,
                             const char *root, size_t root_len) {
    return path_len >= root_len &&
           memcmp(path, root, root_len) == 0 &&
           (path_len == root_len || path[root_len] == '/');
}

bool safe_package_id(const char *value) {
    if (!value || !*value) return false;
    for (const char *p = value; *p; ++p) {
        const char c = *p;
        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
              (c >= '0' && c <= '9') || c == '.' || c == '+' ||
              c == '-' || c == '_')) return false;
    }
    return true;
}

bool ascii_ieq(const char *a, const char *b, size_t len) {
    for (size_t i = 0; i < len; ++i) {
        unsigned char ca = (unsigned char)a[i];
        unsigned char cb = (unsigned char)b[i];
        if (ca != cb) {
            if (ca >= 'A' && ca <= 'Z') ca = (unsigned char)(ca + ('a' - 'A'));
            if (cb >= 'A' && cb <= 'Z') cb = (unsigned char)(cb + ('a' - 'A'));
            if (ca != cb) return false;
        }
    }
    return true;
}

bool normalize_target(const char *action, const char *target, char *out,
                      size_t out_len, char *reason, size_t reason_len) {
    if (!action || !target || !*target || !out || out_len == 0) {
        set_reason(reason, reason_len, "action_and_target_required");
        return false;
    }
    if (!strcmp(action, "file_delete")) {
        if (!rctl_destructive_normalize_path(target, out, out_len)) {
            set_reason(reason, reason_len, "invalid_path");
            return false;
        }
        return rctl_destructive_path_allowed(out, reason, reason_len);
    }
    if (!strcmp(action, "package_remove")) {
        if (!safe_package_id(target) || strlen(target) >= out_len) {
            set_reason(reason, reason_len, "invalid_package_id");
            return false;
        }
        strcpy(out, target);
        return rctl_destructive_package_allowed(target, nullptr, reason, reason_len);
    }
    if (!strcmp(action, "tweak_toggle")) {
        if (!rctl_destructive_normalize_path(target, out, out_len)) {
            set_reason(reason, reason_len, "invalid_tweak_path");
            return false;
        }
        NSString *path = [NSString stringWithUTF8String:out] ?: @"";
        NSString *name = path.lastPathComponent.lowercaseString;
        if ([name hasPrefix:@"rctl"] || [name containsString:@"com.greatlove.rctl"]) {
            set_reason(reason, reason_len, "rctl_runtime_protected");
            return false;
        }
        return true;
    }
    if (!strcmp(action, "respring")) {
        if (strcmp(target, "SpringBoard") || strlen(target) >= out_len) {
            set_reason(reason, reason_len, "invalid_respring_target");
            return false;
        }
        strcpy(out, target);
        return true;
    }
    if (!strcmp(action, "device_update")) {
        NSString *value = [NSString stringWithUTF8String:target];
        NSURLComponents *parts = [NSURLComponents componentsWithString:value];
        if (![parts.scheme.lowercaseString isEqualToString:@"https"] || !parts.host.length ||
            parts.user.length || parts.password.length || parts.fragment.length || strlen(target) >= out_len) {
            set_reason(reason, reason_len, "manifest_url_must_be_https");
            return false;
        }
        strcpy(out, target);
        return true;
    }
    if (!strcmp(action, "local_access")) {
        if ((strcmp(target, "lan") && strcmp(target, "relay-only")) || strlen(target) >= out_len) {
            set_reason(reason, reason_len, "invalid_local_access_mode");
            return false;
        }
        strcpy(out, target);
        return true;
    }
    set_reason(reason, reason_len, "unsupported_action");
    return false;
}

const char *installed_status_database_c(void) {
    const char *path = RCTL_ROOT_PATH("/var/lib/dpkg/status");
    return (path && access(path, R_OK) == 0) ? path : nullptr;
}

#if defined(RCTL_ROOTLESS)
void resolved_rootless_bootstrap(const char **out_path, size_t *out_len) {
    static char cached[PATH_MAX] = {};
    static size_t cached_len = 0;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        @autoreleasepool {
            NSString *bootstrap = [RCTL_ROOT_PATH_NS(@"/") stringByResolvingSymlinksInPath];
            const char *utf8 = bootstrap.fileSystemRepresentation;
            if (utf8) {
                size_t len = strlen(utf8);
                if (len < sizeof(cached)) {
                    memcpy(cached, utf8, len + 1);
                    cached_len = len;
                }
            }
        }
    });
    *out_path = cached;
    *out_len = cached_len;
}
#endif

char *dup_json_dict(NSDictionary *dict) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:dict options:0 error:nil];
    if (!data) return strdup("{\"error\":\"json_failed\"}");
    char *result = static_cast<char *>(malloc(data.length + 1));
    if (!result) return nullptr;
    memcpy(result, data.bytes, data.length);
    result[data.length] = 0;
    return result;
}

}  // namespace

bool rctl_destructive_normalize_path(const char *path, char *normalized,
                                     size_t normalized_len) {
    if (!path || path[0] != '/' || !normalized || normalized_len == 0) return false;
    NSString *raw = [NSString stringWithUTF8String:path];
    if (!raw || [raw rangeOfString:@"\0"].location != NSNotFound) return false;

    NSString *standard = raw.stringByStandardizingPath;
    if (![standard hasPrefix:@"/"]) return false;

    // Resolve symlinks for an existing target. This deliberately rejects a
    // symlink into a protected tree even though unlinking the link itself would
    // not modify the destination; destructive root operations should fail safe.
    char resolved[PATH_MAX];
    if (realpath(standard.fileSystemRepresentation, resolved)) {
        standard = [NSString stringWithUTF8String:resolved] ?: standard;
    } else {
        NSString *parent = standard.stringByDeletingLastPathComponent;
        char resolved_parent[PATH_MAX];
        if (!realpath(parent.fileSystemRepresentation, resolved_parent)) return false;
        NSString *resolvedParent = [NSString stringWithUTF8String:resolved_parent];
        standard = [resolvedParent stringByAppendingPathComponent:standard.lastPathComponent];
    }
    const char *utf8 = standard.fileSystemRepresentation;
    if (!utf8 || strlen(utf8) >= normalized_len) return false;
    strcpy(normalized, utf8);
    return true;
}

bool rctl_destructive_path_allowed(const char *path, char *reason,
                                   size_t reason_len) {
    if (!path || path[0] != '/') {
        set_reason(reason, reason_len, "invalid_path");
        return false;
    }
    const size_t path_len = strlen(path);
    if (path_len == 1) {
        set_reason(reason, reason_len, "filesystem_root_protected");
        return false;
    }
#if defined(RCTL_ROOTLESS)
    // Protect the actual relocated bootstrap as well as its /var/jb alias.
    const char *bootstrap = nullptr;
    size_t bootstrap_len = 0;
    resolved_rootless_bootstrap(&bootstrap, &bootstrap_len);
    if (bootstrap_len == 0 || (bootstrap_len == 1 && bootstrap[0] == '/') ||
        is_at_or_below_c(path, path_len, bootstrap, bootstrap_len) ||
        is_at_or_below_c(bootstrap, bootstrap_len, path, path_len) ||
        is_at_or_below_c(path, path_len, "/var/jb", 7) ||
        is_at_or_below_c(path, path_len, "/private/var/jb", 15)) {
        set_reason(reason, reason_len, "protected_jailbreak_path");
        return false;
    }
#endif
    for (const PathEntry &root : kProtectedTrees) {
        if (is_at_or_below_c(path, path_len, root.path, root.len)) {
            set_reason(reason, reason_len, "protected_system_path");
            return false;
        }
    }
    for (const PathEntry &file : kProtectedFiles) {
        if (path_len == file.len && memcmp(path, file.path, file.len) == 0) {
            set_reason(reason, reason_len, "rctl_identity_protected");
            return false;
        }
    }
    return true;
}

namespace {

struct PackageStatus {
    bool matched = false, installed = false, essential = false, required = false;
};

// Reads the stanza of `package_id` from the dpkg status database. False when
// the database is missing or unreadable.
bool read_package_status(const char *package_id, const char *status_database, PackageStatus &out,
                         char *reason, size_t reason_len) {
    const char *database = status_database ? status_database : installed_status_database_c();
    if (!database) {
        // Package removal without authoritative package metadata is unsafe.
        set_reason(reason, reason_len, "package_database_unavailable");
        return false;
    }
    int fd = open(database, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        set_reason(reason, reason_len, "package_database_unavailable");
        return false;
    }
    struct stat st = {};
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 0 || st.st_size > (32 << 20)) {
        close(fd);
        set_reason(reason, reason_len, "package_database_unavailable");
        return false;
    }
    const size_t file_size = (size_t)st.st_size;
    char *buf = static_cast<char *>(malloc(file_size + 1));
    if (!buf) {
        close(fd);
        set_reason(reason, reason_len, "package_database_unavailable");
        return false;
    }
    size_t off = 0;
    while (off < file_size) {
        ssize_t rd = read(fd, buf + off, file_size - off);
        if (rd < 0 && errno == EINTR) continue;
        if (rd <= 0) break;
        off += (size_t)rd;
    }
    close(fd);
    if (off != file_size) {
        free(buf);
        set_reason(reason, reason_len, "package_database_unavailable");
        return false;
    }
    buf[file_size] = '\0';

    const size_t wanted_len = strlen(package_id);
    const char *p = buf;
    const char *const end = buf + file_size;
    PackageStatus current;

    while (p < end) {
        const char *nl = static_cast<const char *>(memchr(p, '\n', (size_t)(end - p)));
        const char *line_end = nl ? nl : end;
        const size_t line_len = (size_t)(line_end - p);
        if (line_len == 0) {
            if (current.matched) break;
            current = PackageStatus();
        } else {
            if (line_len == 9 + wanted_len && memcmp(p, "Package: ", 9) == 0 &&
                memcmp(p + 9, package_id, wanted_len) == 0) {
                current.matched = true;
            } else if (line_len == 14 && ascii_ieq(p, "Essential: yes", 14)) {
                current.essential = true;
            } else if (line_len == 18 && ascii_ieq(p, "Priority: required", 18)) {
                current.required = true;
            } else if (line_len > 8 && memcmp(p, "Status: ", 8) == 0) {
                if (memmem(p + 8, line_len - 8, " installed", 10) != nullptr) {
                    current.installed = true;
                }
            }
        }
        p = nl ? nl + 1 : end;
    }
    free(buf);
    out = current.matched ? current : PackageStatus();
    return true;
}

}  // namespace

bool rctl_destructive_package_allowed(const char *package_id,
                                      const char *status_database,
                                      char *reason, size_t reason_len) {
    if (!safe_package_id(package_id)) {
        set_reason(reason, reason_len, "invalid_package_id");
        return false;
    }
    if (!strcmp(package_id, "com.greatlove.rctl")) {
        set_reason(reason, reason_len, "rctl_package_protected");
        return false;
    }
    PackageStatus package;
    if (!read_package_status(package_id, status_database, package, reason, reason_len)) return false;
    if (!package.matched || !package.installed) {
        set_reason(reason, reason_len, "package_not_installed");
        return false;
    }
    if (package.essential) {
        set_reason(reason, reason_len, "essential_package_protected");
        return false;
    }
    return true;
}

bool rctl_package_name_protected(const char *package_id) {
    if (!package_id) return true;
    for (const char *name : kRemoteProtectedPackages) {
        if (!strcmp(package_id, name)) return true;
    }
    return false;
}

bool rctl_remote_package_removal_allowed(const char *package_id,
                                         const char *status_database,
                                         char *reason, size_t reason_len) {
    if (!safe_package_id(package_id)) {
        set_reason(reason, reason_len, "invalid_package_id");
        return false;
    }
    if (rctl_package_name_protected(package_id)) {
        set_reason(reason, reason_len, "protected_package");
        return false;
    }
    PackageStatus package;
    if (!read_package_status(package_id, status_database, package, reason, reason_len)) return false;
    if (!package.matched || !package.installed) {
        set_reason(reason, reason_len, "package_not_installed");
        return false;
    }
    if (package.essential || package.required) {
        set_reason(reason, reason_len, "protected_package");
        return false;
    }
    return true;
}

bool rctl_relay_credential_path(const char *path) {
    if (!path) return false;
    const size_t path_len = strlen(path);
    for (const PathEntry &entry : kCredentialPrefixes) {
        if (path_len >= entry.len && memcmp(path, entry.path, entry.len) == 0) return true;
    }
    return false;
}

bool rctl_destructive_read_allowed(const char *path, char *reason, size_t reason_len) {
    if (!path || path[0] != '/') {
        set_reason(reason, reason_len, "invalid_path");
        return false;
    }
    const size_t path_len = strlen(path);
#if defined(RCTL_ROOTLESS)
    // Like writes: a bootstrap that cannot be resolved (empty or "/") leaves
    // the jailbreak tree unknown, so nothing is readable.
    const char *bootstrap = nullptr;
    size_t bootstrap_len = 0;
    resolved_rootless_bootstrap(&bootstrap, &bootstrap_len);
    if (bootstrap_len == 0 || (bootstrap_len == 1 && bootstrap[0] == '/') ||
        is_at_or_below_c(path, path_len, bootstrap, bootstrap_len) ||
        is_at_or_below_c(path, path_len, "/var/jb", 7) ||
        is_at_or_below_c(path, path_len, "/private/var/jb", 15)) {
        set_reason(reason, reason_len, "protected_jailbreak_path");
        return false;
    }
#endif
    for (const PathEntry &root : kProtectedTrees) {
        if (is_at_or_below_c(path, path_len, root.path, root.len)) {
            set_reason(reason, reason_len, "protected_system_path");
            return false;
        }
    }
    for (const PathEntry &file : kProtectedFiles) {
        if (path_len == file.len && memcmp(path, file.path, file.len) == 0) {
            set_reason(reason, reason_len, "rctl_identity_protected");
            return false;
        }
    }
    if (rctl_relay_credential_path(path)) {
        set_reason(reason, reason_len, "rctl_identity_protected");
        return false;
    }
    return true;
}

char *rctl_destructive_issue(const char *action, const char *target, int *status) {
    if (status) *status = 200;
    char normalized[PATH_MAX] = {};
    char reason[96] = {};
    if (!normalize_target(action, target, normalized, sizeof(normalized), reason, sizeof(reason))) {
        if (status) *status = 403;
        NSString *message = [NSString stringWithUTF8String:reason] ?: @"rejected";
        return dup_json_dict(@{@"error": message});
    }

    uint8_t random[32];
    arc4random_buf(random, sizeof(random));
    static const char kHex[] = "0123456789abcdef";
    char token[65];
    for (size_t i = 0; i < sizeof(random); ++i) {
        token[i * 2] = kHex[random[i] >> 4];
        token[i * 2 + 1] = kHex[random[i] & 0x0f];
    }
    token[64] = '\0';

    const time_t now = monotonic_seconds_now();
    pthread_mutex_lock(&gConfirmationLock);
    size_t slot = kMaximumTokens;
    for (size_t i = 0; i < kMaximumTokens; ++i) {
        if (gConfirmations[i].used || gConfirmations[i].expires_at <= now) { slot = i; break; }
    }
    if (slot == kMaximumTokens) slot = static_cast<size_t>(arc4random_uniform(kMaximumTokens));
    Confirmation &entry = gConfirmations[slot];
    memcpy(entry.token, token, sizeof(token));
    snprintf(entry.action, sizeof(entry.action), "%s", action);
    snprintf(entry.target, sizeof(entry.target), "%s", normalized);
    entry.expires_at = now + kTokenLifetimeSeconds;
    entry.used = false;
    pthread_mutex_unlock(&gConfirmationLock);

    NSDictionary *json = @{@"token": @(token), @"action": @(action),
                           @"target": @(normalized), @"expires_in": @(kTokenLifetimeSeconds)};
    return dup_json_dict(json);
}

bool rctl_destructive_consume(const char *action, const char *target,
                              const char *token, int *status,
                              char *error, size_t error_len) {
    char normalized[PATH_MAX] = {};
    if (!token || strlen(token) != 64 ||
        !normalize_target(action, target, normalized, sizeof(normalized), error, error_len)) {
        if (status) *status = 403;
        return false;
    }
    const time_t now = monotonic_seconds_now();
    bool accepted = false;
    pthread_mutex_lock(&gConfirmationLock);
    for (Confirmation &entry : gConfirmations) {
        if (entry.used || entry.expires_at <= now) continue;
        if (constant_time_eq64(entry.token, token)) {
            // Consume matching and mismatching tokens alike. A token is a single
            // attempt, not a reusable capability that can be probed for targets.
            entry.used = true;
            accepted = !strcmp(entry.action, action) && !strcmp(entry.target, normalized);
            break;
        }
    }
    pthread_mutex_unlock(&gConfirmationLock);
    if (!accepted) {
        if (status) *status = 403;
        set_reason(error, error_len, "confirmation_invalid_or_expired");
    }
    return accepted;
}
