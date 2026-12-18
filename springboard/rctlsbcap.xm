// rctlsbcap — the thin SpringBoard agent. Captures + H.264-encodes the screen and
// injects touch/keyboard, but no longer hosts the network server: it streams
// encoded frames to the rctld daemon and receives input/config back over a local
// Unix socket. Keeping transport out of SpringBoard means a network bug can't
// respring the UI. Reconnects automatically if the daemon restarts.

#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonDigest.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <notify.h>
#import <substrate.h>
#import <pthread.h>
#import <string.h>
#import <unistd.h>
#import <dlfcn.h>
#import "stream/CaptureSession.h"
#import "capture/ScreenCapture.h"
#import "input/TouchInjector.h"
#import "input/GameKeyboard.h"
#import "input/GamePointer.h"
#include "input/PointerLease.h"
#include "net/GuestInputState.h"
#include <atomic>
#include "net/RetainedState.h"
#include <mutex>
#include <string>
#include <vector>
#include <mach/mach_time.h>
#import "ipc/Ipc.h"
#import <sys/sysctl.h>

// Edge system gestures (Control Center, Cover Sheet) can't be synthesized into
// the right window via HID, so trigger them directly through SpringBoard's
// presentation controllers. Selectors verified on iOS 14.4 by runtime probe.
// code: 1=Control Center, 2=Cover Sheet / Notification Center. Each toggles.
// (Native screenshots are done client-side instead — SBScreenshotManager's
// save throws an async exception in its flash animation that aborts SpringBoard.)
static void rctl_system_action_now(int code) {
        if (code == 1) {
            id cc = ((id (*)(id, SEL))objc_msgSend)((id)NSClassFromString(@"SBControlCenterController"),
                                                    NSSelectorFromString(@"sharedInstance"));
            if (!cc) return;
            BOOL vis = ((BOOL (*)(id, SEL))objc_msgSend)(cc, NSSelectorFromString(@"isVisible"));
            ((void (*)(id, SEL, BOOL))objc_msgSend)(cc,
                NSSelectorFromString(vis ? @"dismissAnimated:" : @"presentAnimated:"), YES);
        } else if (code == 2) {
            id cs = ((id (*)(id, SEL))objc_msgSend)((id)NSClassFromString(@"SBCoverSheetPresentationManager"),
                                                    NSSelectorFromString(@"sharedInstance"));
            if (!cs) return;
            BOOL vis = ((BOOL (*)(id, SEL))objc_msgSend)(cs, NSSelectorFromString(@"isVisible"));
            ((void (*)(id, SEL, BOOL, BOOL, id))objc_msgSend)(cs,
                NSSelectorFromString(@"setCoverSheetPresented:animated:withCompletion:"), !vis, YES, nil);
        }
}

static void rctl_system_action(int code) {
    dispatch_async(dispatch_get_main_queue(), ^{ rctl_system_action_now(code); });
}

// Display brightness via BackBoardServices. backboardd owns the real backlight;
// it only accepts a brightness change while a brightness *transaction* is open
// (that's why a plain UIScreen.brightness write from SpringBoard is a no-op).
static void *rctl_bbs(void) {
    static void *h = NULL; static dispatch_once_t once;
    dispatch_once(&once, ^{ h = dlopen("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices", RTLD_NOW); });
    return h;
}
static void rctl_set_brightness(double v, bool immediate = false) {
    if (!isfinite(v)) return;
    if (v < 0) v = 0; else if (v > 1) v = 1;
    static void  (*BKSSet)(float, int)        = NULL;
    static void *(*BKSTxn)(CFAllocatorRef)     = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ void *h = rctl_bbs(); if (h) {
        BKSSet = (void (*)(float, int))dlsym(h, "BKSDisplayBrightnessSet");
        BKSTxn = (void *(*)(CFAllocatorRef))dlsym(h, "BKSDisplayBrightnessTransactionCreate"); } });
    void (^apply)(void) = ^{
        if (BKSSet) {
            void *t = BKSTxn ? BKSTxn(kCFAllocatorDefault) : NULL;  // hold a transaction across the set
            BKSSet((float)v, 1);
            if (t) CFRelease(t);
        }
        [UIScreen mainScreen].brightness = v;                       // keep UIKit's view in sync
    };
    if (immediate) apply(); else dispatch_async(dispatch_get_main_queue(), apply);
}
static float rctl_get_brightness(void) {
    static float (*BKSGet)(void) = NULL; static dispatch_once_t once;
    dispatch_once(&once, ^{ void *h = rctl_bbs(); if (h) BKSGet = (float (*)(void))dlsym(h, "BKSDisplayBrightnessGetCurrent"); });
    return BKSGet ? BKSGet() : (float)[UIScreen mainScreen].brightness;
}

// Playback output volume via AVSystemController. The audio capture tap is
// pre-output, so muting the device speaker does not mute browser playback.
static id rctl_av_system_controller(void) {
    static Class cls = Nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dlopen("/System/Library/PrivateFrameworks/Celestial.framework/Celestial", RTLD_NOW);
        dlopen("/System/Library/PrivateFrameworks/MediaExperience.framework/MediaExperience", RTLD_NOW);
        cls = NSClassFromString(@"AVSystemController");
    });
    if (!cls) return nil;
    SEL shared = NSSelectorFromString(@"sharedAVSystemController");
    return [cls respondsToSelector:shared] ? ((id (*)(id, SEL))objc_msgSend)((id)cls, shared) : nil;
}

static float rctl_get_output_volume(void) {
    __block float vol = -1.0f;
    void (^readVolume)(void) = ^{
        id c = rctl_av_system_controller();
        SEL get = NSSelectorFromString(@"getVolume:forCategory:");
        if (c && [c respondsToSelector:get]) {
            float v = 0;
            BOOL ok = ((BOOL (*)(id, SEL, float *, id))objc_msgSend)(c, get, &v, @"Audio/Video");
            if (ok) vol = v;
        }
    };
    if ([NSThread isMainThread]) readVolume();
    else dispatch_sync(dispatch_get_main_queue(), readVolume);
    return vol;
}

static bool rctl_set_output_volume(double v) {
    if (!isfinite(v)) return false;
    if (v < 0) v = 0; else if (v > 1) v = 1;
    __block bool ok = false;
    void (^setVolume)(void) = ^{
        id c = rctl_av_system_controller();
        SEL set = NSSelectorFromString(@"setVolumeTo:forCategory:");
        if (c && [c respondsToSelector:set]) {
            ok = ((BOOL (*)(id, SEL, float, id))objc_msgSend)(c, set, (float)v, @"Audio/Video");
        }
    };
    if ([NSThread isMainThread]) setVolume();
    else dispatch_sync(dispatch_get_main_queue(), setVolume);
    if (ok) return true;

    // Fallback: consumer volume keys. Less precise, but keeps the control usable
    // if AVSystemController is unavailable on a build.
    int usage = v <= 0.01 ? 0xEA : 0xE9;
    int count = v <= 0.01 ? 18 : 8;
    for (int i = 0; i < count; i++) {
        rctl_input_key(12, usage, 1);
        rctl_input_key(12, usage, 0);
        usleep(25000);
    }
    return false;
}

// Coalesced serial volume worker: preserves slider order (last request always
// wins) and avoids piling up concurrent GCD threads inside SpringBoard.
static std::atomic<int> gPendingVolumeMilli{-1};
static std::atomic<bool> gVolumeWorkerRunning{false};
static dispatch_queue_t rctl_volume_queue(void) {
    static dispatch_queue_t q = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("com.rctl.volume", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}

static void rctl_schedule_output_volume(double v) {
    if (!isfinite(v)) return;
    if (v < 0.0) v = 0.0; else if (v > 1.0) v = 1.0;
    int milli = (int)llround(v * 1000.0);
    gPendingVolumeMilli.store(milli, std::memory_order_release);
    std::atomic_thread_fence(std::memory_order_seq_cst);
    if (!gVolumeWorkerRunning.exchange(true, std::memory_order_acq_rel)) {
        dispatch_async(rctl_volume_queue(), ^{
            for (;;) {
                int target = gPendingVolumeMilli.exchange(-1, std::memory_order_acq_rel);
                if (target >= 0) {
                    rctl_set_output_volume((double)target / 1000.0);
                    continue;
                }
                gVolumeWorkerRunning.store(false, std::memory_order_release);
                std::atomic_thread_fence(std::memory_order_seq_cst);
                if (gPendingVolumeMilli.load(std::memory_order_acquire) >= 0 &&
                    !gVolumeWorkerRunning.exchange(true, std::memory_order_acq_rel)) {
                    continue;
                }
                break;
            }
        });
    }
}

// Launch an app by bundle id via SpringBoardServices. Call OFF the main thread
// (it's a synchronous client request to SpringBoard; on the main thread it
// self-deadlocks until a long timeout).
static void rctl_launch_app(NSString *bid) {
    if (!bid) return;
    static int (*SBSLaunch)(CFStringRef, Boolean) = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices", RTLD_NOW);
        SBSLaunch = (int (*)(CFStringRef, Boolean))dlsym(h ? h : RTLD_DEFAULT, "SBSLaunchApplicationWithIdentifier");
    });
    if (SBSLaunch) SBSLaunch((__bridge CFStringRef)bid, false);
}

// System alert (CFUserNotification) — shows over any app. Blocks a background
// thread until the user taps OK (so the notification ref stays alive).
typedef struct __CFUserNotification *CFUserNotificationRef;
extern CFUserNotificationRef CFUserNotificationCreate(CFAllocatorRef, CFTimeInterval, CFOptionFlags, SInt32 *, CFDictionaryRef);
extern SInt32 CFUserNotificationReceiveResponse(CFUserNotificationRef, CFTimeInterval, CFOptionFlags *);
static int current_orientation(void);              // defined below; for upright overlays

static NSString *rctl_orientation_action(uint8_t target) {
    @try {
        Class cls = NSClassFromString(@"SBOrientationLockManager");
        SEL shared = NSSelectorFromString(@"sharedInstance");
        id manager = [cls respondsToSelector:shared] ? ((id (*)(id, SEL))objc_msgSend)(cls, shared) : nil;
        SEL lock = NSSelectorFromString(@"lock:");
        SEL unlock = NSSelectorFromString(@"unlock");
        SEL locked = NSSelectorFromString(@"isUserLocked");
        if (![manager respondsToSelector:lock] || ![manager respondsToSelector:unlock] || ![manager respondsToSelector:locked])
            return @"{\"error\":\"orientation_control_unavailable\"}";
        if (target == 0) ((void (*)(id, SEL))objc_msgSend)(manager, unlock);
        else if (target >= 1 && target <= 4) ((void (*)(id, SEL, NSInteger))objc_msgSend)(manager, lock, target);
        else if (target != 255) return @"{\"error\":\"invalid_orientation\"}";
        BOOL isLocked = ((BOOL (*)(id, SEL))objc_msgSend)(manager, locked);
        return [NSString stringWithFormat:@"{\"ok\":true,\"supported\":true,\"locked\":%@,\"orientation\":%d}",
                isLocked ? @"true" : @"false", current_orientation()];
    } @catch (NSException *exception) {
        return @"{\"error\":\"orientation_control_failed\"}";
    }
}

static void rctl_show_alert(NSString *title, NSString *message) {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSDictionary *d = @{ @"AlertHeader": title ?: @"",
                             @"AlertMessage": message ?: @"",
                             @"DefaultButtonTitle": @"OK" };
        SInt32 err = 0;
        CFUserNotificationRef n = CFUserNotificationCreate(NULL, 0, 0, &err, (__bridge CFDictionaryRef)d);
        if (n && !err) { CFOptionFlags resp; CFUserNotificationReceiveResponse(n, 0, &resp); }
        if (n) CFRelease(n);
    });
}

// Toast: a small pill that floats over everything for a moment.
static void rctl_show_toast(NSString *text, double seconds) {
    if (!text.length) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        CGRect fb = [UIScreen mainScreen].fixedCoordinateSpace.bounds;
        int o = current_orientation();
        if (o < 1 || o > 4) o = 1;
        BOOL land = (o == 3 || o == 4);
        CGFloat uiW = land ? fb.size.height : fb.size.width;
        CGFloat uiH = land ? fb.size.width  : fb.size.height;

        UIFont *font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
        CGSize ts = [text sizeWithAttributes:@{NSFontAttributeName: font}];
        CGFloat h = ts.height + 22, w = MIN(ts.width + 44, uiW - 40);

        UIWindow *win = [[UIWindow alloc] initWithFrame:fb];
        win.windowLevel = UIWindowLevelAlert + 1;
        win.backgroundColor = [UIColor clearColor];
        win.userInteractionEnabled = NO;

        UIView *plane = [[UIView alloc] initWithFrame:CGRectMake(0, 0, uiW, uiH)];
        plane.userInteractionEnabled = NO;
        CGFloat ang = (o == 2) ? M_PI : (o == 3) ? M_PI_2 : (o == 4) ? -M_PI_2 : 0;
        plane.transform = CGAffineTransformMakeRotation(ang);
        plane.center = CGPointMake(fb.size.width / 2, fb.size.height / 2);

        UIView *pill = [[UIView alloc] initWithFrame:CGRectMake((uiW - w) / 2, 58, w, h)];
        pill.backgroundColor = [UIColor colorWithWhite:0 alpha:0.82];
        pill.layer.cornerRadius = h / 2;
        pill.clipsToBounds = YES;

        UILabel *lbl = [[UILabel alloc] initWithFrame:CGRectInset(pill.bounds, 18, 0)];
        lbl.text = text; lbl.font = font; lbl.textColor = [UIColor whiteColor];
        lbl.textAlignment = NSTextAlignmentCenter;
        lbl.lineBreakMode = NSLineBreakByTruncatingTail;
        [pill addSubview:lbl];
        [plane addSubview:pill];
        [win addSubview:plane];
        win.hidden = NO;
        double dur = (isfinite(seconds) && seconds > 0) ? (seconds > 30.0 ? 30.0 : seconds) : 2.0;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(dur * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ win.hidden = YES; });
    });
}

// ---- Fun FX / pranks: speak aloud, play a sound, strobe, fullscreen banner ----
static void send_reply(uint32_t reqid, NSString *result, uint64_t expectedGeneration = 0);   // defined below; used by the QUERY handler
// We drive AVSpeechSynthesizer/AVAudioSession via the Objective-C runtime and
// declare AudioServicesPlaySystemSound by prototype, to AVOID importing the
// AVFoundation umbrella header — it drags in camera/simd headers that fail to
// build as a module in a .xm. The frameworks are still linked (see Makefile).
extern "C" void AudioServicesPlaySystemSound(uint32_t inSystemSoundID);

static id gSynth = nil;                             // AVSpeechSynthesizer, retained
// Make the iPad SPEAK text aloud. pitch 0.5..2.0 (low = creepy), rate 0..1;
// <=0 keeps the default. Forces the playback audio session so it's audible.
static void rctl_fx_say(NSString *text, float pitch, float rate) {
    if (!text.length) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        id sess = ((id (*)(id, SEL))objc_msgSend)((id)NSClassFromString(@"AVAudioSession"),
                                                  NSSelectorFromString(@"sharedInstance"));
        if (sess) {
            ((BOOL (*)(id, SEL, id, id *))objc_msgSend)(sess, NSSelectorFromString(@"setCategory:error:"),
                                                        @"AVAudioSessionCategoryPlayback", NULL);
            ((BOOL (*)(id, SEL, BOOL, id *))objc_msgSend)(sess, NSSelectorFromString(@"setActive:error:"), YES, NULL);
        }
        if (!gSynth) {
            id a = ((id (*)(id, SEL))objc_msgSend)((id)NSClassFromString(@"AVSpeechSynthesizer"), NSSelectorFromString(@"alloc"));
            gSynth = ((id (*)(id, SEL))objc_msgSend)(a, NSSelectorFromString(@"init"));
        }
        id u = ((id (*)(id, SEL, id))objc_msgSend)((id)NSClassFromString(@"AVSpeechUtterance"),
                                                   NSSelectorFromString(@"speechUtteranceWithString:"), text);
        if (!gSynth || !u) return;
        if (isfinite(pitch) && pitch > 0) ((void (*)(id, SEL, float))objc_msgSend)(u, NSSelectorFromString(@"setPitchMultiplier:"),
                                                                pitch < 0.5f ? 0.5f : (pitch > 2.0f ? 2.0f : pitch));
        if (isfinite(rate) && rate > 0) ((void (*)(id, SEL, float))objc_msgSend)(u, NSSelectorFromString(@"setRate:"),
                                                                rate > 1.0f ? 1.0f : rate);
        ((void (*)(id, SEL, id))objc_msgSend)(gSynth, NSSelectorFromString(@"speakUtterance:"), u);
    });
}

// Play a system sound by id (e.g. 1007 SMS, 1005 mail, 1304/1023 alerts).
static void rctl_fx_sound(uint32_t sid) {
    AudioServicesPlaySystemSound(sid);
}

// Strobe a fullscreen colored window `times` times (~0.12s per half-cycle).
static void rctl_fx_flash(int times, uint8_t r, uint8_t g, uint8_t b) {
    if (times < 1) times = 1; if (times > 30) times = 30;
    dispatch_async(dispatch_get_main_queue(), ^{
        // fixedCoordinateSpace.bounds = the native panel — covers the whole screen
        // in every orientation (a SpringBoard window doesn't rotate with the UI).
        UIWindow *w = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].fixedCoordinateSpace.bounds];
        w.windowLevel = UIWindowLevelAlert + 100;
        w.userInteractionEnabled = NO;
        w.backgroundColor = [UIColor colorWithRed:r/255.0 green:g/255.0 blue:b/255.0 alpha:1];
        w.hidden = NO;
        int steps = times * 2;                       // on/off toggles; last hides+releases
        for (int i = 1; i <= steps; i++) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * 0.12 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{                   // captures w -> kept alive
                w.hidden = (i == steps) ? YES : !w.hidden;
            });
        }
    });
}

// Cover the whole screen with big text for `secs` seconds. The window fills the
// native panel; the label is sized to the UI-oriented area and rotated so the
// text reads upright to whoever is physically looking at the iPad.
static void rctl_fx_banner(NSString *text, float secs) {
    if (!text.length) return;
    if (!isfinite(secs) || secs <= 0) secs = 3;
    else if (secs > 60) secs = 60;
    dispatch_async(dispatch_get_main_queue(), ^{
        CGRect fb = [UIScreen mainScreen].fixedCoordinateSpace.bounds;   // native, full panel
        int o = current_orientation();
        BOOL land = (o == 3 || o == 4);
        UIWindow *w = [[UIWindow alloc] initWithFrame:fb];
        w.windowLevel = UIWindowLevelAlert + 100;
        w.userInteractionEnabled = NO;
        w.backgroundColor = [UIColor colorWithWhite:0 alpha:0.92];
        CGFloat uw = land ? fb.size.height : fb.size.width;             // UI-oriented size
        CGFloat uh = land ? fb.size.width  : fb.size.height;
        UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, uw - 56, uh - 56)];
        l.text = text; l.numberOfLines = 0; l.textAlignment = NSTextAlignmentCenter;
        l.textColor = [UIColor whiteColor];
        l.font = [UIFont boldSystemFontOfSize:56];
        l.adjustsFontSizeToFitWidth = YES; l.minimumScaleFactor = 0.25;
        CGFloat ang = (o == 2) ? M_PI : (o == 3) ? M_PI_2 : (o == 4) ? -M_PI_2 : 0;
        l.transform = CGAffineTransformMakeRotation(ang);
        l.center = CGPointMake(fb.size.width / 2, fb.size.height / 2);  // center on screen
        [w addSubview:l];
        w.hidden = NO;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(secs * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ w.hidden = YES; });
    });
}

// Keep the device awake and unlocked for remote use: reset SpringBoard's idle
// timer (which drives auto-dim and auto-lock) and undim the display.
static void rctl_keep_awake(void) {
    rctl_capture_set_keep_awake(true);
    rctl_capture_undim();
}

static rctl_session     *gSession = NULL;
static dispatch_source_t gOrientTimer = NULL;
static dispatch_source_t gAwakeTimer = NULL;
static id                gOrientObserver = nil;   // FBSOrientationObserver
static uint64_t         gIpcGeneration = 0;
static std::atomic<uint64_t> gIpcGenAtomic{0};
static std::atomic<bool> gIpcConnected{false};
static rctl_ipc         *gIpc = NULL;             // connection to rctld
static pthread_mutex_t   gIpcLock = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t   gVideoBufLock = PTHREAD_MUTEX_INITIALIZER;
static uint8_t          *gVideoBuf = NULL;
static size_t            gVideoBufCap = 0;
static const size_t      kVideoBufMaxRetained = 2U * 1024U * 1024U;
static bool              gCaptureActive = false;  // screen encoder state
static bool              gKeepAwake = false;      // independent display/lock state
static int               gFps = 30;               // current encode settings (for (re)start)
static double            gScale = 1.0;
static int               gBitrate = 20000000;
static void rctl_set_media_state(bool capture, bool awake); // defined below; used by ipc_manager

static void free_video_send_buf(void) {
    pthread_mutex_lock(&gVideoBufLock);
    free(gVideoBuf);
    gVideoBuf = NULL;
    gVideoBufCap = 0;
    pthread_mutex_unlock(&gVideoBufLock);
}

static void put_be64(uint8_t *p, uint64_t v) {
    p[0] = (v >> 56) & 0xff; p[1] = (v >> 48) & 0xff;
    p[2] = (v >> 40) & 0xff; p[3] = (v >> 32) & 0xff;
    p[4] = (v >> 24) & 0xff; p[5] = (v >> 16) & 0xff;
    p[6] = (v >> 8) & 0xff;  p[7] = v & 0xff;
}

// Encoded frames go to the daemon (dropped if it isn't connected yet).
// Payload: [1B keyframe][8B BE pts_us][Annex-B access unit].
static void net_sink(const uint8_t *data, size_t len, bool keyframe, int64_t pts_us, void *ctx) {
    (void)ctx;
    if (len > UINT32_MAX - 9 || !gIpcConnected.load(std::memory_order_acquire)) return;
    uint32_t blen = (uint32_t)len + 9;
    pthread_mutex_lock(&gVideoBufLock);
    if (gVideoBufCap < blen) {
        size_t next = gVideoBufCap ? gVideoBufCap : 65536;
        while (next < blen) {
            if (next > SIZE_MAX / 2) { next = blen; break; }
            next *= 2;
        }
        uint8_t *resized = (uint8_t *)realloc(gVideoBuf, next);
        if (!resized) {
            pthread_mutex_unlock(&gVideoBufLock);
            return;
        }
        gVideoBuf = resized;
        gVideoBufCap = next;
    }
    gVideoBuf[0] = keyframe ? 1 : 0;
    put_be64(gVideoBuf + 1, pts_us < 0 ? 0 : (uint64_t)pts_us);
    memcpy(gVideoBuf + 9, data, len);
    pthread_mutex_lock(&gIpcLock);
    if (gIpc) (void)rctl_ipc_send(gIpc, RCTL_MSG_VIDEO, gVideoBuf, blen);
    pthread_mutex_unlock(&gIpcLock);
    if (gVideoBufCap > kVideoBufMaxRetained) {
        free(gVideoBuf);
        gVideoBuf = NULL;
        gVideoBufCap = 0;
    }
    pthread_mutex_unlock(&gVideoBufLock);
}

static void send_orient(int o) {
    if (!gIpcConnected.load(std::memory_order_acquire)) return;
    uint8_t b = (uint8_t)o;
    pthread_mutex_lock(&gIpcLock);
    if (gIpc) (void)rctl_ipc_send(gIpc, RCTL_MSG_ORIENT, &b, 1);
    pthread_mutex_unlock(&gIpcLock);
}

// Reply to a daemon query: [4B BE reqid][UTF-8 payload].
static void send_reply(uint32_t reqid, NSString *result, uint64_t expectedGeneration) {
    if (!gIpcConnected.load(std::memory_order_acquire)) return;
    NSString *str = result ?: @"";
    // Fast stack path avoids NSData + malloc/free for all small control replies
    // (including 125 Hz game pointer and keyboard responses).
    uint8_t stackBuf[4100];
    NSUInteger used = 0;
    NSRange remaining = NSMakeRange(0, 0);
    bool fitStack = (str.length == 0) ||
        (str.length <= 4096 &&
         [str getBytes:stackBuf + 4 maxLength:4096 usedLength:&used
              encoding:NSUTF8StringEncoding options:0
                 range:NSMakeRange(0, str.length) remainingRange:&remaining] &&
         remaining.length == 0);
    if (fitStack) {
        stackBuf[0] = reqid >> 24; stackBuf[1] = reqid >> 16; stackBuf[2] = reqid >> 8; stackBuf[3] = (uint8_t)reqid;
        pthread_mutex_lock(&gIpcLock);
        if (gIpc && (!expectedGeneration || expectedGeneration == gIpcGeneration))
            (void)rctl_ipc_send(gIpc, RCTL_MSG_REPLY, stackBuf, (uint32_t)(4 + used));
        pthread_mutex_unlock(&gIpcLock);
        return;
    }
    NSData *d = [str dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    if (d.length > UINT32_MAX - 4) return;
    uint32_t blen = 4 + (uint32_t)d.length;
    uint8_t *buf = (uint8_t *)malloc(blen);
    // SpringBoard runs under tight jetsam limits; a failed reply allocation
    // must be dropped, not dereferenced — a crash here resprings the system.
    if (!buf) return;
    buf[0] = reqid >> 24; buf[1] = reqid >> 16; buf[2] = reqid >> 8; buf[3] = (uint8_t)reqid;
    memcpy(buf + 4, d.bytes, d.length);
    pthread_mutex_lock(&gIpcLock);
    if (gIpc && (!expectedGeneration || expectedGeneration == gIpcGeneration))
        (void)rctl_ipc_send(gIpc, RCTL_MSG_REPLY, buf, blen);
    pthread_mutex_unlock(&gIpcLock);
    free(buf);
}

static void rctl_set_clipboard(NSString *text) {
    dispatch_async(dispatch_get_main_queue(), ^{ [UIPasteboard generalPasteboard].string = text ?: @""; });
}

static NSString *rctl_get_clipboard(void) {  // call on the main thread
    return [UIPasteboard generalPasteboard].string ?: @"";
}

static NSString *rctl_media_delete_result(BOOL ok, NSString *error) {
    NSDictionary *value = ok ? @{@"ok": @YES} : @{@"ok": @NO, @"error": error ?: @"photo_library_failed"};
    NSData *data = [NSJSONSerialization dataWithJSONObject:value options:0 error:nil];
    return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"{\"ok\":false,\"error\":\"json_failed\"}";
}

// PhotoKit owns all database, iCloud, album, and paired-resource bookkeeping.
// Never unlink DCIM resources or modify Photos.sqlite directly. SpringBoard is
// the system Photos client; rctld only passes a UUID already resolved from the
// current visible ZASSET index after a one-time browser confirmation token.
static NSString *rctl_delete_media_asset(NSString *uuid) {
    if (uuid.length < 8 || uuid.length > 128)
        return rctl_media_delete_result(NO, @"invalid_asset_identifier");
    for (NSUInteger i = 0; i < uuid.length; ++i) {
        unichar c = [uuid characterAtIndex:i];
        if (!((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-'))
            return rctl_media_delete_result(NO, @"invalid_asset_identifier");
    }
    @try {
        dlopen("/System/Library/Frameworks/Photos.framework/Photos", RTLD_LAZY);
        Class Asset = NSClassFromString(@"PHAsset");
        Class Library = NSClassFromString(@"PHPhotoLibrary");
        Class Change = NSClassFromString(@"PHAssetChangeRequest");
        if (!Asset || !Library || !Change)
            return rctl_media_delete_result(NO, @"photo_library_unavailable");
        SEL fetchSelector = NSSelectorFromString(@"fetchAssetsWithLocalIdentifiers:options:");
        NSString *localIdentifier = [uuid stringByAppendingString:@"/L0/001"];
        id assets = ((id (*)(id, SEL, id, id))objc_msgSend)((id)Asset, fetchSelector,
                                                            @[localIdentifier], nil);
        if (((NSUInteger (*)(id, SEL))objc_msgSend)(assets, NSSelectorFromString(@"count")) == 0) {
            assets = ((id (*)(id, SEL, id, id))objc_msgSend)((id)Asset, fetchSelector, @[uuid], nil);
        }
        if (((NSUInteger (*)(id, SEL))objc_msgSend)(assets, NSSelectorFromString(@"count")) != 1)
            return rctl_media_delete_result(NO, @"asset_not_found");
        id asset = ((id (*)(id, SEL))objc_msgSend)(assets, NSSelectorFromString(@"firstObject"));
        if (!((BOOL (*)(id, SEL, NSInteger))objc_msgSend)(asset,
              NSSelectorFromString(@"canPerformEditOperation:"), 1))
            return rctl_media_delete_result(NO, @"asset_not_deletable");
        NSError *error = nil;
        id library = ((id (*)(id, SEL))objc_msgSend)((id)Library,
                                                     NSSelectorFromString(@"sharedPhotoLibrary"));
        dispatch_block_t changes = ^{
            ((void (*)(id, SEL, id))objc_msgSend)((id)Change,
                                                  NSSelectorFromString(@"deleteAssets:"), @[asset]);
        };
        BOOL deleted = ((BOOL (*)(id, SEL, id, NSError **))objc_msgSend)(library,
            NSSelectorFromString(@"performChangesAndWait:error:"), changes, &error);
        return rctl_media_delete_result(deleted, deleted ? nil : @"photo_library_rejected");
    } @catch (NSException *exception) {
        (void)exception;
        return rctl_media_delete_result(NO, @"photo_library_exception");
    }
}

// MobileGestalt for identity fields (UDID, serial, IMEI, model id, CPU arch).
// Private, but SpringBoard has the access and this is the user's own jailbroken
// device. Returns nil for missing/non-string keys (e.g. no IMEI on a Wi-Fi iPad).
static NSString *rctl_mg(const char *key) {
    static CFTypeRef (*MGCopyAnswer)(CFStringRef) = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = dlopen("/usr/lib/libMobileGestalt.dylib", RTLD_NOW);
        if (h) MGCopyAnswer = (CFTypeRef (*)(CFStringRef))dlsym(h, "MGCopyAnswer");
    });
    if (!MGCopyAnswer) return nil;
    CFStringRef k = CFStringCreateWithCString(NULL, key, kCFStringEncodingUTF8);
    if (!k) return nil;
    CFTypeRef v = MGCopyAnswer(k);
    CFRelease(k);
    NSString *s = nil;
    if (v) {
        if (CFGetTypeID(v) == CFStringGetTypeID()) s = [(__bridge NSString *)v copy];
        CFRelease(v);
    }
    return s.length ? s : nil;
}

static NSString *rctl_sysctl_str(const char *name) {
    size_t len = 0;
    if (sysctlbyname(name, NULL, &len, NULL, 0) != 0 || len == 0) return nil;
    char *buf = (char *)calloc(len + 1, 1);
    if (!buf) return nil;
    NSString *s = nil;
    if (sysctlbyname(name, buf, &len, NULL, 0) == 0) {
        buf[len] = '\0';
        s = [NSString stringWithUTF8String:buf];
    }
    free(buf);
    return s;
}

static NSString *rctl_device_info(void) {  // call on the main thread
    UIDevice *d = [UIDevice currentDevice];
    d.batteryMonitoringEnabled = YES;
    NSMutableDictionary *o = [NSMutableDictionary dictionary];

    o[@"name"]  = d.name ?: @"";
    o[@"model"] = d.model ?: @"";
    NSString *modelId = rctl_mg("ProductType") ?: rctl_sysctl_str("hw.machine");
    if (modelId) o[@"model_id"] = modelId;
    o[@"ios"] = d.systemVersion ?: @"";
    NSString *build = rctl_sysctl_str("kern.osversion");
    if (build) o[@"build"] = build;

    int pct = (int)(d.batteryLevel * 100 + 0.5);
    o[@"battery"] = pct >= 0 ? [NSString stringWithFormat:@"%d%%", pct] : @"?";
    const char *bs = "";
    switch (d.batteryState) {
        case UIDeviceBatteryStateCharging: bs = "charging"; break;
        case UIDeviceBatteryStateFull:     bs = "full"; break;
        case UIDeviceBatteryStateUnplugged: bs = "on battery"; break;
        default: break;
    }
    if (bs[0]) o[@"battery_state"] = [NSString stringWithUTF8String:bs];
    o[@"brightness"] = @((double)rctl_get_brightness());

    NSString *arch = rctl_mg("CPUArchitecture");
    int ncpu = 0; size_t ns = sizeof ncpu;
    sysctlbyname("hw.ncpu", &ncpu, &ns, NULL, 0);
    NSMutableArray *cpu = [NSMutableArray array];
    if (arch) [cpu addObject:arch];
    if (ncpu > 0) [cpu addObject:[NSString stringWithFormat:@"%d cores", ncpu]];
    if (cpu.count) o[@"cpu"] = [cpu componentsJoinedByString:@" \u00b7 "];

    unsigned long long mem = [NSProcessInfo processInfo].physicalMemory;
    if (mem) o[@"memory"] = [NSString stringWithFormat:@"%.0f GB", mem / 1073741824.0];
    NSDictionary *fs = [[NSFileManager defaultManager] attributesOfFileSystemForPath:@"/var" error:nil];
    if (fs) {
        double total = [fs[NSFileSystemSize] doubleValue] / 1e9;
        double freeb = [fs[NSFileSystemFreeSize] doubleValue] / 1e9;
        if (total > 0) o[@"storage"] = [NSString stringWithFormat:@"%.0f GB free of %.0f GB", freeb, total];
    }

    double up = [NSProcessInfo processInfo].systemUptime;
    if (up > 0) {
        int days = (int)(up / 86400), hrs = ((int)(up / 3600)) % 24, mins = ((int)(up / 60)) % 60;
        o[@"uptime"] = days > 0 ? [NSString stringWithFormat:@"%dd %dh", days, hrs]
                     : hrs > 0  ? [NSString stringWithFormat:@"%dh %dm", hrs, mins]
                                : [NSString stringWithFormat:@"%dm", mins];
    }

    NSString *udid = rctl_mg("UniqueDeviceID");                         if (udid)   o[@"udid"]   = udid;
    NSString *serial = rctl_mg("SerialNumber");                        if (serial) o[@"serial"] = serial;
    NSString *imei = rctl_mg("InternationalMobileEquipmentIdentity");  if (imei)   o[@"imei"]   = imei;

    NSData *jd = [NSJSONSerialization dataWithJSONObject:o options:0 error:nil];
    NSString *s = jd ? [[NSString alloc] initWithData:jd encoding:NSUTF8StringEncoding] : nil;
    return s ?: @"{}";
}

static NSString *rctl_audio_output_info(void) {
    float vol = rctl_get_output_volume();
    return [NSString stringWithFormat:@"{\"volume\":%.3f}", vol < 0 ? 0.0 : vol];
}

// Open a URL via SpringBoardServices (and unlock). Off the main thread — it's a
// client->SpringBoard call that would self-deadlock on the main thread.
// Installed apps as a JSON array [{id,name}], sorted by name. Main thread.
static NSString *rctl_app_list(void) {
    id ws = ((id (*)(id, SEL))objc_msgSend)((id)NSClassFromString(@"LSApplicationWorkspace"),
                                            NSSelectorFromString(@"defaultWorkspace"));
    NSArray *apps = ws ? ((NSArray *(*)(id, SEL))objc_msgSend)(ws, NSSelectorFromString(@"allApplications")) : nil;
    NSMutableArray *out = [NSMutableArray array];
    for (id app in apps) {
        NSString *bid  = ((NSString *(*)(id, SEL))objc_msgSend)(app, NSSelectorFromString(@"bundleIdentifier"));
        NSString *name = ((NSString *(*)(id, SEL))objc_msgSend)(app, NSSelectorFromString(@"localizedName"));
        if (bid.length && name.length) [out addObject:@{@"id": bid, @"name": name}];
    }
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"name"] caseInsensitiveCompare:b[@"name"]]; }];
    NSData *jd = [NSJSONSerialization dataWithJSONObject:out options:0 error:nil];
    return jd ? [[NSString alloc] initWithData:jd encoding:NSUTF8StringEncoding] : @"[]";
}

static void rctl_open_url(NSString *urlStr) {
    if (!urlStr.length) return;
    static void (*SBSOpenURL)(CFURLRef, Boolean) = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices", RTLD_NOW);
        SBSOpenURL = (void (*)(CFURLRef, Boolean))dlsym(h ? h : RTLD_DEFAULT, "SBSOpenSensitiveURLAndUnlock");
    });
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        CFURLRef url = CFURLCreateWithString(NULL, (__bridge CFStringRef)urlStr, NULL);
        if (url && SBSOpenURL) SBSOpenURL(url, true);
        if (url) CFRelease(url);
    });
}

// Restart the capture/encode session with new settings (from the daemon's /config).
// Remember the settings for the next (re)start; only churn the encoder if a
// viewer is actually connected (otherwise we're idle and start with these later).
static void reconfigure(int fps, double scale, int bitrate) {
    dispatch_async(dispatch_get_main_queue(), ^{
        gFps = fps; gScale = scale; gBitrate = bitrate;
        if (gCaptureActive) {
            if (gSession) { rctl_session_stop(gSession); gSession = NULL; }
            gSession = rctl_session_start(fps, bitrate, scale, net_sink, NULL);
            NSLog(@"[rctl-sbcap] reconfigured fps=%d scale=%.2f br=%d", fps, scale, bitrate);
        }
    });
}

// Connect to rctld, pump its commands, reconnect if it drops/restarts.
static void *ipc_manager(void *unused) {
    for (;;) {
        rctl_ipc *peer = rctl_ipc_connect(RCTL_IPC_SOCK_PATH);
        if (!peer) { usleep(500000); continue; }      // daemon not up yet
        NSLog(@"[rctl-sbcap] connected to rctld");
        pthread_mutex_lock(&gIpcLock);
        gIpc = peer;
        const uint64_t guestGeneration = ++gIpcGeneration;
        gIpcGenAtomic.store(guestGeneration, std::memory_order_release);
        gIpcConnected.store(true, std::memory_order_release);
        pthread_mutex_unlock(&gIpcLock);

        // IPC ownership survives daemon failure. Retirement marks queued events
        // invalid before its main-queue release; the query reply is a real fence.
        struct GuestState {
            std::string owner;
            NSString *pointerOwner = nil;
            double savedOutput = -1, setOutput = -1;
            std::atomic<bool> retired{false};
            std::atomic<double> deadline{0};
            std::atomic<unsigned> pending{0};
            rctl::GuestInputState input; // touched only on the main queue
        };
        struct GuestRegistry { std::mutex mutex; std::map<std::string, rctl::RetainedState<GuestState>> states; std::map<std::string, rctl::RetainedState<GuestState>> retiring; std::map<std::string, double> cancelled; };
        auto guests = rctl::RetainedState<GuestRegistry>::create();
        auto releaseGuest = [](const rctl::RetainedState<GuestState> &state) {
            if(state->savedOutput >= 0 && std::fabs(rctl_get_output_volume() - state->setOutput) < 0.03) {
                id controller=rctl_av_system_controller();SEL set=NSSelectorFromString(@"setVolumeTo:forCategory:");
                if(controller&&[controller respondsToSelector:set])((BOOL(*)(id,SEL,float,id))objc_msgSend)(controller,set,(float)state->savedOutput,@"Audio/Video");
            }
            state->savedOutput = -1;
            if(state->pointerOwner) {
                NSData *release=[NSJSONSerialization dataWithJSONObject:@{@"action":@"release",@"owner":state->pointerOwner} options:0 error:nil];
                rctl_game_pointer_request(release);state->pointerOwner=nil;
            }
            state->input.release([](int p, int f, double x, double y) { rctl_input_touch_now(f, x, y, p); },
                                 [](int p, int u, int d) { rctl_input_key_now(p, u, d); });
        };
        auto guestNow = []() {
            static const mach_timebase_info_data_t base = [] { mach_timebase_info_data_t b; mach_timebase_info(&b); return b; }();
            return (double)mach_continuous_time() * base.numer / base.denom / 1e9;
        };
        auto retireGuest = [guests, guestNow](const std::string &owner) {
            std::vector<rctl::RetainedState<GuestState>> closing;
            std::lock_guard<std::mutex> lock(guests->mutex);
            if(!owner.empty() && owner != "_guest_preflight")guests->cancelled[owner]=guestNow()+20.1;
            for (auto it = guests->states.begin(); it != guests->states.end();) {
                if (owner.empty() || owner == it->first) {
                    it->second->retired.store(true);
                    closing.push_back(it->second); guests->retiring[it->first] = it->second;
                    it = guests->states.erase(it);
                } else ++it;
            }
            for (auto &entry : guests->retiring) if ((owner.empty() || owner == entry.first) && std::find(closing.begin(), closing.end(), entry.second) == closing.end()) closing.push_back(entry.second);
            return closing;
        };
        dispatch_source_t guestTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(guestTimer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), NSEC_PER_SEC, NSEC_PER_SEC / 10);
        dispatch_source_set_event_handler(guestTimer, ^{
            std::vector<rctl::RetainedState<GuestState>> expired;
            {
                std::lock_guard<std::mutex> lock(guests->mutex);
                for (auto it = guests->states.begin(); it != guests->states.end();) {
                    if (guestNow() >= it->second->deadline.load()) {
                        it->second->retired.store(true); expired.push_back(it->second); guests->retiring[it->first] = it->second;
                        it = guests->states.erase(it);
                    } else ++it;
                }
            }
            for (const auto &state : expired) releaseGuest(state);
            std::vector<rctl::RetainedState<GuestState>> retiredReady;
            {
                std::lock_guard<std::mutex> lock(guests->mutex);
                double now = guestNow();
                for (auto it = guests->cancelled.begin(); it != guests->cancelled.end();) {
                    if (now >= it->second) it = guests->cancelled.erase(it); else ++it;
                }
                for (auto it = guests->retiring.begin(); it != guests->retiring.end();) {
                    if (!it->second->pending) {
                        retiredReady.push_back(it->second);
                        it = guests->retiring.erase(it);
                    } else ++it;
                }
            }
            for (const auto &state : retiredReady) releaseGuest(state);
        });
        dispatch_resume(guestTimer);

        uint8_t type; uint8_t *buf; uint32_t len;
        while (rctl_ipc_recv(peer, &type, &buf, &len)) {
            if (type == RCTL_MSG_GUEST_INPUT && len == sizeof(rctl_ipc_guest_input)) {
                rctl_ipc_guest_input event; memcpy(&event, buf, sizeof(event));
                const size_t ownerLength = strnlen(event.owner, sizeof(event.owner));
                const double now = guestNow();
                if (ownerLength == 0 || ownerLength == sizeof(event.owner) || !std::isfinite(event.deadline) ||
                    event.deadline <= now || event.deadline > now + 20.1 || (event.kind < 0 || event.kind > 2)) { free(buf); continue; }
                rctl::RetainedState<GuestState> state;
                {
                    std::lock_guard<std::mutex> lock(guests->mutex);
                    const std::string owner(event.owner, ownerLength);
                    auto existing = guests->states.find(owner);
                    if (existing != guests->states.end()) state = existing->second;
                    else if (event.kind != 2 && !guests->cancelled.count(owner) && guests->states.size() < 16 && guests->cancelled.size() < 512) { state = rctl::RetainedState<GuestState>::create(); state->owner = owner; guests->states.emplace(owner, state); }
                    if (state) state->deadline.store(event.deadline);
                }
                if (event.kind == 2) { free(buf); continue; }
                if (state && state->pending.fetch_add(1) >= 64) { state->pending.fetch_sub(1); state.reset(); }
                if (state) dispatch_async(dispatch_get_main_queue(), ^{
                    state->pending.fetch_sub(1);
                    if (state->retired.load() || guestNow() >= event.deadline) return;
                    if (event.kind == 0 && state->input.touch(event.a, event.b, event.x, event.y))
                        rctl_input_touch_now(event.b, event.x, event.y, event.a);
                    else if (event.kind == 1 && state->input.key(event.a, event.b, event.c, true, true)) {
                        if (event.a == 0xf0) rctl_system_action_now(event.b);
                        else rctl_input_key_now(event.a, event.b, event.c);
                    }
                });
            } else if (type == RCTL_MSG_GUEST_END && len > 0 && len < 64) {
                auto closing = retireGuest(std::string((const char *)buf, len));
                dispatch_async(dispatch_get_main_queue(), ^{ for (const auto &state : closing) releaseGuest(state); });
            } else if (type == RCTL_MSG_INPUT && len >= sizeof(rctl_ipc_input)) {
                rctl_ipc_input m; memcpy(&m, buf, sizeof m);
                rctl_input_touch(m.finger, m.x, m.y, m.phase);
            } else if (type == RCTL_MSG_KEY && len >= sizeof(rctl_ipc_key)) {
                rctl_ipc_key m; memcpy(&m, buf, sizeof m);
                if (m.page == 0xF0) { if (m.down) rctl_system_action(m.usage); }
                else if (m.page == 0xF1) rctl_set_brightness(m.usage / 1000.0);
                else if (m.page == 0xF2) {
                    rctl_schedule_output_volume(m.usage / 1000.0);
                }
                else rctl_input_key(m.page, m.usage, m.down);
            } else if (type == RCTL_MSG_CONFIG && len >= sizeof(rctl_ipc_config)) {
                rctl_ipc_config m; memcpy(&m, buf, sizeof m);
                reconfigure(m.fps, m.scale, m.bitrate);
            } else if (type == RCTL_MSG_LAUNCH && len > 0) {
                NSString *bid = [[NSString alloc] initWithBytes:buf length:len encoding:NSUTF8StringEncoding];
                // MUST run off the main thread: SBSLaunch... is a client->SpringBoard
                // request, and calling it ON SpringBoard's main thread self-deadlocks
                // until a ~10s timeout (the UI freezes, then the app opens).
                dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0),
                               ^{ rctl_launch_app(bid); });
            } else if (type == RCTL_MSG_ALERT && len > 0) {
                NSString *s = [[NSString alloc] initWithBytes:buf length:len encoding:NSUTF8StringEncoding];
                NSRange nl = [s rangeOfString:@"\n"];
                NSString *title = nl.location == NSNotFound ? s : [s substringToIndex:nl.location];
                NSString *msg   = nl.location == NSNotFound ? @"" : [s substringFromIndex:nl.location + 1];
                rctl_show_alert(title, msg);
            } else if (type == RCTL_MSG_TOAST && len > 0) {
                NSString *s = [[NSString alloc] initWithBytes:buf length:len encoding:NSUTF8StringEncoding];
                rctl_show_toast(s, 2.0);
            } else if (type == RCTL_MSG_SETCLIP) {
                rctl_set_clipboard([[NSString alloc] initWithBytes:buf length:len encoding:NSUTF8StringEncoding] ?: @"");
            } else if (type == RCTL_MSG_OPENURL && len > 0) {
                rctl_open_url([[NSString alloc] initWithBytes:buf length:len encoding:NSUTF8StringEncoding]);
            } else if (type == RCTL_MSG_QUERY && len >= 5) {
                uint32_t reqid = ((uint32_t)buf[0] << 24) | ((uint32_t)buf[1] << 16) | ((uint32_t)buf[2] << 8) | buf[3];
                uint8_t qtype = buf[4];
                if (qtype == RCTL_Q_GUEST_COMMAND) {
                    NSData *data = len > 5 && len <= 8197 ? [NSData dataWithBytes:buf + 5 length:len - 5] : nil;
                    NSDictionary *command = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
                    NSString *owner = [command[@"owner"] isKindOfClass:[NSString class]] ? command[@"owner"] : nil;
                    NSString *operation = [command[@"operation"] isKindOfClass:[NSString class]] ? command[@"operation"] : nil;
                    NSDictionary *arguments = [command[@"args"] isKindOfClass:[NSDictionary class]] ? command[@"args"] : nil;
                    double deadline = [command[@"deadline"] doubleValue];
                    rctl::RetainedState<GuestState> state;
                    const char *ownerUTF8 = owner.length && owner.length < 64 ? owner.UTF8String : NULL;
                    const size_t ownerUtf8Len = ownerUTF8 ? strnlen(ownerUTF8, 64) : 0;
                    const double now = guestNow();
                    if (ownerUtf8Len > 0 && ownerUtf8Len < 64 && ownerUtf8Len == [owner lengthOfBytesUsingEncoding:NSUTF8StringEncoding] &&
                        operation && arguments && std::isfinite(deadline) && deadline > now && deadline <= now + 20.1) {
                        std::string ownerStr(ownerUTF8, ownerUtf8Len);
                        std::lock_guard<std::mutex> lock(guests->mutex);
                        auto it = guests->states.find(ownerStr);
                        if (it != guests->states.end()) state = it->second;
                        else if (!guests->cancelled.count(ownerStr) && guests->states.size() < 16 && guests->cancelled.size() < 512) {
                            state = rctl::RetainedState<GuestState>::create();
                            state->owner = ownerStr;
                            guests->states.emplace(std::move(ownerStr), state);
                        }
                        if (state) state->deadline = deadline;
                    }
                    if (!state || state->pending.fetch_add(1) >= 64) {
                        if (state) state->pending.fetch_sub(1);
                        send_reply(reqid, @"{\"error\":\"guest_command_unavailable\"}", guestGeneration); free(buf); continue;
                    }
                    if ([operation isEqualToString:@"apps.launch"] || [operation isEqualToString:@"apps.open_url"] || [operation isEqualToString:@"media.delete"]) {
                        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                            NSString *result = @"{\"error\":\"access_ended\"}";
                            if (!state->retired && guestNow() < deadline) {
                                if ([operation isEqualToString:@"apps.launch"]) {rctl_launch_app(arguments[@"bundle"]);result=@"{\"ok\":true}";}
                                else if ([operation isEqualToString:@"media.delete"]) result=rctl_delete_media_asset(arguments[@"uuid"]);
                                else {
                                    NSURL *url=[NSURL URLWithString:arguments[@"url"]];
                                    Class cls=NSClassFromString(@"LSApplicationWorkspace");
                                    id workspace=cls?((id(*)(id,SEL))objc_msgSend)(cls,NSSelectorFromString(@"defaultWorkspace")):nil;
                                    BOOL ok=workspace&&url&&((BOOL(*)(id,SEL,id))objc_msgSend)(workspace,NSSelectorFromString(@"openURL:"),url);
                                    result=ok?@"{\"ok\":true}":@"{\"error\":\"url_open_failed\"}";
                                }
                            }
                            state->pending.fetch_sub(1);send_reply(reqid,result,guestGeneration);
                        });free(buf);continue;
                    }
                    // All side effects occur in this guarded block. No unowned
                    // dispatch_after or owner command helper is called here.
                    dispatch_async(dispatch_get_main_queue(), ^{
                        state->pending.fetch_sub(1);
                        NSString *result = @"{\"ok\":true}";
                        if (state->retired || guestNow() >= deadline) result = @"{\"error\":\"access_ended\"}";
                        else if ([operation isEqualToString:@"clipboard.write"]) [UIPasteboard generalPasteboard].string = arguments[@"text"] ?: @"";
                        else if ([operation isEqualToString:@"clipboard.read"]) {
                            NSString *text=rctl_get_clipboard();
                            if([text lengthOfBytesUsingEncoding:NSUTF8StringEncoding]>4096){send_reply(reqid,@"{\"error\":\"clipboard_too_large\"}",guestGeneration);return;}
                            NSData *out = [NSJSONSerialization dataWithJSONObject:@{@"text": text} options:0 error:nil];
                            result = [[NSString alloc] initWithData:out encoding:NSUTF8StringEncoding];
                        } else if ([operation isEqualToString:@"input.pointer"]) {
                            unsigned char digest[CC_SHA256_DIGEST_LENGTH];CC_SHA256(state->owner.data(),(CC_LONG)state->owner.size(),digest);
                            char identity[33];for(unsigned i=0;i<16;i++)snprintf(identity+2*i,3,"%02x",digest[i]);
                            NSMutableDictionary *request=[arguments mutableCopy];request[@"owner"]=@(identity);
                            NSData *data=[NSJSONSerialization dataWithJSONObject:request options:0 error:nil];
                            result=rctl_game_pointer_request(data);
                            if([arguments[@"action"] isEqualToString:@"acquire"] && [result containsString:@"\"ok\":true"])state->pointerOwner=@(identity);
                            if([arguments[@"action"] isEqualToString:@"release"])state->pointerOwner=nil;
                        }
                        else if ([operation isEqualToString:@"audio.output"]) {
                            id controller=rctl_av_system_controller();SEL set=NSSelectorFromString(@"setVolumeTo:forCategory:");
                            if(state->savedOutput<0)state->savedOutput=rctl_get_output_volume();
                            state->setOutput=[arguments[@"enabled"] boolValue] ? std::max(0.02,state->savedOutput) : 0;
                            if(!controller||![controller respondsToSelector:set]||!((BOOL(*)(id,SEL,float,id))objc_msgSend)(controller,set,(float)state->setOutput,@"Audio/Video"))result=@"{\"error\":\"output_control_unavailable\"}";
                        }
                        else if ([operation isEqualToString:@"device.info"]) result = rctl_device_info();
                        else if ([operation isEqualToString:@"apps.list"]) result = rctl_app_list();
                        else if ([operation isEqualToString:@"device.orientation"]) result = rctl_orientation_action([arguments[@"orientation"] unsignedCharValue]);
                        else if ([operation isEqualToString:@"device.brightness"]) rctl_set_brightness([arguments[@"value"] doubleValue], true);
                        else if ([operation isEqualToString:@"screen.snapshot"]) result = (gSession ? rctl_session_snapshot_png(gSession, "/tmp/rctl-shot.png") : rctl_capture_one_png("/tmp/rctl-shot.png")) == 0 ? @"{\"ok\":true}" : @"{\"error\":\"capture_failed\"}";
                        else result = @"{\"error\":\"unknown_operation\"}";
                        send_reply(reqid, result ?: @"{}", guestGeneration);
                    });
                    free(buf); continue;
                }
                if (qtype == RCTL_Q_GUEST_END) {
                    if (len <= 5 || len >= 69) { send_reply(reqid, @""); free(buf); continue; }
                    auto closing = retireGuest(std::string((const char *)buf + 5, len - 5));
                    dispatch_async(dispatch_get_main_queue(), ^{
                        for (const auto &state : closing) releaseGuest(state);
                        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                            double until=guestNow()+0.8;
                            bool pending;
                            do {pending=false;for(const auto &state:closing)if(state->pending)pending=true;if(pending)usleep(5000);}while(pending&&guestNow()<until);
                            if (!pending) {
                                std::lock_guard<std::mutex> lock(guests->mutex);
                                for (const auto &state : closing) { auto it = guests->retiring.find(state->owner); if (it != guests->retiring.end() && it->second == state) guests->retiring.erase(it); }
                            }
                            send_reply(reqid,pending?@"":@"ok",guestGeneration);
                        });
                    });
                    free(buf); continue;
                }
                if (qtype == RCTL_Q_GAME_POINTER) {
                    uint64_t deadline = 0;
                    NSData *request = nil;
                    if (len >= 13 && len <= 1037) {
                        for (unsigned i = 0; i < 8; ++i) deadline = (deadline << 8) | buf[5 + i];
                        request = [NSData dataWithBytes:buf + 13 length:len - 13];
                    }
                    dispatch_async(dispatch_get_main_queue(), ^{
                        uint64_t now = rctl::PointerLease::clockMS();
                        send_reply(reqid, !request || !rctl::PointerLease::requestFresh(deadline, now)
                            ? @"{\"error\":\"pointer_request_expired\"}" : rctl_game_pointer_request(request));
                    });
                    free(buf);
                    continue;
                }
                if (qtype == RCTL_Q_GAME_KEYBOARD) {
                    NSData *request = len <= 2053 ? [NSData dataWithBytes:buf + 5 length:len - 5] : nil;
                    dispatch_async(dispatch_get_main_queue(), ^{ send_reply(reqid, rctl_game_keyboard_request(request)); });
                    free(buf);
                    continue;
                }
                if (qtype == RCTL_Q_ORIENTATION) {
                    uint8_t target = len == 6 ? buf[5] : 254;
                    dispatch_async(dispatch_get_main_queue(), ^{ send_reply(reqid, rctl_orientation_action(target)); });
                    free(buf);
                    continue;
                }
                if (qtype == RCTL_Q_MEDIA_DELETE) {
                    NSString *uuid = [[NSString alloc] initWithBytes:buf + 5 length:len - 5
                                                            encoding:NSUTF8StringEncoding] ?: @"";
                    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                        send_reply(reqid, rctl_delete_media_asset(uuid));
                    });
                    free(buf);
                    continue;
                }
                dispatch_async(dispatch_get_main_queue(), ^{
                    NSString *r;
                    if (qtype == RCTL_Q_SCREENSHOT) {
                        // Full-res lossless PNG of the live capture surface. On the main queue
                        // -- the same queue gSession's lifecycle runs on -- so it can't race a
                        // reconfigure that stops/replaces the session mid-grab.
                        r = (gSession && rctl_session_snapshot_png(gSession, "/tmp/rctl-shot.png") == 0) ? @"ok" : @"";
                    } else {
                        r = qtype == RCTL_Q_CLIPBOARD ? rctl_get_clipboard()
                          : qtype == RCTL_Q_DEVINFO   ? rctl_device_info()
                          : qtype == RCTL_Q_APPLIST   ? rctl_app_list()
                          : qtype == RCTL_Q_AUDIOOUT  ? rctl_audio_output_info() : @"";
                    }
                    send_reply(reqid, r);
                });
            } else if (type == RCTL_MSG_BITRATE && len >= 4) {
                int32_t br; memcpy(&br, buf, sizeof br);
                dispatch_async(dispatch_get_main_queue(), ^{ if (gSession) rctl_session_set_bitrate(gSession, br); });
            } else if (type == RCTL_MSG_KEYFRAME) {
                dispatch_async(dispatch_get_main_queue(), ^{ if (gSession) rctl_session_request_keyframe(gSession); });
            } else if (type == RCTL_MSG_ACTIVE && len >= 1) {
                // Two-byte state separates the expensive screen encoder from
                // keep-awake. Legacy one-byte payloads apply the value to both.
                bool capture = buf[0] != 0;
                bool awake = len >= 2 ? buf[1] != 0 : capture;
                rctl_set_media_state(capture, awake);
            } else if (type == RCTL_MSG_FX && len >= 1) {
                uint8_t sub = buf[0]; const uint8_t *p = buf + 1; uint32_t pl = len - 1;
                if (sub == 1 && pl >= 8) {            // SAY [float pitch][float rate][text]
                    float pitch, rate; memcpy(&pitch, p, 4); memcpy(&rate, p + 4, 4);
                    rctl_fx_say([[NSString alloc] initWithBytes:p + 8 length:pl - 8 encoding:NSUTF8StringEncoding], pitch, rate);
                } else if (sub == 2 && pl >= 4) {     // SOUND [uint32 id]
                    uint32_t sid; memcpy(&sid, p, 4); rctl_fx_sound(sid);
                } else if (sub == 3 && pl >= 4) {     // FLASH [times][r][g][b]
                    rctl_fx_flash(p[0], p[1], p[2], p[3]);
                } else if (sub == 4 && pl >= 4) {     // BANNER [float secs][text]
                    float secs; memcpy(&secs, p, 4);
                    rctl_fx_banner([[NSString alloc] initWithBytes:p + 4 length:pl - 4 encoding:NSUTF8StringEncoding], secs);
                }
            }
            free(buf);
        }

        dispatch_source_cancel(guestTimer);
        auto closingGuests = retireGuest("");
        dispatch_async(dispatch_get_main_queue(), ^{ for (const auto &state : closingGuests) releaseGuest(state); });
        NSLog(@"[rctl-sbcap] rctld disconnected");
        // Idle means idle: release capture, encoder, timers, power assertion,
        // and held virtual/touch inputs when the daemon disconnects.
        rctl_set_media_state(false, false);
        dispatch_async(dispatch_get_main_queue(), ^{
            rctl_game_keyboard_stop();
            rctl_game_pointer_stop();
            rctl_input_release_all_touches();
        });
        pthread_mutex_lock(&gIpcLock);
        if (gIpc == peer) {
            gIpc = NULL;
            gIpcConnected.store(false, std::memory_order_release);
        }
        pthread_mutex_unlock(&gIpcLock);
        rctl_ipc_close(peer);
        usleep(300000);
    }
    return NULL;
}

// Authoritative interface orientation from FrontBoard (matches the framebuffer).
static int current_orientation(void) {
    if (!gOrientObserver) return 0;
    static SEL selActiveOrientation = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ selActiveOrientation = NSSelectorFromString(@"activeInterfaceOrientation"); });
    long o = ((long (*)(id, SEL))objc_msgSend)(gOrientObserver, selActiveOrientation);
    return (int)o;
}

// Keep the display & lock at bay (reset the idle timer) while a viewer watches.
static void start_awake_timer(void) {
    if (gAwakeTimer) return;
    gAwakeTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(gAwakeTimer, DISPATCH_TIME_NOW,
                              (uint64_t)(10 * NSEC_PER_SEC), (uint64_t)NSEC_PER_SEC);
    dispatch_source_set_event_handler(gAwakeTimer, ^{ rctl_keep_awake(); });
    dispatch_resume(gAwakeTimer);
}

// Poll the foreground app's interface orientation and forward changes (debounced:
// commit only after a reading holds for 2 ticks, to drop transients while rotating).
// Sends only when the committed orientation or IPC connection generation changes,
// avoiding 4 Hz redundant IPC + WebRTC state DataChannel broadcasts.
static void start_orient_timer(void) {
    if (gOrientTimer) return;
    __block int cand = 0, candN = 0, sent = 1, lastSent = 0;
    __block uint64_t lastGen = 0;
    gOrientTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(gOrientTimer, DISPATCH_TIME_NOW,
                              (uint64_t)(250 * NSEC_PER_MSEC), (uint64_t)(50 * NSEC_PER_MSEC));
    dispatch_source_set_event_handler(gOrientTimer, ^{
        int raw = current_orientation();
        if (raw < 1 || raw > 4) raw = rctl_input_window_orientation();
        if (raw >= 1 && raw <= 4) {
            if (raw == cand) candN++; else { cand = raw; candN = 1; }
            if (candN >= 2) sent = cand;
        }
        uint64_t gen = gIpcGenAtomic.load(std::memory_order_acquire);
        if (sent != lastSent || gen != lastGen) {
            lastSent = sent;
            lastGen = gen;
            send_orient(sent);
        }
    });
    dispatch_resume(gOrientTimer);
}

static void stop_timer(__strong dispatch_source_t *t) {
    if (*t) { dispatch_source_cancel(*t); *t = nil; }
}

// Screen capture and keep-awake are independent. A live camera keeps its
// foreground host active while the SpringBoard encoder stays off. With no remote
// media session both are released so normal Auto-Lock and sleep resume.
static void rctl_set_media_state(bool capture, bool awake) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (capture != gCaptureActive) {
            gCaptureActive = capture;
            if (capture) {
                if (!gSession) gSession = rctl_session_start(gFps, gBitrate, gScale, net_sink, NULL);
                start_orient_timer();
            } else {
                if (gSession) { rctl_session_stop(gSession); gSession = NULL; }
                stop_timer(&gOrientTimer);
                free_video_send_buf();
                rctl_input_release_all_touches();
            }
        }
        if (awake != gKeepAwake) {
            gKeepAwake = awake;
            if (awake) {
                start_awake_timer();
                rctl_keep_awake();
            } else {
                stop_timer(&gAwakeTimer);
                rctl_capture_set_keep_awake(false);
            }
        }
        NSLog(@"[rctl-sbcap] media state capture=%d awake=%d", capture, awake);
    });
}

%ctor {
    @autoreleasepool {
        if (![[[NSProcessInfo processInfo] processName] isEqualToString:@"SpringBoard"]) return;
        NSLog(@"[rctl-sbcap] loaded in SpringBoard");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            // Connect to the daemon (retrying) on a background thread.
            pthread_t t;
            if (pthread_create(&t, NULL, ipc_manager, NULL) == 0) pthread_detach(t);

            // Prepare the orientation observer, but DON'T start capturing yet.
            // We stay IDLE (no capture, no keep-awake, device free to sleep) until
            // the daemon reports a remote media session.
            dlopen("/System/Library/PrivateFrameworks/FrontBoardServices.framework/FrontBoardServices", RTLD_NOW);
            Class cls = NSClassFromString(@"FBSOrientationObserver");
            if (cls) gOrientObserver = ((id (*)(id, SEL))objc_msgSend)((id)cls, NSSelectorFromString(@"alloc"));
            if (gOrientObserver) gOrientObserver = ((id (*)(id, SEL))objc_msgSend)(gOrientObserver, NSSelectorFromString(@"init"));
            NSLog(@"[rctl-sbcap] ready (idle until a viewer connects)");
        });
    }
}
