#pragma once

#include <cerrno>
#include <climits>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <ctime>
#include <dirent.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string>
#include <sys/stat.h>
#include <unistd.h>

namespace rctl::fs {

enum class AtomicWriteStatus {
    Ok,
    CannotOpen,   // invalid path, missing parent, non-regular existing target, or temp creation failed
    WriteFailed,  // write, chmod, fsync, close, or rename failed; temp file removed, target untouched
};

// Optional syscall hooks for host regression tests (disk-full, fsync/rename failure, call ordering).
struct AtomicWriteOps {
    ssize_t (*writeFn)(int fd, const void *buf, size_t len) = nullptr;
    int (*fsyncFn)(int fd) = nullptr;
    int (*renameAtFn)(int olddirfd, const char *oldpath, int newdirfd, const char *newpath) = nullptr;
};

// Preserve an existing regular file's rwx bits without ever adding or keeping
// setuid, setgid, or sticky bits. New files keep the LAN upload default 0644.
inline mode_t atomicWriteMode(bool has_existing, mode_t existing_mode) {
    return has_existing ? static_cast<mode_t>(existing_mode & 0777) : static_cast<mode_t>(0644);
}

// True for the temporary names atomicWriteFile() creates: ".rctl-push-",
// 32 lowercase hex digits, ".tmp".
inline bool isPushTemporaryName(const char *name) {
    static constexpr char kPrefix[] = ".rctl-push-", kSuffix[] = ".tmp";
    const size_t prefix = sizeof(kPrefix) - 1, suffix = sizeof(kSuffix) - 1;
    if (strlen(name) != prefix + 32 + suffix || strncmp(name, kPrefix, prefix) != 0 ||
        strcmp(name + prefix + 32, kSuffix) != 0) return false;
    for (size_t i = prefix; i < prefix + 32; ++i)
        if (!((name[i] >= '0' && name[i] <= '9') || (name[i] >= 'a' && name[i] <= 'f'))) return false;
    return true;
}

// A write that rctld did not finish (a crash between creating the temporary
// file and renaming it) leaves the temporary behind. The next write into the
// same directory removes such files once they are older than any write could
// take: regular, one link, owned by this process's user, never through a link.
inline constexpr time_t kStalePushTemporarySeconds = 15 * 60;
inline constexpr size_t kPushSweepEntries = 10000;
inline unsigned sweepStalePushTemporaries(int dir_fd, time_t now = time(nullptr)) {
    const int scan = fcntl(dir_fd, F_DUPFD_CLOEXEC, 0);
    if (scan < 0) return 0;
    DIR *dir = fdopendir(scan);
    if (!dir) { ::close(scan); return 0; }
    unsigned removed = 0;
    size_t seen = 0;
    while (struct dirent *entry = readdir(dir)) {
        if (++seen > kPushSweepEntries) break;
        if (!isPushTemporaryName(entry->d_name)) continue;
        struct stat st = {};
        if (fstatat(dir_fd, entry->d_name, &st, AT_SYMLINK_NOFOLLOW) != 0 || !S_ISREG(st.st_mode) || st.st_nlink != 1 ||
            st.st_uid != geteuid() || now - st.st_mtimespec.tv_sec < kStalePushTemporarySeconds) continue;
        if (unlinkat(dir_fd, entry->d_name, 0) == 0) ++removed;
    }
    closedir(dir);
    return removed;
}

// Write `len` bytes to a private 0600 temporary file in `path`'s directory,
// apply target owner/mode, fsync, and atomically rename over `path`. Any
// failure removes the temporary file and leaves any existing target intact.
inline AtomicWriteStatus atomicWriteFile(const char *path, const void *data, size_t len,
                                         const AtomicWriteOps *ops = nullptr) {
    if (!path || !path[0]) {
        errno = EINVAL;
        return AtomicWriteStatus::CannotOpen;
    }
    const char *slash = strrchr(path, '/');
    std::string parent;
    const char *leaf = nullptr;
    if (!slash) {
        parent = ".";
        leaf = path;
    } else if (slash == path) {
        parent = "/";
        leaf = path + 1;
    } else {
        parent.assign(path, static_cast<size_t>(slash - path));
        leaf = slash + 1;
    }
    const size_t leaf_len = strlen(leaf);
    if (leaf_len == 0 || leaf_len > NAME_MAX || strcmp(leaf, ".") == 0 || strcmp(leaf, "..") == 0) {
        errno = EINVAL;
        return AtomicWriteStatus::CannotOpen;
    }
    if (len > 0 && !data) {
        errno = EINVAL;
        return AtomicWriteStatus::WriteFailed;
    }

    int dir_fd = open(parent.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (dir_fd < 0) return AtomicWriteStatus::CannotOpen;
    struct DirGuard {
        int fd;
        ~DirGuard() { if (fd >= 0) ::close(fd); }
    } dir_guard{dir_fd};
    (void)sweepStalePushTemporaries(dir_fd);

    struct stat existing = {};
    bool has_existing = false;
    if (fstatat(dir_fd, leaf, &existing, AT_SYMLINK_NOFOLLOW) == 0) {
        has_existing = true;
        if (!S_ISREG(existing.st_mode)) {
            errno = S_ISDIR(existing.st_mode) ? EISDIR : EOPNOTSUPP;
            return AtomicWriteStatus::CannotOpen;
        }
    } else if (errno != ENOENT) {
        return AtomicWriteStatus::CannotOpen;
    }

    static constexpr char kHex[] = "0123456789abcdef";
    char temp_name[64];
    int fd = -1;
    for (int attempt = 0; attempt < 16; ++attempt) {
        uint8_t rnd[16];
        arc4random_buf(rnd, sizeof(rnd));
        char hex[33];
        for (size_t i = 0; i < sizeof(rnd); ++i) {
            hex[i * 2] = kHex[rnd[i] >> 4];
            hex[i * 2 + 1] = kHex[rnd[i] & 0x0f];
        }
        hex[32] = '\0';
        snprintf(temp_name, sizeof(temp_name), ".rctl-push-%s.tmp", hex);
        fd = openat(dir_fd, temp_name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
        if (fd >= 0 || errno != EEXIST) break;
    }
    if (fd < 0) return AtomicWriteStatus::CannotOpen;

    auto fail = [&]() {
        const int saved_errno = errno;
        if (fd >= 0) {
            ::close(fd);
            fd = -1;
        }
        (void)unlinkat(dir_fd, temp_name, 0);
        errno = saved_errno;
        return AtomicWriteStatus::WriteFailed;
    };

    const auto write_fn = (ops && ops->writeFn) ? ops->writeFn : ::write;
    const uint8_t *ptr = static_cast<const uint8_t *>(data);
    size_t remaining = len;
    while (remaining > 0) {
        ssize_t n = write_fn(fd, ptr, remaining);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) {
            if (n == 0) errno = EIO;
            return fail();
        }
        ptr += n;
        remaining -= static_cast<size_t>(n);
    }

    // Apply owner before mode so permissions are never widened under the wrong
    // owner, and strip setuid/setgid/sticky bits.
    if (has_existing) {
        (void)fchown(fd, existing.st_uid, existing.st_gid);
    }
    const mode_t target_mode = atomicWriteMode(has_existing, existing.st_mode);
    if (fchmod(fd, target_mode) != 0) return fail();

    const auto fsync_fn = (ops && ops->fsyncFn) ? ops->fsyncFn : ::fsync;
    int sync_rc = 0;
    do { sync_rc = fsync_fn(fd); } while (sync_rc < 0 && errno == EINTR);
    if (sync_rc != 0) return fail();

    const int close_fd = fd;
    fd = -1;
    if (::close(close_fd) != 0) return fail();

    const auto rename_fn = (ops && ops->renameAtFn) ? ops->renameAtFn : ::renameat;
    if (rename_fn(dir_fd, temp_name, dir_fd, leaf) != 0) return fail();

    int dir_sync = 0;
    do { dir_sync = ::fsync(dir_fd); } while (dir_sync < 0 && errno == EINTR);
    (void)dir_sync;
    return AtomicWriteStatus::Ok;
}

}  // namespace rctl::fs
