#import <Foundation/Foundation.h>

#include "security/DestructiveActions.h"
#include <assert.h>
#include <initializer_list>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static void expect_path_denied(const char *path) {
    char reason[96] = {};
    assert(!rctl_destructive_path_allowed(path, reason, sizeof(reason)));
    assert(reason[0]);
}

int main(void) {
    @autoreleasepool {
#if defined(RCTL_TEST_UNRESOLVED_BOOTSTRAP)
        // Built with an empty install prefix: the bootstrap resolves to "/",
        // so the jailbreak tree is unknown and both writes and reads fail
        // closed, including paths that are ordinary user data elsewhere.
        char unresolved[96] = {};
        assert(!rctl_destructive_read_allowed("/", unresolved, sizeof(unresolved)) && !strcmp(unresolved, "protected_jailbreak_path"));
        for (const char *path : {"/var/mobile/Media/test.jpg", "/var/mobile/Documents", "/private/var/root/notes.txt"}) {
            unresolved[0] = 0;
            assert(!rctl_destructive_path_allowed(path, unresolved, sizeof(unresolved)) && !strcmp(unresolved, "protected_jailbreak_path"));
            unresolved[0] = 0;
            assert(!rctl_destructive_read_allowed(path, unresolved, sizeof(unresolved)) && !strcmp(unresolved, "protected_jailbreak_path"));
        }
        puts("DestructiveActionsTest (unresolved rootless bootstrap fails closed) passed");
        return 0;
#endif
        expect_path_denied("/");
        expect_path_denied("/System");
        expect_path_denied("/System/Library/CoreServices");
        expect_path_denied("/private/var/lib/dpkg/status");
        expect_path_denied("/var/mobile/rctl/index.html");
        expect_path_denied("/private/var/mobile/Library/Preferences/com.greatlove.rctl.relay.plist");
#if defined(RCTL_ROOTLESS)
        expect_path_denied("/var/jb/usr/bin/dpkg");
        expect_path_denied("/private/var/jb/usr/local/bin/rctld");
        expect_path_denied("/private/preboot/rctl-test/jb/usr/local/bin/rctld");
        expect_path_denied("/private/preboot/rctl-test/jb/var/lib/dpkg/status");
        expect_path_denied("/private/preboot/rctl-test");
#endif

        char reason[96] = {};
        assert(rctl_destructive_path_allowed("/var/mobile/Media/test.jpg", reason, sizeof(reason)));

        NSString *status = @"Package: essential.test\nEssential: yes\nStatus: install ok installed\n\n"
                            "Package: ordinary.test\nStatus: install ok installed\n\n";
        char tmpDir[] = "/tmp/rctl-destructive-test.XXXXXX";
        assert(mkdtemp(tmpDir) != nullptr);
        NSString *path = [[NSString stringWithUTF8String:tmpDir] stringByAppendingPathComponent:@"status"];
        assert([status writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil]);
        assert(!rctl_destructive_package_allowed("com.greatlove.rctl", path.fileSystemRepresentation,
                                                 reason, sizeof(reason)));
        assert(!rctl_destructive_package_allowed("essential.test", path.fileSystemRepresentation,
                                                 reason, sizeof(reason)));
        assert(rctl_destructive_package_allowed("ordinary.test", path.fileSystemRepresentation,
                                                reason, sizeof(reason)));
        assert(!rctl_destructive_package_allowed("not-installed", path.fileSystemRepresentation,
                                                 reason, sizeof(reason)));
        unlink(path.fileSystemRepresentation);
        rmdir(tmpDir);

        // Remote principals: the shared protected names, essential and
        // required packages; LAN keeps its narrower rule.
        NSString *remoteStatus = @"Package: required.test\nPriority: required\nStatus: install ok installed\n\n"
                                  "Package: ordinary.test\nStatus: install ok installed\n\n";
        assert([remoteStatus writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil]);
        assert(rctl_destructive_package_allowed("required.test", path.fileSystemRepresentation, reason, sizeof(reason)));
        assert(!rctl_remote_package_removal_allowed("required.test", path.fileSystemRepresentation, reason, sizeof(reason)) &&
               !strcmp(reason, "protected_package"));
        assert(!rctl_remote_package_removal_allowed("openssh", path.fileSystemRepresentation, reason, sizeof(reason)) &&
               !strcmp(reason, "protected_package"));
        assert(!rctl_remote_package_removal_allowed("absent.test", path.fileSystemRepresentation, reason, sizeof(reason)) &&
               !strcmp(reason, "package_not_installed"));
        assert(rctl_remote_package_removal_allowed("ordinary.test", path.fileSystemRepresentation, reason, sizeof(reason)));

        // Controller reads: protected trees, files and credential artifacts are
        // refused, but the root and the ancestors of protected paths are not.
        assert(rctl_destructive_read_allowed("/", reason, sizeof(reason)));
        assert(rctl_destructive_read_allowed("/var/mobile/Library/Preferences", reason, sizeof(reason)));
        assert(!rctl_destructive_read_allowed("/usr/bin/true", reason, sizeof(reason)));
        assert(!rctl_destructive_read_allowed("/var/mobile/Library/Preferences/com.greatlove.rctl.relay.plist", reason, sizeof(reason)));
        assert(!rctl_destructive_read_allowed("/private/var/mobile/Library/Preferences/com.greatlove.rctl.relay.plist.Q1w2E3",
                                              reason, sizeof(reason)));
#if defined(RCTL_ROOTLESS)
        // The relocated bootstrap and its aliases are unreadable; user data is not.
        assert(!rctl_destructive_read_allowed("/private/preboot/rctl-test/jb/usr/local/bin/rctld", reason, sizeof(reason)) &&
               !strcmp(reason, "protected_jailbreak_path"));
        assert(!rctl_destructive_read_allowed("/var/jb/etc/apt/sources.list.d", reason, sizeof(reason)));
        assert(!rctl_destructive_read_allowed("/private/var/jb", reason, sizeof(reason)));
        assert(rctl_destructive_read_allowed("/var/mobile/Media/test.jpg", reason, sizeof(reason)));
#endif
        assert(rctl_relay_credential_path("/private/var/tmp/com.greatlove.rctl.relay.plist.rctl-preserve"));
        assert(!rctl_relay_credential_path("/var/mobile/Library/Preferences/com.example.plist"));

        int statusCode = 200;
        char *issued = rctl_destructive_issue("respring", "SpringBoard", &statusCode);
        NSData *data = [NSData dataWithBytes:issued length:strlen(issued)];
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        free(issued);
        NSString *token = json[@"token"];
        assert(token.length == 64);
        assert(rctl_destructive_consume("respring", "SpringBoard", token.UTF8String,
                                        &statusCode, reason, sizeof(reason)));
        assert(!rctl_destructive_consume("respring", "SpringBoard", token.UTF8String,
                                         &statusCode, reason, sizeof(reason)));

        char *updateIssued = rctl_destructive_issue("device_update", "https://releases.example/update.json", &statusCode);
        assert(statusCode == 200);
        free(updateIssued);
        char *badUpdate = rctl_destructive_issue("device_update", "http://releases.example/update.json", &statusCode);
        assert(statusCode == 403);
        free(badUpdate);

        char *localAccess = rctl_destructive_issue("local_access", "relay-only", &statusCode);
        assert(statusCode == 200);
        free(localAccess);
        char *badLocalAccess = rctl_destructive_issue("local_access", "off", &statusCode);
        assert(statusCode == 403);
        free(badLocalAccess);
    }
    puts("DestructiveActionsTest passed");
    return 0;
}
