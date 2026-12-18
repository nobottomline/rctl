#import <Foundation/Foundation.h>
#import <mbedtls/pk.h>
#import <mbedtls/sha256.h>
#import <fcntl.h>
#import <signal.h>
#import <spawn.h>
#import <sys/file.h>
#import <sys/stat.h>
#import <sys/types.h>
#import <sys/wait.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>
#include <errno.h>
#include <time.h>
#include <vector>
#import "../core/platform/Paths.h"
#import "../core/update/UpdatePolicy.h"

extern char **environ;

static NSString *const kPackageID = @"com.greatlove.rctl";
static NSString *const kStateRoot = @"/var/mobile/Library/Caches/com.greatlove.rctl/update";
static NSString *const kStatusPath = @"/var/mobile/Library/Caches/com.greatlove.rctl/update/status.json";
static NSString *const kLaunchGuard = @"/var/mobile/Library/Caches/com.greatlove.rctl/update/active.request";
static NSString *const kRelayPreferences = @"/var/mobile/Library/Preferences/com.greatlove.rctl.relay.plist";
static NSString *const kPublicKeyPath = [] { return RCTL_ROOT_PATH_NS(@"/usr/local/share/rctl/update-public-key.pem"); }();
static const NSUInteger kMaximumManifestBytes = 1 << 20;
static const unsigned long long kMaximumArtifactBytes = 512ULL << 20;
static char *gCleanupRequest = nullptr;

static void cleanupTemporaryLauncher(void) {
    if (gCleanupRequest) unlink(gCleanupRequest);
    free(gCleanupRequest);
    gCleanupRequest = nullptr;
}

static void ensureDirectory(NSString *path) {
    [NSFileManager.defaultManager createDirectoryAtPath:path
                            withIntermediateDirectories:YES
                                             attributes:@{NSFilePosixPermissions: @0700}
                                                  error:nil];
    chmod(path.fileSystemRepresentation, 0700);
}

static bool writeAllFD(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t written = 0;
    while (written < len) {
        ssize_t count = write(fd, p + written, len - written);
        if (count < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (count == 0) return false;
        written += (size_t)count;
    }
    return true;
}

static bool writeAtomicFile(NSString *path, NSData *data, mode_t mode, uid_t uid, gid_t gid, bool setOwner) {
    if (!path.length || !data) return false;
    NSString *tmpl = [path stringByAppendingString:@".tmp.XXXXXX"];
    char *buf = strdup(tmpl.fileSystemRepresentation);
    if (!buf) return false;
    int fd = mkstemp(buf);
    if (fd < 0) { free(buf); return false; }
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    bool ok = (fchmod(fd, mode) == 0);
    if (ok && setOwner) (void)fchown(fd, uid, gid);
    if (ok && data.length > 0) ok = writeAllFD(fd, data.bytes, data.length);
    if (ok) {
        int rc;
        do { rc = fsync(fd); } while (rc < 0 && errno == EINTR);
        if (rc != 0) ok = false;
    }
    if (close(fd) != 0) ok = false;
    if (ok && rename(buf, path.fileSystemRepresentation) != 0) ok = false;
    if (!ok) unlink(buf);
    free(buf);
    return ok;
}

static void writeJSON(NSString *path, NSDictionary *value, mode_t mode) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:value options:0 error:nil];
    if (!data) return;
    (void)writeAtomicFile(path, data, mode, 0, 0, false);
}

static void writeStatus(NSString *job, NSString *phase, NSString *message,
                        NSString *fromVersion, NSString *toVersion, BOOL terminal) {
    ensureDirectory(kStateRoot);
    writeJSON(kStatusPath, @{
        @"job_id": job ?: @"",
        @"phase": phase ?: @"unknown",
        @"message": message ?: @"",
        @"from_version": fromVersion ?: @"",
        @"to_version": toVersion ?: @"",
        @"terminal": @(terminal),
        @"updated_at": @((long long)time(nullptr)),
    }, 0644);
}

static void touchFile(NSString *path) {
    int fd = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_CLOEXEC, 0600);
    if (fd >= 0) {
        (void)ftruncate(fd, 0);
        const char byte = '1';
        (void)writeAllFD(fd, &byte, 1);
        close(fd);
    }
}

static NSDictionary *readJSONObject(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path options:0 error:nil];
    if (!data) return nil;
    id value = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}

static NSString *installedVersion(void) {
    for (NSString *path in @[RCTL_ROOT_PATH_NS(@"/var/lib/dpkg/status")]) {
        NSString *raw = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
        if (!raw) continue;
        for (NSString *stanza in [raw componentsSeparatedByString:@"\n\n"]) {
            BOOL package = NO, installed = NO, architecture = NO;
            NSString *version = nil;
            for (NSString *line in [stanza componentsSeparatedByString:@"\n"]) {
                if ([line isEqualToString:[@"Package: " stringByAppendingString:kPackageID]]) package = YES;
                else if ([line isEqualToString:@"Status: install ok installed"]) installed = YES;
                else if ([line isEqualToString:[@"Architecture: " stringByAppendingString:RCTL_UPDATE_ARCHITECTURE]]) architecture = YES;
                else if ([line hasPrefix:@"Version: "]) version = [line substringFromIndex:9];
            }
            if (package && installed && architecture && version.length) return version;
        }
    }
    return nil;
}

static BOOL secureHTTPSURL(NSString *value) {
    NSURLComponents *parts = [NSURLComponents componentsWithString:value];
    return [parts.scheme.lowercaseString isEqualToString:@"https"] && parts.host.length > 0 &&
           parts.user.length == 0 && parts.password.length == 0 && parts.fragment.length == 0;
}

@interface RCTLBoundedDownload : NSObject <NSURLSessionDataDelegate, NSURLSessionTaskDelegate>
@property(nonatomic, assign) unsigned long long maximum;
@property(nonatomic, assign) unsigned long long received;
@property(nonatomic, strong) NSMutableData *data;
@property(nonatomic, assign) int outputFD;
@property(nonatomic, copy) NSString *failure;
@property(nonatomic, strong) dispatch_semaphore_t done;
@end

@implementation RCTLBoundedDownload
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
        willPerformHTTPRedirection:(NSHTTPURLResponse *)response
                        newRequest:(NSURLRequest *)request
                  completionHandler:(void (^)(NSURLRequest *))completionHandler {
    if (!secureHTTPSURL(request.URL.absoluteString)) {
        self.failure = @"insecure download redirect rejected";
        completionHandler(nil);
        [task cancel];
        return;
    }
    completionHandler(request);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask
 didReceiveResponse:(NSURLResponse *)response
  completionHandler:(void (^)(NSURLSessionResponseDisposition disposition))completionHandler {
    if (![response isKindOfClass:NSHTTPURLResponse.class]) {
        self.failure = @"non-HTTP response";
        completionHandler(NSURLSessionResponseCancel);
        return;
    }
    NSInteger status = [(NSHTTPURLResponse *)response statusCode];
    long long expected = response.expectedContentLength;
    if (status < 200 || status >= 300) self.failure = [NSString stringWithFormat:@"HTTP %ld", (long)status];
    else if (expected > 0 && (unsigned long long)expected > self.maximum) self.failure = @"response exceeds size limit";
    completionHandler(self.failure ? NSURLSessionResponseCancel : NSURLSessionResponseAllow);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveData:(NSData *)data {
    if (self.failure) return;
    if (data.length > self.maximum - self.received) {
        self.failure = @"response exceeds size limit";
        [dataTask cancel];
        return;
    }
    self.received += data.length;
    if (self.outputFD >= 0) {
        if (!writeAllFD(self.outputFD, data.bytes, data.length)) {
            self.failure = @"artifact write failed";
            [dataTask cancel];
            return;
        }
    } else {
        [self.data appendData:data];
    }
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    if (error && !self.failure) self.failure = error.localizedDescription;
    dispatch_semaphore_signal(self.done);
}
@end

static RCTLBoundedDownload *startBoundedDownload(NSString *url, unsigned long long maximum,
                                                 int outputFD, NSTimeInterval timeout) {
    RCTLBoundedDownload *delegate = [RCTLBoundedDownload new];
    delegate.maximum = maximum;
    delegate.data = outputFD < 0 ? [NSMutableData data] : nil;
    delegate.outputFD = outputFD;
    delegate.done = dispatch_semaphore_create(0);
    NSURLSessionConfiguration *configuration = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    configuration.timeoutIntervalForRequest = 30;
    configuration.timeoutIntervalForResource = timeout;
    NSOperationQueue *queue = [NSOperationQueue new];
    queue.maxConcurrentOperationCount = 1;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration delegate:delegate delegateQueue:queue];
    [[session dataTaskWithURL:[NSURL URLWithString:url]] resume];
    if (dispatch_semaphore_wait(delegate.done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)((timeout + 10) * NSEC_PER_SEC))) != 0) {
        delegate.failure = @"download timed out";
        [session invalidateAndCancel];
        // Do not let a late delegate callback write through an fd the caller has
        // already closed. Cancellation completion is expected promptly.
        dispatch_semaphore_wait(delegate.done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
    } else {
        [session finishTasksAndInvalidate];
    }
    return delegate;
}

static NSData *downloadData(NSString *url, NSUInteger maximum, NSString **errorOut) {
    if (!secureHTTPSURL(url)) {
        if (errorOut) *errorOut = @"download URL must be HTTPS without credentials";
        return nil;
    }
    RCTLBoundedDownload *download = startBoundedDownload(url, maximum, -1, 60);
    if (download.failure && errorOut) *errorOut = download.failure;
    return download.failure ? nil : download.data;
}

static BOOL downloadFile(NSString *url, NSString *destination, unsigned long long maximum,
                         NSString **errorOut) {
    if (!secureHTTPSURL(url)) {
        if (errorOut) *errorOut = @"artifact URL must be HTTPS without credentials";
        return NO;
    }
    NSString *temporary = [destination stringByAppendingString:@".download"];
    unlink(temporary.fileSystemRepresentation);
    int output = open(temporary.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (output < 0) {
        if (errorOut) *errorOut = @"artifact destination unavailable";
        return NO;
    }
    RCTLBoundedDownload *download = startBoundedDownload(url, maximum, output, 20 * 60);
    int syncRC;
    do { syncRC = fsync(output); } while (syncRC < 0 && errno == EINTR);
    BOOL synced = syncRC == 0;
    close(output);
    if (download.failure || !synced || rename(temporary.fileSystemRepresentation, destination.fileSystemRepresentation) != 0) {
        unlink(temporary.fileSystemRepresentation);
        if (errorOut) *errorOut = download.failure ?: @"artifact commit failed";
        return NO;
    }
    return YES;
}

static NSString *sha256File(NSString *path) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return nil;
    mbedtls_sha256_context context;
    mbedtls_sha256_init(&context);
    mbedtls_sha256_starts(&context, 0);
    unsigned char buffer[64 * 1024];
    BOOL readOK = YES;
    for (;;) {
        ssize_t count = read(fd, buffer, sizeof(buffer));
        if (count == 0) break;
        if (count < 0) {
            if (errno == EINTR) continue;
            readOK = NO;
            break;
        }
        mbedtls_sha256_update(&context, buffer, (size_t)count);
    }
    close(fd);
    unsigned char digest[32];
    mbedtls_sha256_finish(&context, digest);
    mbedtls_sha256_free(&context);
    if (!readOK) return nil;
    static const char kHex[] = "0123456789abcdef";
    char hex[65];
    for (size_t i = 0; i < sizeof(digest); ++i) {
        hex[i * 2] = kHex[digest[i] >> 4];
        hex[i * 2 + 1] = kHex[digest[i] & 0x0F];
    }
    hex[64] = '\0';
    return [NSString stringWithUTF8String:hex];
}

static BOOL verifyEnvelope(NSData *envelopeData, NSDictionary **payloadOut, NSString **errorOut) {
    id object = [NSJSONSerialization JSONObjectWithData:envelopeData options:0 error:nil];
    if (![object isKindOfClass:NSDictionary.class]) {
        if (errorOut) *errorOut = @"manifest envelope is not JSON";
        return NO;
    }
    NSString *payload64 = [object[@"payload"] isKindOfClass:NSString.class] ? object[@"payload"] : nil;
    NSString *signature64 = [object[@"signature"] isKindOfClass:NSString.class] ? object[@"signature"] : nil;
    NSData *payload = [[NSData alloc] initWithBase64EncodedString:payload64 ?: @"" options:0];
    NSData *signature = [[NSData alloc] initWithBase64EncodedString:signature64 ?: @"" options:0];
    NSMutableData *key = [[NSData dataWithContentsOfFile:kPublicKeyPath] mutableCopy];
    if (!payload.length || !signature.length || !key.length) {
        if (errorOut) *errorOut = @"manifest signature material missing";
        return NO;
    }
    unsigned char zero = 0;
    [key appendBytes:&zero length:1];
    unsigned char digest[32];
    mbedtls_sha256((const unsigned char *)payload.bytes, payload.length, digest, 0);
    mbedtls_pk_context publicKey;
    mbedtls_pk_init(&publicKey);
    int rc = mbedtls_pk_parse_public_key(&publicKey, (const unsigned char *)key.bytes, key.length);
    if (rc == 0) rc = mbedtls_pk_verify(&publicKey, MBEDTLS_MD_SHA256, digest, sizeof(digest),
                                        (const unsigned char *)signature.bytes, signature.length);
    mbedtls_pk_free(&publicKey);
    if (rc != 0) {
        if (errorOut) *errorOut = @"manifest signature rejected";
        return NO;
    }
    id payloadJSON = [NSJSONSerialization JSONObjectWithData:payload options:0 error:nil];
    if (![payloadJSON isKindOfClass:NSDictionary.class]) {
        if (errorOut) *errorOut = @"signed payload is invalid";
        return NO;
    }
    *payloadOut = payloadJSON;
    return YES;
}

static NSDictionary *artifactForVersion(NSDictionary *payload, NSString *version) {
    return rctl_update_artifact(payload, version);
}

static BOOL validateArtifact(NSDictionary *artifact, NSString **errorOut) {
    NSString *version = [artifact[@"version"] isKindOfClass:NSString.class] ? artifact[@"version"] : nil;
    NSString *url = [artifact[@"url"] isKindOfClass:NSString.class] ? artifact[@"url"] : nil;
    NSString *sha = [artifact[@"sha256"] isKindOfClass:NSString.class] ? [artifact[@"sha256"] lowercaseString] : nil;
    NSNumber *size = [artifact[@"size"] isKindOfClass:NSNumber.class] ? artifact[@"size"] : nil;
    NSCharacterSet *nonHex = [NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"].invertedSet;
    if (!version.length || !secureHTTPSURL(url) || sha.length != 64 || [sha rangeOfCharacterFromSet:nonHex].location != NSNotFound ||
        size.unsignedLongLongValue == 0 || size.unsignedLongLongValue > kMaximumArtifactBytes) {
        if (errorOut) *errorOut = @"signed artifact metadata invalid";
        return NO;
    }
    return YES;
}

static int runProcess(NSString *executable, NSArray<NSString *> *arguments, NSString *logPath) {
    NSMutableArray<NSData *> *storage = [NSMutableArray array];
    std::vector<char *> argv;
    NSData *exeData = [[executable stringByAppendingString:@"\0"] dataUsingEncoding:NSUTF8StringEncoding];
    [storage addObject:exeData];
    argv.push_back((char *)exeData.bytes);
    for (NSString *argument in arguments) {
        NSData *data = [[argument stringByAppendingString:@"\0"] dataUsingEncoding:NSUTF8StringEncoding];
        [storage addObject:data];
        argv.push_back((char *)data.bytes);
    }
    argv.push_back(nullptr);
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, logPath.fileSystemRepresentation,
                                     O_WRONLY | O_CREAT | O_APPEND, 0600);
    posix_spawn_file_actions_adddup2(&actions, STDOUT_FILENO, STDERR_FILENO);
    pid_t pid = -1;
    int rc = posix_spawn(&pid, executable.fileSystemRepresentation, &actions, nullptr, argv.data(), environ);
    posix_spawn_file_actions_destroy(&actions);
    if (rc != 0) return rc;
    int status = 0;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
    return WIFEXITED(status) ? WEXITSTATUS(status) : 128;
}

static NSString *captureProcess(NSString *executable, NSArray<NSString *> *arguments) {
    int pipes[2];
    if (pipe(pipes) != 0) return nil;
    fcntl(pipes[0], F_SETFD, FD_CLOEXEC);
    fcntl(pipes[1], F_SETFD, FD_CLOEXEC);
    NSMutableArray<NSData *> *storage = [NSMutableArray array];
    std::vector<char *> argv;
    for (NSString *value in [@[[executable lastPathComponent]] arrayByAddingObjectsFromArray:arguments]) {
        NSData *data = [[value stringByAppendingString:@"\0"] dataUsingEncoding:NSUTF8StringEncoding];
        [storage addObject:data]; argv.push_back((char *)data.bytes);
    }
    argv.push_back(nullptr);
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_adddup2(&actions, pipes[1], STDOUT_FILENO);
    posix_spawn_file_actions_adddup2(&actions, pipes[1], STDERR_FILENO);
    posix_spawn_file_actions_addclose(&actions, pipes[0]);
    posix_spawn_file_actions_addclose(&actions, pipes[1]);
    pid_t pid = -1;
    int rc = posix_spawn(&pid, executable.fileSystemRepresentation, &actions, nullptr, argv.data(), environ);
    posix_spawn_file_actions_destroy(&actions);
    close(pipes[1]);
    if (rc != 0) { close(pipes[0]); return nil; }
    NSMutableData *output = [NSMutableData data];
    uint8_t buffer[4096];
    for (;;) {
        ssize_t count = read(pipes[0], buffer, sizeof(buffer));
        if (count == 0) break;
        if (count < 0) {
            if (errno == EINTR) continue;
            break;
        }
        // Keep draining past the 64 KiB cap so the child never blocks on a full pipe.
        if (output.length < (64 << 10)) {
            NSUInteger room = (64 << 10) - output.length;
            NSUInteger take = (NSUInteger)count < room ? (NSUInteger)count : room;
            [output appendBytes:buffer length:take];
        }
    }
    close(pipes[0]);
    int status = 0;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) return nil;
    return [[NSString alloc] initWithData:output encoding:NSUTF8StringEncoding];
}

static NSString *dpkgPath(void) {
    for (NSString *path in @[RCTL_ROOT_PATH_NS(@"/usr/bin/dpkg"), RCTL_ROOT_PATH_NS(@"/bin/dpkg")]) {
        if ([NSFileManager.defaultManager isExecutableFileAtPath:path]) return path;
    }
    return nil;
}

static BOOL packageMatches(NSString *artifact, NSString *expectedVersion) {
    NSString *tool = nil;
    for (NSString *path in @[RCTL_ROOT_PATH_NS(@"/usr/bin/dpkg-deb"), RCTL_ROOT_PATH_NS(@"/bin/dpkg-deb")]) {
        if ([NSFileManager.defaultManager isExecutableFileAtPath:path]) { tool = path; break; }
    }
    NSString *metadata = tool ? captureProcess(tool, @[@"-f", artifact, @"Package", @"Version", @"Architecture"]) : nil;
    return rctl_update_package_matches(metadata, expectedVersion, RCTL_UPDATE_ARCHITECTURE);
}

static BOOL restoreRelay(NSString *backup, NSString *logPath) {
    if (!backup.length || ![NSFileManager.defaultManager fileExistsAtPath:backup]) return YES;
    NSData *relayData = [NSData dataWithContentsOfFile:backup options:0 error:nil];
    if (!relayData.length || !writeAtomicFile(kRelayPreferences, relayData, 0600, 501, 501, true)) return NO;
    NSString *plist = RCTL_ROOT_PATH_NS(@"/Library/LaunchDaemons/com.greatlove.rctld.plist");
#if defined(RCTL_ROOTLESS)
    NSString *launchctl = RCTL_ROOT_PATH_NS(@"/bin/launchctl");
    runProcess(launchctl, @[@"bootout", @"system/com.greatlove.rctld"], logPath);
    if (runProcess(launchctl, @[@"bootstrap", @"system", plist], logPath) != 0) return NO;
#else
    runProcess(@"/bin/launchctl", @[@"unload", plist], logPath);
    if (runProcess(@"/bin/launchctl", @[@"load", plist], logPath) != 0) return NO;
#endif
    return [[NSData dataWithContentsOfFile:kRelayPreferences] isEqualToData:relayData];
}

static BOOL cleanInstall(NSString *artifact, NSString *relayBackup, NSString *logPath) {
    NSString *dpkg = dpkgPath();
    if (!dpkg) return NO;
    // Rollback also removes unpacked or half-configured targets, not only the
    // fully configured packages accepted by the runtime health check.
    if (runProcess(dpkg, @[@"-r", kPackageID], logPath) != 0) return NO;
    if (runProcess(dpkg, @[@"-i", artifact], logPath) != 0) return NO;
    if (!restoreRelay(relayBackup, logPath)) return NO;
#if defined(RCTL_ROOTLESS)
    // The rootless package manager deliberately defers GUI restart until dpkg exits.
    return runProcess(RCTL_ROOT_PATH_NS(@"/usr/bin/sbreload"), @[], logPath) == 0;
#else
    return YES;
#endif
}

static NSDictionary *localJSON(NSString *path) {
    if (![path hasPrefix:@"/"] || [path containsString:@"\r"] || [path containsString:@"\n"]) return nil;
    int socketFD = socket(AF_INET, SOCK_STREAM, 0);
    if (socketFD < 0) return nil;
    fcntl(socketFD, F_SETFD, FD_CLOEXEC);
    int one = 1;
    setsockopt(socketFD, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    struct timeval timeout = {.tv_sec = 3, .tv_usec = 0};
    setsockopt(socketFD, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    setsockopt(socketFD, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
    sockaddr_in address = {};
    address.sin_family = AF_INET;
    address.sin_port = htons(8080);
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    int crc;
    do { crc = connect(socketFD, (sockaddr *)&address, sizeof(address)); } while (crc < 0 && errno == EINTR);
    if (crc != 0) {
        close(socketFD);
        return nil;
    }
    NSString *request = [NSString stringWithFormat:@"GET %@ HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n", path];
    NSData *requestData = [request dataUsingEncoding:NSASCIIStringEncoding];
    const uint8_t *bytes = (const uint8_t *)requestData.bytes;
    size_t sent = 0;
    while (sent < requestData.length) {
        ssize_t count = send(socketFD, bytes + sent, requestData.length - sent, 0);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) { close(socketFD); return nil; }
        sent += (size_t)count;
    }
    NSMutableData *response = [NSMutableData data];
    uint8_t buffer[4096];
    for (;;) {
        ssize_t count = recv(socketFD, buffer, sizeof(buffer), 0);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) break;
        [response appendBytes:buffer length:(NSUInteger)count];
        if (response.length > (1 << 20)) break;
    }
    close(socketFD);
    if (response.length > (1 << 20)) return nil;
    NSData *separator = [@"\r\n\r\n" dataUsingEncoding:NSASCIIStringEncoding];
    NSRange headerEnd = [response rangeOfData:separator options:0 range:NSMakeRange(0, response.length)];
    if (headerEnd.location == NSNotFound) return nil;
    NSString *header = [[NSString alloc] initWithData:[response subdataWithRange:NSMakeRange(0, headerEnd.location)]
                                             encoding:NSASCIIStringEncoding];
    if (![header hasPrefix:@"HTTP/1.1 200 "]) return nil;
    NSUInteger bodyStart = NSMaxRange(headerEnd);
    NSData *body = [response subdataWithRange:NSMakeRange(bodyStart, response.length - bodyStart)];
    id value = [NSJSONSerialization JSONObjectWithData:body options:0 error:nil];
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}

static BOOL daemonVersionMatchesPackage(NSString *runningVersion, NSString *packageVersion) {
    if (!runningVersion.length || !packageVersion.length) return NO;
    if ([runningVersion isEqualToString:packageVersion]) return YES;
    NSRange revision = [packageVersion rangeOfString:@"-" options:NSBackwardsSearch];
    if (revision.location == NSNotFound) return NO;
    return [runningVersion isEqualToString:[packageVersion substringToIndex:revision.location]];
}

static BOOL verifyRuntime(NSString *version, BOOL expectRelay, NSTimeInterval timeout,
                          NSString *heartbeat) {
    const NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + timeout;
    while (NSProcessInfo.processInfo.systemUptime < deadline) {
        touchFile(heartbeat);
        NSDictionary *capabilities = localJSON(@"/v1/capabilities");
        NSString *runningVersion = [capabilities[@"daemon"] isKindOfClass:NSDictionary.class] ? capabilities[@"daemon"][@"version"] : nil;
        NSNumber *major = [capabilities[@"protocol"] isKindOfClass:NSDictionary.class] ? capabilities[@"protocol"][@"major"] : nil;
        id reportedPackage = capabilities[@"package_version"];
        BOOL versionOK = [reportedPackage isKindOfClass:NSString.class] ? [reportedPackage isEqualToString:version] :
                         daemonVersionMatchesPackage(runningVersion, version);
        BOOL daemonOK = [installedVersion() isEqualToString:version] && versionOK && major.integerValue == 1;
        BOOL springBoardOK = localJSON(@"/v1/deviceinfo") != nil;
        BOOL relayOK = !expectRelay;
        if (expectRelay) {
            NSDictionary *relay = localJSON(@"/v1/relay_status");
            relayOK = [relay[@"connected"] integerValue] > 0;
        }
        if (daemonOK && springBoardOK && relayOK) return YES;
        sleep(3);
    }
    return NO;
}

static BOOL relayExpected(NSString *backup) {
    NSDictionary *root = [NSDictionary dictionaryWithContentsOfFile:backup];
    if (![root[@"Enabled"] boolValue]) return NO;
    NSArray *entries = [root[@"Relays"] isKindOfClass:NSArray.class] ? root[@"Relays"] : @[root ?: @{}];
    for (NSDictionary *entry in entries) {
        if ((![entry[@"Enabled"] respondsToSelector:@selector(boolValue)] || [entry[@"Enabled"] boolValue]) &&
            [entry[@"DeviceSecret"] isKindOfClass:NSString.class] && [entry[@"DeviceSecret"] length] >= 32) return YES;
    }
    return NO;
}

static void cleanupTransactionFiles(NSString *work) {
    if (!work.length) return;
    for (NSString *name in @[@"current.deb", @"current.deb.download", @"target.deb",
                             @"target.deb.download", @"relay.plist"]) {
        unlink([[work stringByAppendingPathComponent:name] fileSystemRepresentation]);
    }
}

static void cleanupLaunchRequest(NSString *job) {
    if (![job isKindOfClass:NSString.class]) return;
    NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:job];
    if (!uuid || ![uuid.UUIDString.lowercaseString isEqualToString:job]) return;
    NSString *request = [kStateRoot stringByAppendingPathComponent:[job stringByAppendingString:@".request.json"]];
    unlink(request.fileSystemRepresentation);
}

static BOOL performRollback(NSDictionary *plan, NSString *message) {
    NSString *work = plan[@"work_dir"];
    touchFile([work stringByAppendingPathComponent:@"rollback_in_progress"]);
    writeStatus(plan[@"job_id"], @"rolling_back", message, plan[@"current_version"], plan[@"target_version"], NO);
    BOOL installed = cleanInstall(plan[@"current_path"], plan[@"relay_backup"], plan[@"log_path"]);
    BOOL verified = installed && verifyRuntime(plan[@"current_version"], [plan[@"expect_relay"] boolValue], 150,
                                               [work stringByAppendingPathComponent:@"heartbeat"]);
    writeStatus(plan[@"job_id"], verified ? @"rolled_back" : @"rollback_failed",
                verified ? @"Previous version restored" : @"Automatic rollback failed",
                plan[@"current_version"], plan[@"target_version"], YES);
    if (verified) {
        touchFile([work stringByAppendingPathComponent:@"rollback_complete"]);
        cleanupTransactionFiles(work);
        cleanupLaunchRequest(plan[@"job_id"]);
    }
    return verified;
}

static int watchdogMain(NSString *planPath, pid_t parentPID) {
    NSDictionary *plan = readJSONObject(planPath);
    if (!plan) return 2;
    NSString *work = plan[@"work_dir"];
    NSString *success = [work stringByAppendingPathComponent:@"success"];
    NSString *rollbackComplete = [work stringByAppendingPathComponent:@"rollback_complete"];
    NSString *heartbeat = [work stringByAppendingPathComponent:@"heartbeat"];
    touchFile([work stringByAppendingPathComponent:@"watchdog_ready"]);
    for (int elapsed = 0; elapsed < 600; elapsed += 5) {
        if ([NSFileManager.defaultManager fileExistsAtPath:success] ||
            [NSFileManager.defaultManager fileExistsAtPath:rollbackComplete]) return 0;
        struct stat st = {};
        BOOL fresh = stat(heartbeat.fileSystemRepresentation, &st) == 0 && time(nullptr) - st.st_mtime < 180;
        BOOL parentAlive = kill(parentPID, 0) == 0 || errno == EPERM;
        if (!parentAlive || !fresh) {
            if (parentAlive) {
                kill(parentPID, SIGTERM);
                for (int i = 0; i < 10 && kill(parentPID, 0) == 0; ++i) sleep(1);
                if (kill(parentPID, 0) == 0) kill(parentPID, SIGKILL);
            }
            int lock = open([[kStateRoot stringByAppendingPathComponent:@"update.lock"] fileSystemRepresentation], O_CREAT | O_RDWR | O_CLOEXEC, 0600);
            int frc = -1;
            if (lock >= 0) { do { frc = flock(lock, LOCK_EX); } while (frc < 0 && errno == EINTR); }
            if (lock < 0 || frc != 0) { if (lock >= 0) close(lock); return 1; }
            if ([NSFileManager.defaultManager fileExistsAtPath:success] ||
                [NSFileManager.defaultManager fileExistsAtPath:rollbackComplete]) {
                flock(lock, LOCK_UN); close(lock);
                return 0;
            }
            BOOL rolledBack = performRollback(plan, parentAlive ? @"Updater stalled; watchdog rollback" : @"Updater exited; watchdog rollback");
            flock(lock, LOCK_UN); close(lock);
            return rolledBack ? 0 : 1;
        }
        sleep(5);
    }
    kill(parentPID, SIGTERM);
    for (int i = 0; i < 10 && kill(parentPID, 0) == 0; ++i) sleep(1);
    if (kill(parentPID, 0) == 0) kill(parentPID, SIGKILL);
    int lock = open([[kStateRoot stringByAppendingPathComponent:@"update.lock"] fileSystemRepresentation], O_CREAT | O_RDWR | O_CLOEXEC, 0600);
    int frc = -1;
    if (lock >= 0) { do { frc = flock(lock, LOCK_EX); } while (frc < 0 && errno == EINTR); }
    if (lock < 0 || frc != 0) { if (lock >= 0) close(lock); return 1; }
    if ([NSFileManager.defaultManager fileExistsAtPath:success] ||
        [NSFileManager.defaultManager fileExistsAtPath:rollbackComplete]) {
        flock(lock, LOCK_UN); close(lock);
        return 0;
    }
    BOOL rolledBack = performRollback(plan, @"Update exceeded watchdog deadline");
    flock(lock, LOCK_UN); close(lock);
    return rolledBack ? 0 : 1;
}

static BOOL spawnWatchdog(NSString *executable, NSString *planPath) {
    NSString *parentPID = [NSString stringWithFormat:@"%d", getpid()];
    NSArray<NSString *> *values = @[executable, @"--watchdog", planPath, parentPID];
    NSMutableArray<NSData *> *storage = [NSMutableArray arrayWithCapacity:values.count];
    std::vector<char *> argv;
    for (NSString *value in values) {
        NSData *data = [[value stringByAppendingString:@"\0"] dataUsingEncoding:NSUTF8StringEncoding];
        [storage addObject:data]; argv.push_back((char *)data.bytes);
    }
    argv.push_back(nullptr);
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_adddup2(&actions, STDOUT_FILENO, STDERR_FILENO);
    pid_t child = -1;
    int result = posix_spawn(&child, executable.fileSystemRepresentation, &actions, nullptr, argv.data(), environ);
    posix_spawn_file_actions_destroy(&actions);
    if (result != 0) return NO;
    NSString *ready = [planPath.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"watchdog_ready"];
    for (int i = 0; i < 100; ++i) {
        if ([NSFileManager.defaultManager fileExistsAtPath:ready]) return YES;
        usleep(100 * 1000);
    }
    return NO;
}

static BOOL detachAndCloseInheritedDescriptors(void) {
    if (setsid() < 0) return NO;
    int descriptorLimit = getdtablesize();
    for (int fd = STDERR_FILENO + 1; fd < descriptorLimit; ++fd) close(fd);
    return YES;
}

static int updateMain(NSString *requestPath, NSString *executable) {
    NSDictionary *request = readJSONObject(requestPath);
    NSString *job = [request[@"job_id"] isKindOfClass:NSString.class] ? request[@"job_id"] : nil;
    NSString *manifestURL = [request[@"manifest_url"] isKindOfClass:NSString.class] ? request[@"manifest_url"] : nil;
    if (!job.length || !secureHTTPSURL(manifestURL)) return 2;
    ensureDirectory(kStateRoot);
    int lock = open([[kStateRoot stringByAppendingPathComponent:@"update.lock"] fileSystemRepresentation], O_CREAT | O_RDWR | O_CLOEXEC, 0600);
    if (lock < 0 || flock(lock, LOCK_EX | LOCK_NB) != 0) {
        writeStatus(job, @"rejected", @"Another update is already active", @"", @"", YES);
        if (lock >= 0) close(lock);
        return 3;
    }
    unlink(kLaunchGuard.fileSystemRepresentation);

    NSString *current = installedVersion();
    NSString *work = [kStateRoot stringByAppendingPathComponent:job];
    ensureDirectory(work);
    NSString *heartbeat = [work stringByAppendingPathComponent:@"heartbeat"];
    NSString *logPath = [work stringByAppendingPathComponent:@"update.log"];
    touchFile(heartbeat);
    writeStatus(job, @"downloading_manifest", @"Downloading signed release catalog", current, @"", NO);

    NSString *error = nil;
#if defined(RCTL_ROOTLESS)
    for (NSString *tool in @[RCTL_ROOT_PATH_NS(@"/usr/bin/dpkg"), RCTL_ROOT_PATH_NS(@"/usr/bin/dpkg-deb"),
                             RCTL_ROOT_PATH_NS(@"/usr/bin/sbreload"), RCTL_ROOT_PATH_NS(@"/bin/launchctl")]) {
        if (![NSFileManager.defaultManager isExecutableFileAtPath:tool]) {
            writeStatus(job, @"failed", @"Required rootless update tool is unavailable", current, @"", YES);
            flock(lock, LOCK_UN); close(lock); return 4;
        }
    }
#endif
    NSData *envelope = downloadData(manifestURL, kMaximumManifestBytes, &error);
    NSDictionary *payload = nil;
    if (!envelope || !verifyEnvelope(envelope, &payload, &error)) {
        writeStatus(job, @"failed", error ?: @"Manifest verification failed", current, @"", YES);
        flock(lock, LOCK_UN); close(lock); return 4;
    }
    NSNumber *protocol = [payload[@"protocol_major"] isKindOfClass:NSNumber.class] ? payload[@"protocol_major"] : nil;
    NSString *target = [payload[@"target_version"] isKindOfClass:NSString.class] ? payload[@"target_version"] : nil;
    NSDictionary *currentArtifact = artifactForVersion(payload, current);
    NSDictionary *targetArtifact = artifactForVersion(payload, target);
    if (!rctl_update_catalog_matches(payload, RCTL_UPDATE_ARCHITECTURE) || protocol.integerValue != 1 || !current.length || !target.length || [target isEqualToString:current] ||
        !validateArtifact(currentArtifact, &error) || !validateArtifact(targetArtifact, &error)) {
        writeStatus(job, @"failed", error ?: @"Signed catalog cannot provide a safe update and rollback", current, target, YES);
        flock(lock, LOCK_UN); close(lock); return 5;
    }

    NSString *currentPath = [work stringByAppendingPathComponent:@"current.deb"];
    NSString *targetPath = [work stringByAppendingPathComponent:@"target.deb"];
    NSArray *items = @[@{ @"metadata": currentArtifact, @"path": currentPath },
                       @{ @"metadata": targetArtifact, @"path": targetPath }];
    for (NSDictionary *item in items) {
        NSDictionary *metadata = item[@"metadata"];
        NSString *path = item[@"path"];
        writeStatus(job, @"downloading_artifacts", [@"Downloading " stringByAppendingString:metadata[@"version"]], current, target, NO);
        touchFile(heartbeat);
        if (!downloadFile(metadata[@"url"], path, kMaximumArtifactBytes, &error)) {
            writeStatus(job, @"failed", error ?: @"Artifact download failed", current, target, YES);
            cleanupTransactionFiles(work);
            flock(lock, LOCK_UN); close(lock); return 6;
        }
        struct stat st = {};
        NSString *digest = sha256File(path);
        NSString *expectedSHA = [metadata[@"sha256"] isKindOfClass:NSString.class] ? [metadata[@"sha256"] lowercaseString] : nil;
        if (stat(path.fileSystemRepresentation, &st) != 0 || (unsigned long long)st.st_size != [metadata[@"size"] unsignedLongLongValue] ||
            !expectedSHA || ![digest isEqualToString:expectedSHA] || !packageMatches(path, metadata[@"version"])) {
            writeStatus(job, @"failed", @"Artifact checksum or size mismatch", current, target, YES);
            cleanupTransactionFiles(work);
            flock(lock, LOCK_UN); close(lock); return 7;
        }
        chmod(path.fileSystemRepresentation, 0600);
    }

    NSString *relayBackup = [work stringByAppendingPathComponent:@"relay.plist"];
    if ([NSFileManager.defaultManager fileExistsAtPath:kRelayPreferences]) {
        NSError *backupError = nil;
        if (![NSFileManager.defaultManager copyItemAtPath:kRelayPreferences toPath:relayBackup error:&backupError]) {
            writeStatus(job, @"failed", @"Could not preserve relay identity", current, target, YES);
            cleanupTransactionFiles(work);
            flock(lock, LOCK_UN); close(lock); return 8;
        }
        chmod(relayBackup.fileSystemRepresentation, 0600);
    }
    NSDictionary *plan = @{
        @"job_id": job, @"work_dir": work, @"log_path": logPath,
        @"current_version": current, @"target_version": target,
        @"current_path": currentPath, @"target_path": targetPath,
        @"relay_backup": relayBackup, @"expect_relay": @(relayExpected(relayBackup)),
    };
    NSString *planPath = [work stringByAppendingPathComponent:@"plan.json"];
    writeJSON(planPath, plan, 0600);
    if (!spawnWatchdog(executable, planPath)) {
        writeStatus(job, @"failed", @"Could not start external watchdog", current, target, YES);
        cleanupTransactionFiles(work);
        flock(lock, LOCK_UN); close(lock); return 8;
    }

    writeStatus(job, @"installing", @"Installing verified package", current, target, NO);
    touchFile(heartbeat);
    BOOL installed = cleanInstall(targetPath, relayBackup, logPath);
    writeStatus(job, @"verifying", @"Checking daemon, SpringBoard IPC, and relay", current, target, NO);
    touchFile(heartbeat);
    BOOL verified = installed && verifyRuntime(target, [plan[@"expect_relay"] boolValue], 180, heartbeat);
    if (verified) {
        touchFile([work stringByAppendingPathComponent:@"success"]);
        cleanupTransactionFiles(work);
        writeStatus(job, @"complete", @"Update verified", current, target, YES);
        flock(lock, LOCK_UN); close(lock); return 0;
    }
    BOOL rolledBack = performRollback(plan, installed ? @"Runtime verification failed" : @"Installation failed");
    flock(lock, LOCK_UN); close(lock);
    return rolledBack ? 9 : 10;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc == 3 && !strcmp(argv[1], "--verify-envelope")) {
            NSData *data = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:argv[2]] options:0 error:nil];
            NSDictionary *payload = nil;
            NSString *error = nil;
            if (!data || !verifyEnvelope(data, &payload, &error) || !rctl_update_catalog_matches(payload, RCTL_UPDATE_ARCHITECTURE)) {
                fprintf(stderr, "VERIFY_FAILED %s\n", (error ?: @"read failed").UTF8String);
                return 1;
            }
            NSString *target = [payload[@"target_version"] isKindOfClass:NSString.class] ? payload[@"target_version"] : @"";
            printf("VERIFIED %s\n", target.UTF8String);
            return 0;
        }
        if (argc == 4 && !strcmp(argv[1], "--watchdog")) {
            if (!detachAndCloseInheritedDescriptors()) return 70;
            return watchdogMain([NSString stringWithUTF8String:argv[2]], (pid_t)atoi(argv[3]));
        }
        if (argc == 3 && !strcmp(argv[1], "--run")) {
            gCleanupRequest = strdup(argv[2]);
            atexit(cleanupTemporaryLauncher);
            if (!detachAndCloseInheritedDescriptors()) {
                NSDictionary *request = readJSONObject([NSString stringWithUTF8String:argv[2]]);
                NSString *job = [request[@"job_id"] isKindOfClass:NSString.class] ? request[@"job_id"] : @"";
                writeStatus(job, @"failed", @"Could not detach updater process", @"", @"", YES);
                unlink(kLaunchGuard.fileSystemRepresentation);
                return 70;
            }
            return updateMain([NSString stringWithUTF8String:argv[2]], [NSString stringWithUTF8String:argv[0]]);
        }
        fprintf(stderr, "usage: rctl-updater --run request.json\n");
        return 64;
    }
}
