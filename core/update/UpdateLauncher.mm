#import "UpdateLauncher.h"
#import "../platform/Paths.h"

#import <Foundation/Foundation.h>
#import <errno.h>
#import <fcntl.h>
#import <pthread.h>
#import <spawn.h>
#import <stdlib.h>
#import <string.h>
#import <sys/stat.h>
#import <sys/wait.h>
#import <time.h>
#import <unistd.h>

extern char **environ;

static NSString *const kUpdater = [] { return RCTL_ROOT_PATH_NS(@"/usr/local/libexec/rctl-updater"); }();
static NSString *const kStateRoot = @"/var/mobile/Library/Caches/com.greatlove.rctl/update";
static NSString *const kStatusPath = @"/var/mobile/Library/Caches/com.greatlove.rctl/update/status.json";
static NSString *const kLaunchGuard = @"/var/mobile/Library/Caches/com.greatlove.rctl/update/active.request";
static pthread_mutex_t gLaunchLock = PTHREAD_MUTEX_INITIALIZER;

static char *json_bytes(NSDictionary *value) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:value options:0 error:nil];
    if (!data) return strdup("{\"error\":\"json_failed\"}");
    char *result = (char *)malloc(data.length + 1);
    if (!result) return NULL;
    memcpy(result, data.bytes, data.length);
    result[data.length] = 0;
    return result;
}

static BOOL secure_manifest_url(NSString *value) {
    NSURLComponents *parts = [NSURLComponents componentsWithString:value];
    return [parts.scheme.lowercaseString isEqualToString:@"https"] && parts.host.length > 0 &&
           !parts.user.length && !parts.password.length && !parts.fragment.length;
}

static BOOL write_file_atomic_mode(NSData *data, NSString *dest, mode_t mode) {
    if (!data || !dest.fileSystemRepresentation) return NO;
    char *tmp = strdup([[dest stringByAppendingString:@".XXXXXX"] fileSystemRepresentation]);
    if (!tmp) return NO;
    int fd = mkstemp(tmp);
    if (fd < 0) { free(tmp); return NO; }
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    BOOL ok = fchmod(fd, mode) == 0;
    size_t off = 0;
    while (ok && off < data.length) {
        ssize_t n = write(fd, static_cast<const char *>(data.bytes) + off, data.length - off);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) { ok = NO; break; }
        off += (size_t)n;
    }
    if (ok) {
        int rc;
        do { rc = fsync(fd); } while (rc < 0 && errno == EINTR);
        if (rc != 0) ok = NO;
    }
    if (close(fd) != 0) ok = NO;
    if (ok) ok = rename(tmp, dest.fileSystemRepresentation) == 0;
    if (!ok) unlink(tmp);
    free(tmp);
    return ok;
}

static BOOL write_launch_status(NSString *job, NSString *phase, NSString *message, BOOL terminal) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:@{
        @"job_id": job ?: @"",
        @"phase": phase ?: @"unknown",
        @"message": message ?: @"",
        @"from_version": @"",
        @"to_version": @"",
        @"terminal": @(terminal),
        @"updated_at": @((long long)time(nullptr)),
    } options:0 error:nil];
    if (!data) return NO;
    return write_file_atomic_mode(data, kStatusPath, 0644);
}

static int spawn_updater(NSString *executable, NSString *request) {
    char *argv[] = {(char *)executable.fileSystemRepresentation, (char *)"--run",
                    (char *)request.fileSystemRepresentation, nullptr};
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_adddup2(&actions, STDOUT_FILENO, STDERR_FILENO);

    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
#ifdef POSIX_SPAWN_CLOEXEC_DEFAULT
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT);
#endif
    pid_t child = -1;
    int result = posix_spawn(&child, executable.fileSystemRepresentation, &actions, &attr, argv, environ);
    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&actions);
    if (result == 0) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            int childStatus = 0;
            while (waitpid(child, &childStatus, 0) < 0 && errno == EINTR) {}
        });
    }
    return result;
}

char *rctl_update_launch(const char *manifest_url, int *status) {
    pthread_mutex_lock(&gLaunchLock);
    NSString *manifest = manifest_url ? [NSString stringWithUTF8String:manifest_url] : nil;
    if (!secure_manifest_url(manifest)) {
        if (status) *status = 400;
        pthread_mutex_unlock(&gLaunchLock);
        return json_bytes(@{@"error": @"manifest_url_must_be_https"});
    }
    if (![NSFileManager.defaultManager isExecutableFileAtPath:kUpdater]) {
        if (status) *status = 503;
        pthread_mutex_unlock(&gLaunchLock);
        return json_bytes(@{@"error": @"updater_unavailable"});
    }
    [NSFileManager.defaultManager createDirectoryAtPath:kStateRoot withIntermediateDirectories:YES
                                              attributes:@{NSFilePosixPermissions: @0700} error:nil];
    struct stat guardStat = {};
    if (stat(kLaunchGuard.fileSystemRepresentation, &guardStat) == 0 && time(nullptr) - guardStat.st_mtime < 30 * 60) {
        if (status) *status = 409;
        pthread_mutex_unlock(&gLaunchLock);
        return json_bytes(@{@"error": @"update_already_active"});
    }
    unlink(kLaunchGuard.fileSystemRepresentation);
    int guard = open(kLaunchGuard.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
    if (guard < 0) {
        if (status) *status = 409;
        pthread_mutex_unlock(&gLaunchLock);
        return json_bytes(@{@"error": @"update_already_active"});
    }
    close(guard);
    NSString *job = [NSUUID.UUID.UUIDString lowercaseString];
    NSString *request = [kStateRoot stringByAppendingPathComponent:[job stringByAppendingString:@".request.json"]];
    NSData *requestData = [NSJSONSerialization dataWithJSONObject:@{@"job_id": job, @"manifest_url": manifest}
                                                           options:0 error:nil];
    if (!write_file_atomic_mode(requestData, request, 0600)) {
        if (status) *status = 500;
        unlink(kLaunchGuard.fileSystemRepresentation);
        pthread_mutex_unlock(&gLaunchLock);
        return json_bytes(@{@"error": @"update_request_write_failed"});
    }

    // Publish the new job before spawning. Otherwise a fast status poll can
    // observe a terminal result left by the previous transaction.
    if (!write_launch_status(job, @"queued", @"Update accepted", NO)) {
        unlink(request.fileSystemRepresentation);
        unlink(kLaunchGuard.fileSystemRepresentation);
        if (status) *status = 500;
        pthread_mutex_unlock(&gLaunchLock);
        return json_bytes(@{@"error": @"update_status_write_failed"});
    }

    int spawnResult = spawn_updater(kUpdater, request);
    if (spawnResult != 0) {
        unlink(request.fileSystemRepresentation);
        write_launch_status(job, @"failed", @"Could not start updater process", YES);
        if (status) *status = 500;
        unlink(kLaunchGuard.fileSystemRepresentation);
        pthread_mutex_unlock(&gLaunchLock);
        return json_bytes(@{@"error": @"updater_spawn_failed"});
    }
    if (status) *status = 202;
    pthread_mutex_unlock(&gLaunchLock);
    return json_bytes(@{@"accepted": @YES, @"job_id": job});
}

char *rctl_update_status(void) {
    NSData *data = [NSData dataWithContentsOfFile:kStatusPath options:0 error:nil];
    if (!data.length) return json_bytes(@{@"phase": @"idle", @"terminal": @YES});
    id value = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![value isKindOfClass:NSDictionary.class]) return json_bytes(@{@"phase": @"unknown", @"terminal": @YES});
    return json_bytes(value);
}
