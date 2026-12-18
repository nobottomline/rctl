// TouchInjector.mm — synthesize touches on iOS 14 and deliver them to whatever
// app is frontmost (games and third-party apps, not just SpringBoard).
//
// Method: build a digitizer (hand+finger) IOHIDEvent and dispatch it straight
// into the HID event system tagged with the REAL hardware digitizer's senderID.
// Because the event carries the genuine sensor's id, the system routes it through
// the normal touch-delivery path to the foreground application. The senderID is
// acquired by enumerating HID services (no physical touch needed); as a fallback
// it is captured from the first real touch via an event callback.
//
// Until a senderID is known we fall back to the SpringBoard-only path (enqueue
// into the foreground UIApplication), so the home screen still works immediately.
// Runs on the main thread (UIKit + a live run loop for the callback). Private
// symbols are resolved via dlsym (the stripped SDK ships no IOKit headers).

#import "input/TouchInjector.h"
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <mach/mach_time.h>
#import <dlfcn.h>
#import <math.h>
#import <stdatomic.h>
#import <unistd.h>
#import <stdio.h>
#import <time.h>
#import <sys/stat.h>
#import <sys/sysctl.h>

typedef struct __IOHIDEvent *IOHIDEventRef;
typedef struct __IOHIDEventSystemClient *IOHIDEventSystemClientRef;
typedef struct __IOHIDServiceClient *IOHIDServiceClientRef;
typedef double IOHIDFloat;

// Digitizer field IDs (base = kIOHIDEventTypeDigitizer(11) << 16 = 0xB0000).
enum {
    kFieldChildCount          = 0xB0007,
    kFieldButtonMask          = 0xB0008,
    kFieldEventMaskField      = 0xB0009,
    kFieldTiltX               = 0xB000D,
    kFieldTiltY               = 0xB000E,
    kFieldAltitude            = 0xB000F,
    kFieldMajorRadius         = 0xB0014,
    kFieldMinorRadius         = 0xB0015,
    kFieldIsDisplayIntegrated = 0xB0019,
};
enum { kEvRange = 0x1, kEvTouch = 0x2, kEvPosition = 0x4 };
enum { kHIDEventTypeDigitizer = 11 };
static const uint32_t kHand = 3;                       // kIOHIDDigitizerTransducerTypeHand
static const uint64_t kFallbackSenderID = 0xDEFACEDBEEFFECE5ULL;

// HID digitizer usage (page 0x0D): TouchScreen=0x04, Pen=0x02, TouchPad=0x05.
enum { kPageDigitizer = 0x0D, kUsageTouchScreen = 0x04, kUsageDigitizer = 0x02 };

typedef IOHIDEventRef (*CreateDigitizer_f)(CFAllocatorRef, uint64_t, uint32_t type, uint32_t index,
    uint32_t identity, uint32_t eventMask, uint32_t buttonMask, IOHIDFloat x, IOHIDFloat y, IOHIDFloat z,
    IOHIDFloat tipPressure, IOHIDFloat barrelPressure, int range, int touch, uint32_t options);
typedef IOHIDEventRef (*CreateFinger_f)(CFAllocatorRef, uint64_t, uint32_t index, uint32_t identity,
    uint32_t eventMask, IOHIDFloat x, IOHIDFloat y, IOHIDFloat z, IOHIDFloat tipPressure, IOHIDFloat twist,
    int range, int touch, uint32_t options);
typedef void (*AppendEvent_f)(IOHIDEventRef, IOHIDEventRef, uint32_t);
typedef void (*SetInt_f)(IOHIDEventRef, uint32_t field, int value);
typedef void (*SetFloat_f)(IOHIDEventRef, uint32_t field, IOHIDFloat value);
typedef void (*SetSenderID_f)(IOHIDEventRef, uint64_t);
typedef uint64_t (*GetSenderID_f)(IOHIDEventRef);
typedef uint32_t (*GetEventType_f)(IOHIDEventRef);
typedef IOHIDEventSystemClientRef (*ClientCreate_f)(CFAllocatorRef);
typedef void (*ClientDispatch_f)(IOHIDEventSystemClientRef, IOHIDEventRef);
typedef CFArrayRef (*CopyServices_f)(IOHIDEventSystemClientRef);
typedef int (*ServiceConforms_f)(IOHIDServiceClientRef, uint32_t page, uint32_t usage);
typedef uint64_t (*ServiceRegistryID_f)(IOHIDServiceClientRef);
typedef void (*RegisterCallback_f)(IOHIDEventSystemClientRef, void *callback, void *target, void *refcon);
typedef void (*UnregisterCallback_f)(IOHIDEventSystemClientRef, void *callback, void *target, void *refcon);
typedef void (*ScheduleRunLoop_f)(IOHIDEventSystemClientRef, CFRunLoopRef, CFStringRef mode);
typedef void (*UnscheduleRunLoop_f)(IOHIDEventSystemClientRef, CFRunLoopRef, CFStringRef mode);
typedef void (*BKSSetDigitizerInfo_f)(IOHIDEventRef, uint32_t contextID, uint8_t, uint8_t,
                                      CFStringRef, CFTimeInterval, float);
typedef IOHIDEventRef (*CreateKeyboard_f)(CFAllocatorRef, uint64_t, uint32_t usagePage,
                                          uint32_t usage, int down, uint32_t flags);

static CreateDigitizer_f   _CreateDigitizer;
static CreateFinger_f      _CreateFinger;
static AppendEvent_f       _Append;
static SetInt_f            _SetInt;
static SetFloat_f          _SetFloat;
static SetSenderID_f       _SetSenderID;
static GetSenderID_f       _GetSenderID;
static GetEventType_f      _GetEventType;
static ClientCreate_f      _ClientCreate;
static ClientDispatch_f    _ClientDispatch;
static CopyServices_f      _CopyServices;
static ServiceConforms_f   _ServiceConforms;
static ServiceRegistryID_f _ServiceRegistryID;
static RegisterCallback_f  _RegisterCallback;
static UnregisterCallback_f _UnregisterCallback;
static ScheduleRunLoop_f   _ScheduleRunLoop;
static UnscheduleRunLoop_f _UnscheduleRunLoop;
static BKSSetDigitizerInfo_f _BKSSetDigitizerInfo;
static CreateKeyboard_f    _CreateKeyboard;
static SEL                 gSelContextId;
static SEL                 gSelEnqueueHIDEvent;

static IOHIDEventSystemClientRef gClient;        // for dispatching synthetic events
static IOHIDEventSystemClientRef gSenderClient;  // for capturing the real senderID
static _Atomic uint64_t gSenderID = 0;           // real digitizer id (0 = not yet known)
static bool gReady;

static void ilog(const char *s) {
    FILE *f = fopen("/tmp/rctl_input.log", "a");
    if (f) { fputs(s, f); fputc('\n', f); fclose(f); }
}

static void ensure_init(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW);
        void *bks = dlopen("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices", RTLD_NOW);
        _CreateDigitizer   = (CreateDigitizer_f)dlsym(RTLD_DEFAULT, "IOHIDEventCreateDigitizerEvent");
        _CreateFinger      = (CreateFinger_f)dlsym(RTLD_DEFAULT, "IOHIDEventCreateDigitizerFingerEvent");
        _Append            = (AppendEvent_f)dlsym(RTLD_DEFAULT, "IOHIDEventAppendEvent");
        _SetInt            = (SetInt_f)dlsym(RTLD_DEFAULT, "IOHIDEventSetIntegerValue");
        _SetFloat          = (SetFloat_f)dlsym(RTLD_DEFAULT, "IOHIDEventSetFloatValue");
        _SetSenderID       = (SetSenderID_f)dlsym(RTLD_DEFAULT, "IOHIDEventSetSenderID");
        _GetSenderID       = (GetSenderID_f)dlsym(RTLD_DEFAULT, "IOHIDEventGetSenderID");
        _GetEventType      = (GetEventType_f)dlsym(RTLD_DEFAULT, "IOHIDEventGetType");
        _ClientCreate      = (ClientCreate_f)dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientCreate");
        _ClientDispatch    = (ClientDispatch_f)dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientDispatchEvent");
        _CopyServices      = (CopyServices_f)dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientCopyServices");
        _ServiceConforms   = (ServiceConforms_f)dlsym(RTLD_DEFAULT, "IOHIDServiceClientConformsTo");
        _ServiceRegistryID = (ServiceRegistryID_f)dlsym(RTLD_DEFAULT, "IOHIDServiceClientGetRegistryID");
        _RegisterCallback  = (RegisterCallback_f)dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientRegisterEventCallback");
        _UnregisterCallback = (UnregisterCallback_f)dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientUnregisterEventCallback");
        _ScheduleRunLoop   = (ScheduleRunLoop_f)dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientScheduleWithRunLoop");
        _UnscheduleRunLoop = (UnscheduleRunLoop_f)dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientUnscheduleWithRunLoop");
        _BKSSetDigitizerInfo = (BKSSetDigitizerInfo_f)dlsym(bks ? bks : RTLD_DEFAULT, "BKSHIDEventSetDigitizerInfo");
        _CreateKeyboard    = (CreateKeyboard_f)dlsym(RTLD_DEFAULT, "IOHIDEventCreateKeyboardEvent");
        gSelContextId      = NSSelectorFromString(@"_contextId");
        gSelEnqueueHIDEvent = NSSelectorFromString(@"_enqueueHIDEvent:");
        if (_ClientCreate) gClient = _ClientCreate(kCFAllocatorDefault);
        gReady = _CreateDigitizer && _CreateFinger && _Append && _SetInt && _ClientDispatch;
        char b[256];
        snprintf(b, sizeof(b), "[input] init ready=%d client=%p copyServices=%p registryID=%p",
                 gReady, (void*)gClient, (void*)_CopyServices, (void*)_ServiceRegistryID);
        ilog(b);
    });
}

// Persist the captured senderID so it survives resprings within a boot — the
// caller then needs to physically touch the screen only once per boot, not once
// per respring. Keyed by boot time (current time minus uptime); the id changes
// across reboots, and a reboot drops the jailbreak anyway, so a stale value is
// never used. File is world-writable so it loads regardless of process uid.
#define RCTL_SENDERID_FILE "/tmp/rctl_senderid.txt"

static long rctl_boot_time(void) {
    struct timeval bt; size_t sz = sizeof(bt);
    int mib[2] = { CTL_KERN, KERN_BOOTTIME };
    if (sysctl(mib, 2, &bt, &sz, NULL, 0) == 0 && bt.tv_sec) return (long)bt.tv_sec;
    return (long)time(NULL) - (long)[NSProcessInfo processInfo].systemUptime;  // fallback
}

static void save_senderid(uint64_t sid) {
    FILE *f = fopen(RCTL_SENDERID_FILE, "w");
    if (f) { fprintf(f, "%llu %ld\n", (unsigned long long)sid, rctl_boot_time()); fclose(f);
             chmod(RCTL_SENDERID_FILE, 0666); }
}

static uint64_t load_senderid(void) {
    FILE *f = fopen(RCTL_SENDERID_FILE, "r");
    if (!f) return 0;
    unsigned long long sid = 0; long bt = 0;
    int ok = fscanf(f, "%llu %ld", &sid, &bt);
    fclose(f);
    if (ok == 2 && sid && labs(bt - rctl_boot_time()) <= 5) return (uint64_t)sid;
    return 0;
}

// Capture the real senderID from a genuine hardware touch. Critically, ignore
// our OWN injected events (they carry kFallbackSenderID and are echoed back to
// this listener) — otherwise we'd capture the fake id and poison every touch.
static void senderid_callback(void *target, void *refcon, void *service, IOHIDEventRef event) {
    (void)target; (void)refcon; (void)service;
    if (atomic_load_explicit(&gSenderID, memory_order_acquire) != 0 || !_GetSenderID || !event) return;
    if (_GetEventType && _GetEventType(event) != kHIDEventTypeDigitizer) return;
    uint64_t sid = _GetSenderID(event);
    if (sid && sid != kFallbackSenderID) {
        uint64_t expected = 0;
        if (atomic_compare_exchange_strong(&gSenderID, &expected, sid)) {
            save_senderid(sid);
            char b[80]; snprintf(b, sizeof b, "[input] real senderID captured: 0x%llx", sid); ilog(b);
            // Tear down the temporary capture listener so SpringBoard does not
            // receive callbacks on every physical HID event for the rest of the boot.
            dispatch_async(dispatch_get_main_queue(), ^{
                if (gSenderClient) {
                    if (_UnregisterCallback) _UnregisterCallback(gSenderClient, (void *)senderid_callback, NULL, NULL);
                    if (_UnscheduleRunLoop) _UnscheduleRunLoop(gSenderClient, CFRunLoopGetMain(), kCFRunLoopDefaultMode);
                    CFRelease(gSenderClient);
                    gSenderClient = NULL;
                }
            });
        }
    }
}

// Acquire the genuine digitizer senderID by capturing it from the next real
// touch (the value carried by hardware digitizer events). Runs on the main
// thread (the callback needs a live run loop). Until it is known, do_touch uses
// the SpringBoard fallback so the home screen keeps working immediately.
static void ensure_senderid(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        uint64_t cached = load_senderid();     // cached from an earlier touch this boot
        if (cached) {
            atomic_store_explicit(&gSenderID, cached, memory_order_release);
            char b[80]; snprintf(b, sizeof b, "[input] senderID loaded from cache: 0x%llx", cached); ilog(b);
            return;                            // no physical touch needed
        }
        if (_RegisterCallback && _ScheduleRunLoop && _ClientCreate) {
            gSenderClient = _ClientCreate(kCFAllocatorDefault);
            if (gSenderClient) {
                _ScheduleRunLoop(gSenderClient, CFRunLoopGetMain(), kCFRunLoopDefaultMode);
                _RegisterCallback(gSenderClient, (void *)senderid_callback, NULL, NULL);
            }
        }
        ilog("[input] senderID: capturing from first real touch (SpringBoard fallback until then)");
    });
}

static UIWindow *key_window(void) {
    UIApplication *app = [UIApplication sharedApplication];
    for (UIWindow *w in app.windows) if (w.isKeyWindow) return w;
    return app.keyWindow;
}

// Multitouch state: a digitizer event must carry ALL currently-down fingers each
// time, so the system tracks them together (pinch, two-finger gestures, etc.).
// Only touched on the main thread, so no locking.
#define RCTL_MAX_FINGERS 11
static struct { bool active, lifting; double x, y; uint32_t mask; } gFinger[RCTL_MAX_FINGERS];
static struct { bool active; double x, y; } gSBFinger;

// System-wide path: dispatch a digitizer event with the real senderID so it
// reaches the foreground app. (x,y) normalized [0,1] in the screen's fixed space.
static void do_touch_system(int finger, int phase, double nx, double ny) {
    if (finger < 0) finger = 0;
    if (finger >= RCTL_MAX_FINGERS) finger = RCTL_MAX_FINGERS - 1;

    // Update this finger's state. down: range+touch; move: position; up: touch
    // (sent once with touch=0, then removed below).
    if (phase == 2) {
        if (!gFinger[finger].active) return;
        gFinger[finger].lifting = true; gFinger[finger].mask = kEvTouch;
    } else {
        gFinger[finger].active = true; gFinger[finger].lifting = false;
        gFinger[finger].mask = (phase == 0) ? (kEvRange | kEvTouch) : kEvPosition;
    }
    gFinger[finger].x = nx; gFinger[finger].y = ny;

    uint64_t ts = mach_absolute_time();
    IOHIDEventRef parent = _CreateDigitizer(kCFAllocatorDefault, ts, kHand, 99, 1, 0, 0,
                                            0, 0, 0, 0, 0, 0, 0, 0);
    if (!parent) return;
    _SetInt(parent, kFieldIsDisplayIntegrated, 1);
    _SetInt(parent, 0x4, 1);   // digitizer event flag

    for (int i = 0; i < RCTL_MAX_FINGERS; i++) {
        if (!gFinger[i].active) continue;
        int touch = gFinger[i].lifting ? 0 : 1;
        int range = gFinger[i].lifting ? 0 : 1;
        IOHIDEventRef child = _CreateFinger(kCFAllocatorDefault, ts, (uint32_t)i, 3, gFinger[i].mask,
                                            gFinger[i].x, gFinger[i].y, 0, 0, 0, range, touch, 0);
        if (child) {
            if (_SetFloat) { _SetFloat(child, kFieldMajorRadius, 0.04); _SetFloat(child, kFieldMinorRadius, 0.04); }
            _Append(parent, child, 0);
            CFRelease(child); // IOHIDEventAppendEvent retains child
        }
    }
    _SetInt(parent, kFieldChildCount, 0x23);
    _SetInt(parent, kFieldButtonMask, 1);
    _SetInt(parent, kFieldEventMaskField, 1);

    static int mtdbg = 0;
    if (mtdbg < 16) {
        mtdbg++;
        int c = 0; for (int i = 0; i < RCTL_MAX_FINGERS; i++) if (gFinger[i].active) c++;
        char b[80]; snprintf(b, sizeof b, "[mt] finger=%d phase=%d activeFingers=%d", finger, phase, c); ilog(b);
    }

    uint64_t sid = atomic_load_explicit(&gSenderID, memory_order_acquire);
    if (_SetSenderID) _SetSenderID(parent, sid);
    if (gClient) _ClientDispatch(gClient, parent);
    CFRelease(parent);

    // Lifted fingers are gone now; held fingers continue with position updates.
    for (int i = 0; i < RCTL_MAX_FINGERS; i++) {
        if (gFinger[i].lifting) { gFinger[i].active = false; gFinger[i].lifting = false; }
        else if (gFinger[i].active) gFinger[i].mask = kEvPosition;
    }
}

// Fallback path (used only until a senderID is known): enqueue into the
// foreground UIApplication. Controls SpringBoard UI only. (x,y) normalized.
static void do_touch_springboard(int phase, double nx, double ny) {
    if (phase == 2) {
        gSBFinger.active = false;
    } else {
        gSBFinger.active = true;
        gSBFinger.x = nx;
        gSBFinger.y = ny;
    }
    UIApplication *app = [UIApplication sharedApplication];
    UIWindow *kw = key_window();
    if (!kw) return;
    CGSize fsz = [UIScreen mainScreen].fixedCoordinateSpace.bounds.size;
    double x = nx * fsz.width, y = ny * fsz.height;
    uint32_t ctx = ((uint32_t (*)(id, SEL))objc_msgSend)(kw, gSelContextId);

    uint64_t ts = mach_absolute_time();
    IOHIDEventRef parent = _CreateDigitizer(kCFAllocatorDefault, ts, kHand, 0, 0, kEvTouch, 0,
                                            0, 0, 0, 0, 0, 0, 1, 0);
    if (!parent) return;
    _SetInt(parent, kFieldIsDisplayIntegrated, 1);
    int isTouch = (phase == 2) ? 0 : 1;
    uint32_t mask = (phase == 1) ? kEvPosition : (kEvTouch | kEvRange);
    IOHIDEventRef child = _CreateFinger(kCFAllocatorDefault, ts, 1, 3, mask, x, y, 0, 0, 0,
                                        isTouch, isTouch, 0);
    if (child) {
        if (_SetFloat) { _SetFloat(child, kFieldMajorRadius, 0.04); _SetFloat(child, kFieldMinorRadius, 0.04); }
        _Append(parent, child, 0);
        CFRelease(child); // IOHIDEventAppendEvent retains child
    }
    _SetInt(parent, kFieldTiltX, (int)kHand);
    _SetInt(parent, kFieldTiltY, 1);
    _SetInt(parent, kFieldAltitude, 1);
    if (_BKSSetDigitizerInfo) {
        _BKSSetDigitizerInfo(parent, ctx, 0, 0, NULL, 0, 0);
        ((void (*)(id, SEL, IOHIDEventRef))objc_msgSend)(app, gSelEnqueueHIDEvent, parent);
    }
    if (_SetSenderID) _SetSenderID(parent, kFallbackSenderID);
    if (gClient) _ClientDispatch(gClient, parent);
    CFRelease(parent);
}

// phase: 0=down, 1=move, 2=up. (x,y) normalized [0,1]. Runs on the main thread.
static void do_touch(int finger, int phase, double nx, double ny) {
    if (!gReady) return;
    if (finger < 0) finger = 0;
    if (finger >= RCTL_MAX_FINGERS) finger = RCTL_MAX_FINGERS - 1;
    if (!isfinite(nx) || !isfinite(ny)) {
        if (phase != 2) return;
        // Always honor lift even with malformed coordinates so no touch stays held.
        if (gFinger[finger].active) {
            nx = gFinger[finger].x;
            ny = gFinger[finger].y;
        } else if (gSBFinger.active) {
            nx = gSBFinger.x;
            ny = gSBFinger.y;
        } else {
            return;
        }
    }
    if (nx < 0) nx = 0; else if (nx > 1) nx = 1;
    if (ny < 0) ny = 0; else if (ny > 1) ny = 1;
    ensure_senderid();

    uint64_t sid = atomic_load_explicit(&gSenderID, memory_order_acquire);
    static int dbg = 0;
    if (dbg < 8) {
        dbg++;
        char b[160];
        snprintf(b, sizeof b, "[input] touch finger=%d phase=%d n=(%.3f,%.3f) sender=0x%llx path=%s",
                 finger, phase, nx, ny, sid, (sid && gClient) ? "system" : "springboard");
        ilog(b);
    }

    if (sid && gClient) {
        if (phase == 2 && !gFinger[finger].active && gSBFinger.active) {
            do_touch_springboard(2, gSBFinger.x, gSBFinger.y);
        } else {
            do_touch_system(finger, phase, nx, ny);
        }
    } else {
        do_touch_springboard(phase, nx, ny);
    }
}

void rctl_input_touch_now(int finger, double nx, double ny, int phase) {
    ensure_init();
    do_touch(finger, phase, nx, ny);
}

void rctl_input_touch(int finger, double nx, double ny, int phase) {
    ensure_init();
    if (phase != 2 && (!isfinite(nx) || !isfinite(ny))) return;
    if (isfinite(nx)) { if (nx < 0) nx = 0; else if (nx > 1) nx = 1; }
    if (isfinite(ny)) { if (ny < 0) ny = 0; else if (ny > 1) ny = 1; }
    dispatch_async(dispatch_get_main_queue(), ^{ do_touch(finger, phase, nx, ny); });
}

void rctl_input_release_all_touches(void) {
    ensure_init();
    void (^releaseAll)(void) = ^{
        if (!gReady) return;
        uint64_t sid = atomic_load_explicit(&gSenderID, memory_order_acquire);
        bool any = false;
        for (int i = 0; i < RCTL_MAX_FINGERS; i++) {
            if (gFinger[i].active) { any = true; gFinger[i].lifting = true; gFinger[i].mask = kEvTouch; }
        }
        if (any && sid && gClient) {
            uint64_t ts = mach_absolute_time();
            IOHIDEventRef parent = _CreateDigitizer(kCFAllocatorDefault, ts, kHand, 99, 1, 0, 0,
                                                    0, 0, 0, 0, 0, 0, 0, 0);
            if (parent) {
                _SetInt(parent, kFieldIsDisplayIntegrated, 1);
                _SetInt(parent, 0x4, 1);
                for (int i = 0; i < RCTL_MAX_FINGERS; i++) {
                    if (!gFinger[i].active) continue;
                    IOHIDEventRef child = _CreateFinger(kCFAllocatorDefault, ts, (uint32_t)i, 3, kEvTouch,
                                                        gFinger[i].x, gFinger[i].y, 0, 0, 0, 0, 0, 0);
                    if (child) {
                        if (_SetFloat) { _SetFloat(child, kFieldMajorRadius, 0.04); _SetFloat(child, kFieldMinorRadius, 0.04); }
                        _Append(parent, child, 0);
                        CFRelease(child);
                    }
                }
                _SetInt(parent, kFieldChildCount, 0x23);
                _SetInt(parent, kFieldButtonMask, 1);
                _SetInt(parent, kFieldEventMaskField, 1);
                if (_SetSenderID) _SetSenderID(parent, sid);
                _ClientDispatch(gClient, parent);
                CFRelease(parent);
            }
        }
        if (any) memset(gFinger, 0, sizeof(gFinger));
        if (gSBFinger.active) {
            do_touch_springboard(2, gSBFinger.x, gSBFinger.y);
        }
    };
    if ([NSThread isMainThread]) releaseAll();
    else dispatch_async(dispatch_get_main_queue(), releaseAll);
}

void rctl_input_tap(double nx, double ny) {
    rctl_input_touch(0, nx, ny, 0);
    usleep(40000);
    rctl_input_touch(0, nx, ny, 2);
}

int rctl_input_window_orientation(void) {
    UIWindow *kw = key_window();
    if (!kw) return 0;
    if (@available(iOS 13.0, *)) {
        UIWindowScene *ws = kw.windowScene;
        if (ws) {
            long o = (long)ws.interfaceOrientation;
            if (o >= 1 && o <= 4) return (int)o;
        }
    }
    return 0;
}

static void post_key(int page, int usage, int down) {
    if (!_CreateKeyboard || !gClient) return;
    uint64_t ts = mach_absolute_time();
    IOHIDEventRef ev = _CreateKeyboard(kCFAllocatorDefault, ts, (uint32_t)page,
                                       (uint32_t)usage, down ? 1 : 0, 0);
    if (!ev) return;
    // Keyboard keys are delivered to the focused app via _enqueueHIDEvent;
    // Consumer buttons (Home/Power/Volume) are system events — dispatch only.
    if (_SetSenderID) _SetSenderID(ev, kFallbackSenderID);
    bool enqueued = false;
    if (page == 0x07) {
        UIApplication *app = [UIApplication sharedApplication];
        if (app && [app respondsToSelector:gSelEnqueueHIDEvent]) {
            ((void (*)(id, SEL, IOHIDEventRef))objc_msgSend)(app, gSelEnqueueHIDEvent, ev);
            enqueued = true;
        }
    }
    // Dispatching the same keyboard event again duplicates input in SpringBoard.
    if (!enqueued) _ClientDispatch(gClient, ev);
    CFRelease(ev);
}

// down: 0=release, 1=press, 2=tap (press+release atomically, in order — used for
// regular keys so a lost/late release can't cause auto-repeat duplicates).
void rctl_input_key_now(int page, int usage, int down) {
    ensure_init();
    if (down == 2) { post_key(page, usage, 1); post_key(page, usage, 0); }
    else post_key(page, usage, down);
}

void rctl_input_key(int page, int usage, int down) {
    ensure_init();
    dispatch_async(dispatch_get_main_queue(), ^{
        if (down == 2) { post_key(page, usage, 1); post_key(page, usage, 0); }
        else            post_key(page, usage, down);
    });
}
