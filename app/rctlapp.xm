#import <mach/mach_time.h>
// rctlapp — app-side media agent injected into every UIKit app. The foreground app
// owns still/live camera capture and sends media to rctld over loopback. A separate
// A lazy AudioUnit hook replaces supported app microphone buffers with fresh browser PCM.
// AVFoundation still capture is runtime-driven; scoped bundle/TCC hooks prevent a
// host app without camera declarations or permission from aborting our capture.
#import <UIKit/UIKit.h>
#import "platform/Paths.h"
#import <objc/message.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <errno.h>
#import <notify.h>
#import <sys/socket.h>
#import <sys/uio.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <unistd.h>
#import <AudioToolbox/AudioToolbox.h>
#import <substrate.h>
#include <stdatomic.h>
#include <string.h>

typedef OSStatus (*rctl_virtual_mic_process_fn)(AudioUnit, AudioUnitRenderActionFlags *,
                                                const AudioTimeStamp *, UInt32, UInt32,
                                                AudioBufferList *, OSStatus);
typedef void (*rctl_virtual_mic_activate_fn)(void);
typedef OSStatus (*rctl_audio_unit_render_fn)(AudioUnit, AudioUnitRenderActionFlags *,
                                              const AudioTimeStamp *, UInt32, UInt32,
                                              AudioBufferList *);
static _Atomic(rctl_virtual_mic_process_fn) gRctlVirtualMicProcess = NULL;
static rctl_virtual_mic_activate_fn gRctlVirtualMicActivate = NULL;
static rctl_audio_unit_render_fn gRctlOriginalAudioUnitRender = NULL;

static OSStatus rctl_audio_unit_render(AudioUnit unit, AudioUnitRenderActionFlags *flags,
                                      const AudioTimeStamp *timestamp, UInt32 bus, UInt32 frames,
                                      AudioBufferList *buffers) {
    OSStatus status = gRctlOriginalAudioUnitRender(unit, flags, timestamp, bus, frames, buffers);
    rctl_virtual_mic_process_fn process = atomic_load_explicit(
        &gRctlVirtualMicProcess, memory_order_acquire);
    return process ? process(unit, flags, timestamp, bus, frames, buffers, status) : status;
}

// Hooking AudioUnitRender during process startup breaks RemoteIO capture on this
// iOS 14 arm64e target even when the replacement is a pure pass-through. Install
// the proven MSHookFunction trampoline only after Talk begins, and only in the
// active foreground app. The replacement itself stays in this original
// Substitute-loaded image; the optional media dylib only owns post-processing.
static void rctl_install_virtual_mic_hook(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIApplication *application = [UIApplication sharedApplication];
        if (!application || application.applicationState != UIApplicationStateActive) return;
        if (gRctlVirtualMicActivate) gRctlVirtualMicActivate();
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            void *symbol = dlsym(RTLD_DEFAULT, "AudioUnitRender");
            if (symbol) MSHookFunction(symbol, (void *)rctl_audio_unit_render,
                                       (void **)&gRctlOriginalAudioUnitRender);
        });
    });
}

static void vmic_cb(CFNotificationCenterRef center, void *observer, CFStringRef name,
                    const void *object, CFDictionaryRef userInfo) {
    (void)center; (void)observer; (void)name; (void)object; (void)userInfo;
    rctl_install_virtual_mic_hook();
}

// Mute the camera shutter for OUR snaps only. AVCaptureStillImageOutput plays a
// system sound on capture; gRctlSnapping is set just around our captureStillImage
// call so the host app's own sounds are untouched. We suppress ALL system sounds
// in that brief window so the shutter is caught whatever its sound id. (typedef so
// the block-typed completion parameter parses in %hookf.)
typedef void (^RctlSoundDone)(void);
static _Atomic int gRctlSnapping = 0;
// Force the camera TCC check to "granted" ONLY during our snap or active live
// camera session, so the capture works in any app without the system prompt.
// Still snaps and live camera track independent states so a still snap's
// timeout or cancellation can never clear live-camera TCC gating.
static _Atomic bool gRctlLiveCapturing = false;
static _Atomic int gRctlStillCapturing = 0;
static inline bool rctl_tcc_capture_active(void) {
    return atomic_load_explicit(&gRctlLiveCapturing, memory_order_acquire) ||
           atomic_load_explicit(&gRctlStillCapturing, memory_order_acquire) > 0;
}
void rctl_camera_tcc_set_active(BOOL active) {
    atomic_store_explicit(&gRctlLiveCapturing, active ? true : false, memory_order_release);
}

static int (*orig_TCCAccessPreflight)(CFStringRef, CFDictionaryRef);
static void (*orig_TCCAccessRequest)(CFStringRef, CFDictionaryRef, void (^)(BOOL));
static int rctl_TCCAccessPreflight(CFStringRef service, CFDictionaryRef options) {
    if (rctl_tcc_capture_active() && service && CFStringCompare(service, CFSTR("kTCCServiceCamera"), 0) == kCFCompareEqualTo)
        return 0; // kTCCAccessPreflightGranted
    return orig_TCCAccessPreflight ? orig_TCCAccessPreflight(service, options) : 2;
}
static void rctl_TCCAccessRequest(CFStringRef service, CFDictionaryRef options, void (^completion)(BOOL)) {
    if (rctl_tcc_capture_active() && service && CFStringCompare(service, CFSTR("kTCCServiceCamera"), 0) == kCFCompareEqualTo) {
        if (completion) completion(YES);
        return;
    }
    if (orig_TCCAccessRequest) orig_TCCAccessRequest(service, options, completion);
    else if (completion) completion(NO);
}
%hookf(void, AudioServicesPlaySystemSound, SystemSoundID sid) {
    (void)sid;
    if (atomic_load_explicit(&gRctlSnapping, memory_order_acquire) > 0) return;
    %orig;
}
%hookf(void, AudioServicesPlaySystemSoundWithCompletion, SystemSoundID sid, RctlSoundDone block) {
    (void)sid;
    if (atomic_load_explicit(&gRctlSnapping, memory_order_acquire) > 0) { if (block) block(); return; }
    %orig;
}

static bool rctl_writev_all(int fd, const void *a, size_t alen, const void *b, size_t blen) {
    struct iovec iov[2] = { { (void *)a, alen }, { (void *)b, blen } };
    int cnt = (blen > 0) ? 2 : 1;
    int idx = 0;
    while (idx < cnt) {
        ssize_t n = writev(fd, iov + idx, cnt - idx);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        size_t sent = (size_t)n;
        while (idx < cnt && sent >= iov[idx].iov_len) {
            sent -= iov[idx].iov_len;
            idx++;
        }
        if (idx < cnt && sent > 0) {
            iov[idx].iov_base = (uint8_t *)iov[idx].iov_base + sent;
            iov[idx].iov_len -= sent;
        }
    }
    return true;
}

// Guest capture has its own ticket and cancellation generation. Neither a late
// completion nor a queued start may publish into a replacement session.
static _Atomic(unsigned) gGuestCameraGeneration = 0;
static id gGuestStillSession = nil;
static NSString *gGuestStillTicket = nil;
static double guest_camera_now() {
    static mach_timebase_info_data_t base = [] { mach_timebase_info_data_t b; mach_timebase_info(&b); return b; }();
    return (double)mach_continuous_time() * base.numer / base.denom / 1e9;
}
static NSData *guest_camera_http(NSString *path, NSData *body) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return nil;
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    struct timeval timeout = {2, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
    struct sockaddr_in address = {};
    address.sin_family = AF_INET;
    address.sin_port = htons(8080);
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    uint8_t raw[8192];
    size_t total = 0;
    if (connect(fd, (struct sockaddr *)&address, sizeof(address)) == 0) {
        NSString *header = [NSString stringWithFormat:@"%@ %@ HTTP/1.1\r\nHost: localhost\r\nContent-Length: %lu\r\nConnection: close\r\n\r\n",
                            body ? @"POST" : @"GET", path, (unsigned long)body.length];
        NSData *head = [header dataUsingEncoding:NSUTF8StringEncoding];
        if (head && rctl_writev_all(fd, head.bytes, head.length, body.bytes, body.length)) {
            while (total < sizeof(raw)) {
                ssize_t count = read(fd, raw + total, sizeof(raw) - total);
                if (count < 0) { if (errno == EINTR) continue; break; }
                if (count == 0) break;
                total += (size_t)count;
            }
        }
    }
    close(fd);
    if (total < 12 || memcmp(raw, "HTTP/1.1 200", 12) != 0) return nil;
    const uint8_t *split = (const uint8_t *)memmem(raw, total, "\r\n\r\n", 4);
    if (!split) return nil;
    const uint8_t *bodyPtr = split + 4;
    return [NSData dataWithBytes:bodyPtr length:total - (size_t)(bodyPtr - raw)];
}
static void guest_camera_cancel() {
    atomic_fetch_add(&gGuestCameraGeneration, 1);
    if (gGuestStillSession) { ((void(*)(id, SEL))objc_msgSend)(gGuestStillSession, NSSelectorFromString(@"stopRunning")); gGuestStillSession = nil; }
    NSString *ticket = gGuestStillTicket;
    gGuestStillTicket = nil;
    if (ticket) dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        guest_camera_http([@"/v1/guest_camera_stopped?ticket=" stringByAppendingString:ticket], [NSData data]);
    });
}

// Send the JPEG to the root daemon over a RAW loopback socket. A sandboxed App
// Store app can't write /tmp and ATS blocks NSURLSession http://, but a raw socket
// to 127.0.0.1 is exempt from ATS and allowed by the app sandbox's outbound rules.
static void rctl_upload(NSData *jpeg) {
    if (!jpeg.length) return;
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return;
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    struct timeval timeout = {5, 0};
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
    struct sockaddr_in a; memset(&a, 0, sizeof a);
    a.sin_family = AF_INET; a.sin_port = htons(8080); a.sin_addr.s_addr = htonl(0x7f000001);
    if (connect(fd, (struct sockaddr *)&a, sizeof a) == 0) {
        char hdr[200];
        int hn = snprintf(hdr, sizeof hdr,
            "POST /v1/cam_upload HTTP/1.1\r\nHost: x\r\nContent-Length: %lu\r\nConnection: close\r\n\r\n",
            (unsigned long)jpeg.length);
        if (hn > 0 && (size_t)hn < sizeof(hdr)) {
            (void)rctl_writev_all(fd, hdr, (size_t)hn, jpeg.bytes, jpeg.length);
        }
    }
    close(fd);
}

static void caplog(NSString *s) { (void)s; }   // diagnostics off for production

static void rctl_capture(int position, NSString *guestTicket = nil, double guestDeadline = 0, unsigned guestGeneration = 0) {
    dispatch_async(dispatch_get_main_queue(), ^{
      __block bool tccHeld = false;
      void (^releaseTcc)(void) = ^{
          if (tccHeld) {
              tccHeld = false;
              atomic_fetch_sub_explicit(&gRctlStillCapturing, 1, memory_order_acq_rel);
          }
      };
      @try {
        if (guestTicket && (guestGeneration != atomic_load(&gGuestCameraGeneration) || guest_camera_now() >= guestDeadline)) return;
        NSString *pn = [[NSProcessInfo processInfo] processName];
        UIApplication *app = [UIApplication sharedApplication];
        long st = app ? [app applicationState] : -1;
        caplog([NSString stringWithFormat:@"NOTIFY recv proc=%@ state=%ld", pn, st]);   // who heard it
        // SpringBoard also gets us injected and reports Active, but it can't be a
        // camera client (it just fails and races the real app for the device) — skip it.
        if ([pn isEqualToString:@"SpringBoard"]) return;
        if (!app || st != UIApplicationStateActive) { return; }   // only the frontmost app acts
        caplog([NSString stringWithFormat:@"FIRE pos=%d state=%ld", position, st]);
        atomic_fetch_add_explicit(&gRctlStillCapturing, 1, memory_order_acq_rel);
        tccHeld = true;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), releaseTcc);
        static dispatch_once_t avfOnce;
        dispatch_once(&avfOnce, ^{
            dlopen("/System/Library/Frameworks/AVFoundation.framework/AVFoundation", RTLD_LAZY);
        });
        Class CDev = NSClassFromString(@"AVCaptureDevice");
        Class CInput = NSClassFromString(@"AVCaptureDeviceInput");
        Class CSession = NSClassFromString(@"AVCaptureSession");
        Class CStill = NSClassFromString(@"AVCaptureStillImageOutput");
        if (!CDev || !CInput || !CSession || !CStill) { caplog(@"no AVF classes"); releaseTcc(); return; }
        long auth = ((long (*)(id, SEL, id))objc_msgSend)((id)CDev, NSSelectorFromString(@"authorizationStatusForMediaType:"), @"vide");
        caplog([NSString stringWithFormat:@"authStatus=%ld", auth]);

        id chosen = nil;
        NSArray *devs = ((id (*)(id, SEL, id))objc_msgSend)((id)CDev, NSSelectorFromString(@"devicesWithMediaType:"), @"vide");
        for (id d in devs) { long p = ((long (*)(id, SEL))objc_msgSend)(d, NSSelectorFromString(@"position")); if (p == position) { chosen = d; break; } }
        if (!chosen) chosen = ((id (*)(id, SEL, id))objc_msgSend)((id)CDev, NSSelectorFromString(@"defaultDeviceWithMediaType:"), @"vide");
        if (!chosen) { caplog(@"no device"); releaseTcc(); return; }

        NSError *err = nil;
        id input = ((id (*)(id, SEL, id, NSError **))objc_msgSend)((id)CInput, NSSelectorFromString(@"deviceInputWithDevice:error:"), chosen, &err);
        if (!input) { caplog([NSString stringWithFormat:@"no input: %@", err]); releaseTcc(); return; }
        id session = ((id (*)(id, SEL))objc_msgSend)(((id (*)(id, SEL))objc_msgSend)((id)CSession, NSSelectorFromString(@"alloc")), NSSelectorFromString(@"init"));
        ((void (*)(id, SEL, id))objc_msgSend)(session, NSSelectorFromString(@"setSessionPreset:"), @"AVCaptureSessionPresetPhoto");
        if (!((BOOL (*)(id, SEL, id))objc_msgSend)(session, NSSelectorFromString(@"canAddInput:"), input)) { releaseTcc(); return; }
        ((void (*)(id, SEL, id))objc_msgSend)(session, NSSelectorFromString(@"addInput:"), input);
        id out = ((id (*)(id, SEL))objc_msgSend)(((id (*)(id, SEL))objc_msgSend)((id)CStill, NSSelectorFromString(@"alloc")), NSSelectorFromString(@"init"));
        ((void (*)(id, SEL, id))objc_msgSend)(out, NSSelectorFromString(@"setOutputSettings:"), @{ @"AVVideoCodecKey": @"jpeg" });
        if (!((BOOL (*)(id, SEL, id))objc_msgSend)(session, NSSelectorFromString(@"canAddOutput:"), out)) { releaseTcc(); return; }
        ((void (*)(id, SEL, id))objc_msgSend)(session, NSSelectorFromString(@"addOutput:"), out);
        if (guestTicket) {
            gGuestStillSession = session;
            gGuestStillTicket = guestTicket;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(0.0, guestDeadline - guest_camera_now()) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (guestGeneration == atomic_load(&gGuestCameraGeneration)) { guest_camera_cancel(); releaseTcc(); }
            });
        }
        ((void (*)(id, SEL))objc_msgSend)(session, NSSelectorFromString(@"startRunning"));

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
          @try {
            if (guestTicket && (guestGeneration != atomic_load(&gGuestCameraGeneration) || guest_camera_now() >= guestDeadline)) { releaseTcc(); return; }
            BOOL run = ((BOOL (*)(id, SEL))objc_msgSend)(session, NSSelectorFromString(@"isRunning"));
            id conn = ((id (*)(id, SEL, id))objc_msgSend)(out, NSSelectorFromString(@"connectionWithMediaType:"), @"vide");
            caplog([NSString stringWithFormat:@"running=%d conn=%d", run, conn != nil]);
            if (!conn) { ((void (*)(id, SEL))objc_msgSend)(session, NSSelectorFromString(@"stopRunning")); releaseTcc(); return; }
            // Match the photo to the device/app orientation (else it's sideways in
            // landscape). UIInterfaceOrientation 1..4 maps 1:1 to AVCaptureVideoOrientation.
            long io = ((long (*)(id, SEL))objc_msgSend)([UIApplication sharedApplication], NSSelectorFromString(@"statusBarOrientation"));
            if (io >= 1 && io <= 4 && ((BOOL (*)(id, SEL))objc_msgSend)(conn, NSSelectorFromString(@"isVideoOrientationSupported")))
                ((void (*)(id, SEL, long))objc_msgSend)(conn, NSSelectorFromString(@"setVideoOrientation:"), io);
            void (^done)(void *, NSError *) = ^(void *sbuf, NSError *e) {
              @try {
                NSData *jpeg = sbuf ? ((id (*)(id, SEL, void *))objc_msgSend)((id)CStill, NSSelectorFromString(@"jpegStillImageNSDataRepresentation:"), sbuf) : nil;
                caplog([NSString stringWithFormat:@"completion jpeg=%lu err=%@", (unsigned long)jpeg.length, e]);
                if (jpeg.length) {
                    if (!guestTicket) rctl_upload(jpeg);
                    else if (guestGeneration == atomic_load(&gGuestCameraGeneration) && guest_camera_now() < guestDeadline)
                        guest_camera_http([@"/v1/guest_camera_upload?ticket=" stringByAppendingString:guestTicket], jpeg);
                }   // raw-socket loopback POST to the daemon
              } @catch (id e) {}
              ((void (*)(id, SEL))objc_msgSend)(session, NSSelectorFromString(@"stopRunning"));
              dispatch_async(dispatch_get_main_queue(), ^{
                  releaseTcc();
                  if (guestTicket && guestGeneration == atomic_load(&gGuestCameraGeneration)) guest_camera_cancel();
              });
            };
            atomic_fetch_add_explicit(&gRctlSnapping, 1, memory_order_acq_rel);   // mute the shutter for this snap
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                atomic_fetch_sub_explicit(&gRctlSnapping, 1, memory_order_acq_rel);
            });
            @try { ((void (*)(id, SEL, id, id))objc_msgSend)(out, NSSelectorFromString(@"captureStillImageAsynchronouslyFromConnection:completionHandler:"), conn, done); }
            @catch (NSException *ex) { caplog([NSString stringWithFormat:@"capture threw %@", ex.reason]); ((void (*)(id, SEL))objc_msgSend)(session, NSSelectorFromString(@"stopRunning")); releaseTcc(); }
          } @catch (id e) { releaseTcc(); }
        });
      } @catch (id e) { releaseTcc(); }
    });
}

static void guest_cam_cb(CFNotificationCenterRef, void *, CFStringRef name, const void *, CFDictionaryRef) {
    if(CFStringCompare(name,CFSTR("com.greatlove.rctl.cam.guest.cancel"),0)==kCFCompareEqualTo){dispatch_async(dispatch_get_main_queue(),^{guest_camera_cancel();});return;}
    dispatch_async(dispatch_get_main_queue(),^{
        UIApplication *app=[UIApplication sharedApplication];
        if(app.applicationState!=UIApplicationStateActive)return;
        unsigned observedGeneration=atomic_load(&gGuestCameraGeneration);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{
            double issued=guest_camera_now();NSData *data=guest_camera_http(@"/v1/guest_camera_ticket",nil);
            NSDictionary *ticket=data?[NSJSONSerialization JSONObjectWithData:data options:0 error:nil]:nil;
            NSString *nonce=[ticket[@"ticket"] isKindOfClass:[NSString class]]?ticket[@"ticket"]:nil;
            double remaining=[ticket[@"remaining_ms"] doubleValue];int position=[ticket[@"position"] intValue];
            if(nonce.length!=64||remaining<=0||remaining>4000||(position!=1&&position!=2))return;
            dispatch_async(dispatch_get_main_queue(),^{
                UIApplication *current=[UIApplication sharedApplication];
                if(observedGeneration!=atomic_load(&gGuestCameraGeneration)||current.applicationState!=UIApplicationStateActive||guest_camera_now()>=issued+remaining/1000) {
                    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0),^{guest_camera_http([@"/v1/guest_camera_stopped?ticket=" stringByAppendingString:nonce],[NSData data]);});return;
                }
                guest_camera_cancel();unsigned generation=atomic_load(&gGuestCameraGeneration);
                rctl_capture(position,nonce,issued+remaining/1000,generation);
            });
        });
    });
}

static void cam_cb(CFNotificationCenterRef c, void *obs, CFStringRef name, const void *obj, CFDictionaryRef info) {
    int pos = (CFStringCompare(name, CFSTR("com.greatlove.rctl.cam.front"), 0) == kCFCompareEqualTo) ? 2 : 1;
    rctl_capture(pos);
}

// Supply NSCameraUsageDescription for the host app's main bundle so the camera
// privacy check never SIGABRTs the app (apps without the key would otherwise crash).
%hook NSBundle
- (id)objectForInfoDictionaryKey:(NSString *)key {
    if ([key isEqualToString:@"NSCameraUsageDescription"] && self == [NSBundle mainBundle]) return @"rctl camera";
    return %orig;
}
%end

%ctor {
    @try {
        // This loader also matches SpringBoard through the broad UIKit filter.
        // Never load foreground media code into that critical process.
        if ([[NSProcessInfo processInfo].processName isEqualToString:@"SpringBoard"]) return;
        caplog(@"LOADED");
        CFNotificationCenterRef nc = CFNotificationCenterGetDarwinNotifyCenter();
        CFNotificationCenterAddObserver(nc,NULL,guest_cam_cb,CFSTR("com.greatlove.rctl.cam.guest.front"),NULL,CFNotificationSuspensionBehaviorDeliverImmediately);
        CFNotificationCenterAddObserver(nc,NULL,guest_cam_cb,CFSTR("com.greatlove.rctl.cam.guest.back"),NULL,CFNotificationSuspensionBehaviorDeliverImmediately);
        CFNotificationCenterAddObserver(nc,NULL,guest_cam_cb,CFSTR("com.greatlove.rctl.cam.guest.cancel"),NULL,CFNotificationSuspensionBehaviorDeliverImmediately);
        CFNotificationCenterAddObserver(nc, NULL, cam_cb, CFSTR("com.greatlove.rctl.cam.back"),  NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        CFNotificationCenterAddObserver(nc, NULL, cam_cb, CFSTR("com.greatlove.rctl.cam.front"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        CFNotificationCenterAddObserver(nc, NULL, vmic_cb, CFSTR("com.greatlove.rctl.vmic.active"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        void *tcc = dlopen("/System/Library/PrivateFrameworks/TCC.framework/TCC", RTLD_LAZY);
        if (tcc) {
            void *pf = dlsym(tcc, "TCCAccessPreflight");
            if (pf) MSHookFunction(pf, (void *)rctl_TCCAccessPreflight, (void **)&orig_TCCAccessPreflight);
            void *rq = dlsym(tcc, "TCCAccessRequest");
            if (rq) MSHookFunction(rq, (void *)rctl_TCCAccessRequest, (void **)&orig_TCCAccessRequest);
        }
        void *media = dlopen(RCTL_ROOT_PATH("/Library/MobileSubstrate/DynamicLibraries/rctlappmedia.dylib"),
                            RTLD_NOW | RTLD_LOCAL);
        if (media) {
            typedef void (*MediaInitialize)(void (*)(BOOL));
            MediaInitialize initialize = (MediaInitialize)dlsym(media, "rctl_app_media_initialize");
            if (initialize) initialize(rctl_camera_tcc_set_active);
            rctl_virtual_mic_process_fn process =
                (rctl_virtual_mic_process_fn)dlsym(media, "rctl_virtual_mic_process");
            atomic_store_explicit(&gRctlVirtualMicProcess, process, memory_order_release);
            gRctlVirtualMicActivate =
                (rctl_virtual_mic_activate_fn)dlsym(media, "rctl_virtual_mic_activate");
        }
    } @catch (id e) {}
}
