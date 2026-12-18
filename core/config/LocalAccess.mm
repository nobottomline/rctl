#import "LocalAccess.h"

#import <Foundation/Foundation.h>
#import <errno.h>
#import <fcntl.h>
#import <pthread.h>
#import <stdlib.h>
#import <string.h>
#import <sys/stat.h>
#import <unistd.h>

#ifndef RCTL_RELAY_CONFIG_PLIST
#define RCTL_RELAY_CONFIG_PLIST @"/var/mobile/Library/Preferences/com.greatlove.rctl.relay.plist"
#endif

namespace {

pthread_mutex_t gRelayConfigLock = PTHREAD_MUTEX_INITIALIZER;

void set_error(char *out, size_t len, const char *value) {
    if (!out || len == 0) return;
    snprintf(out, len, "%s", value ?: "local_access_update_failed");
}

bool entry_has_approved_identity(NSDictionary *entry) {
    if (![entry isKindOfClass:[NSDictionary class]]) return false;
    if ([entry[@"Enabled"] respondsToSelector:@selector(boolValue)] &&
        ![entry[@"Enabled"] boolValue]) return false;
    NSString *url = [entry[@"RelayURL"] isKindOfClass:[NSString class]] ? entry[@"RelayURL"] : nil;
    NSString *secret = [entry[@"DeviceSecret"] isKindOfClass:[NSString class]] ? entry[@"DeviceSecret"] : nil;
    return [url hasPrefix:@"wss://"] && secret.length >= 32;
}

bool has_approved_relay(NSDictionary *root) {
    if (![root isKindOfClass:[NSDictionary class]]) return false;
    if ([root[@"Enabled"] respondsToSelector:@selector(boolValue)] &&
        ![root[@"Enabled"] boolValue]) return false;
    NSArray *relays = [root[@"Relays"] isKindOfClass:[NSArray class]] ? root[@"Relays"] : nil;
    if (!relays) return entry_has_approved_identity(root); // legacy single-relay schema
    for (id entry in relays) {
        if (entry_has_approved_identity(entry)) return true;
    }
    return false;
}

} // namespace

// Atomically write a plist with mode 0600 (preserving existing owner when
// running as root) so DeviceSecret is never exposed with a world-readable mode.
bool rctl_write_private_plist(NSDictionary *dict, NSString *path) {
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:dict
                                                              format:NSPropertyListXMLFormat_v1_0
                                                             options:0
                                                               error:nil];
    if (!data) return false;
    const char *dest = path.fileSystemRepresentation;
    if (!dest) return false;

    struct stat existing = {};
    const bool had_existing = stat(dest, &existing) == 0;

    char *temporary = strdup([[path stringByAppendingString:@".XXXXXX"] fileSystemRepresentation]);
    if (!temporary) return false;
    int fd = mkstemp(temporary);
    if (fd < 0) {
        free(temporary);
        return false;
    }
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    bool ok = fchmod(fd, 0600) == 0;
    if (ok && had_existing && geteuid() == 0) {
        (void)fchown(fd, existing.st_uid, existing.st_gid);
    }
    size_t offset = 0;
    while (ok && offset < data.length) {
        ssize_t n = write(fd, static_cast<const char *>(data.bytes) + offset, data.length - offset);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) { ok = false; break; }
        offset += (size_t)n;
    }
    if (ok) {
        int rc;
        do { rc = fsync(fd); } while (rc < 0 && errno == EINTR);
        if (rc != 0) ok = false;
    }
    if (close(fd) != 0) ok = false;
    if (ok) ok = rename(temporary, dest) == 0;
    if (!ok) unlink(temporary);
    free(temporary);
    return ok;
}

void rctl_relay_config_lock(void) {
    pthread_mutex_lock(&gRelayConfigLock);
}

void rctl_relay_config_unlock(void) {
    pthread_mutex_unlock(&gRelayConfigLock);
}

bool rctl_local_access_enabled(void) {
    @autoreleasepool {
        rctl_relay_config_lock();
        NSDictionary *root = [NSDictionary dictionaryWithContentsOfFile:RCTL_RELAY_CONFIG_PLIST];
        NSNumber *value = [root[@"LocalAccessEnabled"] isKindOfClass:[NSNumber class]]
            ? root[@"LocalAccessEnabled"] : nil;
        const bool enabled = value ? value.boolValue : true;
        rctl_relay_config_unlock();
        return enabled;
    }
}

bool rctl_local_access_set_enabled(bool enabled, char *error, size_t error_len) {
    @autoreleasepool {
        rctl_relay_config_lock();
        NSDictionary *existing = [NSDictionary dictionaryWithContentsOfFile:RCTL_RELAY_CONFIG_PLIST];
        if (![existing isKindOfClass:[NSDictionary class]]) {
            rctl_relay_config_unlock();
            set_error(error, error_len, "relay_config_unavailable");
            return false;
        }
        if (!enabled && !has_approved_relay(existing)) {
            rctl_relay_config_unlock();
            set_error(error, error_len, "approved_relay_required");
            return false;
        }
        NSMutableDictionary *updated = [existing mutableCopy];
        updated[@"LocalAccessEnabled"] = @(enabled);
        if (!rctl_write_private_plist(updated, RCTL_RELAY_CONFIG_PLIST)) {
            rctl_relay_config_unlock();
            set_error(error, error_len, "relay_config_write_failed");
            return false;
        }
        rctl_relay_config_unlock();
        return true;
    }
}
