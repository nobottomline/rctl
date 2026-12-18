#import "CameraAgent.h"
#import "encode/H264Encoder.h"
#import "net/CameraProtocol.h"

#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

#include <arpa/inet.h>
#include <dlfcn.h>
#include <errno.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <time.h>
#include <unistd.h>

static dispatch_queue_t gCameraQueue;
static dispatch_queue_t gCameraNetworkQueue;
static dispatch_source_t gCameraStateTimer;
static id gCameraSession;
static id gCameraOutput;
static id gCameraDelegate;
static rctl_encoder *gCameraEncoder;
static int gCameraWidth;
static int gCameraHeight;
static int gCameraFPS = 10;
static int gCameraBitrate = 1500000;
static int gCameraPosition = 1;
static uint64_t gCameraGeneration;
static _Atomic uint64_t gCameraActiveGeneration;
static int64_t gCameraLastEncodedPTS;
static _Atomic bool gCameraRunning;
static _Atomic bool gCameraSyncInFlight;
static _Atomic bool gCameraAppActive;
static _Atomic long gCameraOrientation = 1;
static _Atomic uint64_t gCameraStoppedGeneration;
static char gCameraAgentIdentity[33];
static int gCameraSocket = -1;
static uint64_t gCameraSocketGeneration;
static _Atomic uint64_t gCameraLastSampleMs;
static _Atomic uint64_t gCameraLastEncodedMs;
static _Atomic uint64_t gCameraLastDeliveredMs;
static rctl_camera_tcc_callback gCameraTCCCallback;
static BOOL gCameraIdleTimerStateSaved;
static BOOL gCameraPreviousIdleTimerDisabled;

// Three-slot reusable frame pool: preserves the exact 3-frame bounded network
// queue while eliminating per-frame NSData heap allocations on live video.
struct CameraFrameSlot {
    _Atomic bool busy;
    uint8_t *buf;
    size_t cap;
    size_t len;
    uint64_t generation;
    uint64_t pts_us;
    bool keyframe;
};
static const size_t kCameraMaxRetainedSlotCap = 512U * 1024U;
static CameraFrameSlot gCameraSlots[3];

static void camera_set_tcc_active(BOOL active) {
    if (gCameraTCCCallback) gCameraTCCCallback(active);
}

static void camera_set_idle_timer_disabled(BOOL disabled) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIApplication *application = [UIApplication sharedApplication];
        if (!application) return;
        if (disabled) {
            if (!gCameraIdleTimerStateSaved) {
                gCameraPreviousIdleTimerDisabled = application.idleTimerDisabled;
                gCameraIdleTimerStateSaved = YES;
            }
            application.idleTimerDisabled = YES;
        } else if (gCameraIdleTimerStateSaved) {
            application.idleTimerDisabled = gCameraPreviousIdleTimerDisabled;
            gCameraIdleTimerStateSaved = NO;
        }
    });
}

static uint64_t camera_now_ms(void) {
    struct timespec time;
    clock_gettime(CLOCK_MONOTONIC, &time);
    return (uint64_t)time.tv_sec * 1000ULL + (uint64_t)time.tv_nsec / 1000000ULL;
}

static uint64_t camera_hton64(uint64_t value) {
#if __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
    return ((uint64_t)htonl((uint32_t)(value & 0xffffffffULL)) << 32) |
           htonl((uint32_t)(value >> 32));
#else
    return value;
#endif
}

static BOOL camera_write_full(int fd, const void *buffer, size_t length) {
    const uint8_t *bytes = (const uint8_t *)buffer;
    while (length > 0) {
        ssize_t count = send(fd, bytes, length, 0);
        if (count < 0) {
            if (errno == EINTR) continue;
            return NO;
        }
        if (count == 0) return NO;
        bytes += (size_t)count;
        length -= (size_t)count;
    }
    return YES;
}

static BOOL camera_writev_two(int fd, const void *a, size_t alen, const void *b, size_t blen) {
    if (!blen) return camera_write_full(fd, a, alen);
    struct iovec iov[2] = {
        { (void *)a, alen },
        { (void *)b, blen },
    };
    int idx = 0;
    while (idx < 2) {
        ssize_t n = writev(fd, iov + idx, 2 - idx);
        if (n < 0) {
            if (errno == EINTR) continue;
            return NO;
        }
        if (n == 0) return NO;
        size_t sent = (size_t)n;
        while (idx < 2 && sent >= iov[idx].iov_len) {
            sent -= iov[idx].iov_len;
            idx++;
        }
        if (idx < 2 && sent > 0) {
            iov[idx].iov_base = (uint8_t *)iov[idx].iov_base + sent;
            iov[idx].iov_len -= sent;
        }
    }
    return YES;
}

static void camera_close_socket(void) {
    if (gCameraSocket >= 0) close(gCameraSocket);
    gCameraSocket = -1;
    gCameraSocketGeneration = 0;
}

static BOOL camera_send_message(uint8_t type, uint16_t flags, uint64_t pts_us,
                                uint64_t generation, const void *payload, uint32_t length) {
    if (length > RCTL_CAMERA_MAX_PAYLOAD) return NO;
    if (gCameraSocket < 0 || gCameraSocketGeneration != generation) {
        camera_close_socket();
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) return NO;
        int one = 1;
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
        struct timeval timeout = {.tv_sec = 2, .tv_usec = 0};
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
        struct sockaddr_in address;
        memset(&address, 0, sizeof(address));
        address.sin_family = AF_INET;
        address.sin_port = htons(RCTL_CAMERA_INGEST_PORT);
        address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        if (connect(fd, (struct sockaddr *)&address, sizeof(address)) != 0) {
            close(fd);
            return NO;
        }
        gCameraSocket = fd;
        gCameraSocketGeneration = generation;

        NSString *owner = [NSBundle mainBundle].bundleIdentifier ?: [NSProcessInfo processInfo].processName ?: @"unknown";
        NSData *ownerData = [owner dataUsingEncoding:NSUTF8StringEncoding];
        rctl_camera_header hello = {
            htonl(RCTL_CAMERA_MAGIC), RCTL_CAMERA_VERSION, RCTL_CAMERA_MSG_HELLO,
            htons(0), htonl((uint32_t)ownerData.length), camera_hton64(0), camera_hton64(generation)
        };
        if (!camera_writev_two(fd, &hello, sizeof(hello), ownerData.bytes, ownerData.length)) {
            camera_close_socket();
            return NO;
        }
    }

    rctl_camera_header header = {
        htonl(RCTL_CAMERA_MAGIC), RCTL_CAMERA_VERSION, type, htons(flags), htonl(length),
        camera_hton64(pts_us), camera_hton64(generation)
    };
    if (!camera_writev_two(gCameraSocket, &header, sizeof(header), payload, length)) {
        camera_close_socket();
        return NO;
    }
    return YES;
}

static void camera_encoded(const uint8_t *data, size_t length, bool keyframe,
                           int64_t pts_us, void *context) {
    uint64_t generation = (uint64_t)(uintptr_t)context;
    if (!data || !length || length > RCTL_CAMERA_MAX_PAYLOAD) return;
    if (!atomic_load_explicit(&gCameraRunning, memory_order_acquire) ||
        generation != atomic_load_explicit(&gCameraActiveGeneration, memory_order_acquire)) {
        return;
    }
    int slotIdx = -1;
    for (int i = 0; i < 3; ++i) {
        if (!atomic_exchange_explicit(&gCameraSlots[i].busy, true, memory_order_acquire)) {
            slotIdx = i;
            break;
        }
    }
    if (slotIdx < 0) return;

    CameraFrameSlot *slot = &gCameraSlots[slotIdx];
    if (slot->cap < length) {
        size_t next = slot->cap ? slot->cap : 65536;
        while (next < length) next *= 2;
        uint8_t *resized = (uint8_t *)realloc(slot->buf, next);
        if (!resized) {
            atomic_store_explicit(&slot->busy, false, memory_order_release);
            return;
        }
        slot->buf = resized;
        slot->cap = next;
    }
    memcpy(slot->buf, data, length);
    slot->len = length;
    slot->generation = generation;
    slot->pts_us = pts_us > 0 ? (uint64_t)pts_us : 0;
    slot->keyframe = keyframe;
    atomic_store_explicit(&gCameraLastEncodedMs, camera_now_ms(), memory_order_release);

    dispatch_async(gCameraNetworkQueue, ^{
        if (atomic_load_explicit(&gCameraRunning, memory_order_acquire) &&
            slot->generation == atomic_load_explicit(&gCameraActiveGeneration, memory_order_acquire)) {
            if (camera_send_message(RCTL_CAMERA_MSG_VIDEO,
                                    slot->keyframe ? RCTL_CAMERA_FLAG_KEYFRAME : 0,
                                    slot->pts_us, slot->generation,
                                    slot->buf, (uint32_t)slot->len)) {
                atomic_store_explicit(&gCameraLastDeliveredMs, camera_now_ms(), memory_order_release);
            }
        }
        if (slot->cap > kCameraMaxRetainedSlotCap) {
            free(slot->buf);
            slot->buf = NULL;
            slot->cap = 0;
        }
        atomic_store_explicit(&slot->busy, false, memory_order_release);
    });
}

static void camera_capture_output(id self, SEL command, id output,
                                  CMSampleBufferRef sampleBuffer, id connection) {
    (void)self;
    (void)command;
    (void)output;
    (void)connection;
    if (!atomic_load_explicit(&gCameraRunning, memory_order_acquire) || !sampleBuffer) return;
    atomic_store_explicit(&gCameraLastSampleMs, camera_now_ms(), memory_order_release);
    CVPixelBufferRef pixel = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!pixel) return;
    int width = (int)CVPixelBufferGetWidth(pixel);
    int height = (int)CVPixelBufferGetHeight(pixel);
    if (width <= 0 || height <= 0) return;
    if (!gCameraEncoder || width != gCameraWidth || height != gCameraHeight) {
        if (gCameraEncoder) rctl_encoder_destroy(gCameraEncoder);
        gCameraWidth = width;
        gCameraHeight = height;
        gCameraEncoder = rctl_encoder_create(width, height, width, height,
            gCameraFPS, gCameraBitrate, camera_encoded,
            (void *)(uintptr_t)gCameraGeneration);
        if (!gCameraEncoder) return;
    }
    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
    CMTime scaled = CMTIME_IS_VALID(pts) ? CMTimeConvertScale(pts, 1000000, kCMTimeRoundingMethod_Default) : kCMTimeZero;
    int64_t minInterval = 1000000 / (gCameraFPS > 0 ? gCameraFPS : 10);
    if (gCameraLastEncodedPTS && scaled.value >= gCameraLastEncodedPTS &&
        scaled.value - gCameraLastEncodedPTS < minInterval) return;
    gCameraLastEncodedPTS = scaled.value;
    rctl_encoder_encode_pixel_buffer(gCameraEncoder, pixel, scaled.value);
}

static id camera_create_delegate(void) {
    static Class delegateClass;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class created = objc_allocateClassPair([NSObject class],
            "RCTLCameraFrameDelegate", 0);
        if (created && class_addMethod(created,
                @selector(captureOutput:didOutputSampleBuffer:fromConnection:),
                (IMP)camera_capture_output, "v@:@@@")) {
            objc_registerClassPair(created);
            delegateClass = created;
        } else {
            if (created) objc_disposeClassPair(created);
            delegateClass = objc_getClass("RCTLCameraFrameDelegate");
        }
    });
    return delegateClass ? [delegateClass new] : nil;
}

static id camera_device_for_position(Class deviceClass, int position) {
    NSArray *devices = ((id (*)(id, SEL, id))objc_msgSend)((id)deviceClass,
        NSSelectorFromString(@"devicesWithMediaType:"), @"vide");
    for (id device in devices) {
        long candidate = ((long (*)(id, SEL))objc_msgSend)(device, NSSelectorFromString(@"position"));
        if (candidate == position) return device;
    }
    return ((id (*)(id, SEL, id))objc_msgSend)((id)deviceClass,
        NSSelectorFromString(@"defaultDeviceWithMediaType:"), @"vide");
}

static void camera_configure_connection(id output) {
    id connection = ((id (*)(id, SEL, id))objc_msgSend)(output,
        NSSelectorFromString(@"connectionWithMediaType:"), @"vide");
    if (!connection) return;
    long orientation = atomic_load_explicit(&gCameraOrientation, memory_order_acquire);
    if (orientation >= 1 && orientation <= 4 &&
        ((BOOL (*)(id, SEL))objc_msgSend)(connection, NSSelectorFromString(@"isVideoOrientationSupported")))
        ((void (*)(id, SEL, long))objc_msgSend)(connection, NSSelectorFromString(@"setVideoOrientation:"), orientation);
    if (gCameraPosition == 2 &&
        ((BOOL (*)(id, SEL))objc_msgSend)(connection, NSSelectorFromString(@"isVideoMirroringSupported"))) {
        if ([connection respondsToSelector:NSSelectorFromString(@"setAutomaticallyAdjustsVideoMirroring:")])
            ((void (*)(id, SEL, BOOL))objc_msgSend)(connection,
                NSSelectorFromString(@"setAutomaticallyAdjustsVideoMirroring:"), NO);
        ((void (*)(id, SEL, BOOL))objc_msgSend)(connection, NSSelectorFromString(@"setVideoMirrored:"), YES);
    }
}

static void camera_stop_locked(void) {
    atomic_store_explicit(&gCameraRunning, false, memory_order_release);
    if (gCameraSession && [gCameraSession respondsToSelector:NSSelectorFromString(@"stopRunning")])
        ((void (*)(id, SEL))objc_msgSend)(gCameraSession, NSSelectorFromString(@"stopRunning"));
    if (gCameraOutput && [gCameraOutput respondsToSelector:NSSelectorFromString(@"setSampleBufferDelegate:queue:")])
        ((void (*)(id, SEL, id, dispatch_queue_t))objc_msgSend)(gCameraOutput,
            NSSelectorFromString(@"setSampleBufferDelegate:queue:"), nil, NULL);
    if (gCameraEncoder) rctl_encoder_destroy(gCameraEncoder);
    gCameraEncoder = NULL;
    gCameraSession = nil;
    gCameraOutput = nil;
    gCameraDelegate = nil;
    gCameraLastEncodedPTS = 0;
    atomic_store_explicit(&gCameraLastSampleMs, 0, memory_order_relaxed);
    atomic_store_explicit(&gCameraLastEncodedMs, 0, memory_order_relaxed);
    atomic_store_explicit(&gCameraLastDeliveredMs, 0, memory_order_relaxed);
    camera_set_tcc_active(NO);
    camera_set_idle_timer_disabled(NO);
    dispatch_async(gCameraNetworkQueue, ^{
        camera_close_socket();
        if (!atomic_load_explicit(&gCameraRunning, memory_order_acquire)) {
            for (int i = 0; i < 3; ++i) {
                if (!atomic_exchange_explicit(&gCameraSlots[i].busy, true, memory_order_acquire)) {
                    if (!atomic_load_explicit(&gCameraRunning, memory_order_acquire)) {
                        free(gCameraSlots[i].buf);
                        gCameraSlots[i].buf = NULL;
                        gCameraSlots[i].cap = 0;
                        gCameraSlots[i].len = 0;
                    }
                    atomic_store_explicit(&gCameraSlots[i].busy, false, memory_order_release);
                }
            }
        }
    });
    atomic_store_explicit(&gCameraStoppedGeneration, gCameraGeneration, memory_order_release);
}

static BOOL camera_start_locked(void) {
    camera_stop_locked();
    camera_set_tcc_active(YES);
    static dispatch_once_t avfOnce;
    dispatch_once(&avfOnce, ^{
        dlopen("/System/Library/Frameworks/AVFoundation.framework/AVFoundation", RTLD_LAZY);
    });
    __block BOOL ready = NO;
    do {
        Class deviceClass = NSClassFromString(@"AVCaptureDevice");
        Class inputClass = NSClassFromString(@"AVCaptureDeviceInput");
        Class sessionClass = NSClassFromString(@"AVCaptureSession");
        Class outputClass = NSClassFromString(@"AVCaptureVideoDataOutput");
        if (!deviceClass || !inputClass || !sessionClass || !outputClass) break;

        id device = camera_device_for_position(deviceClass, gCameraPosition);
        if (!device) break;
        NSError *configurationError = nil;
        BOOL locked = ((BOOL (*)(id, SEL, NSError **))objc_msgSend)(device,
            NSSelectorFromString(@"lockForConfiguration:"), &configurationError);
        if (locked) {
            CMTime frameDuration = CMTimeMake(1, gCameraFPS > 0 ? gCameraFPS : 10);
            if ([device respondsToSelector:NSSelectorFromString(@"setActiveVideoMinFrameDuration:")])
                ((void (*)(id, SEL, CMTime))objc_msgSend)(device,
                    NSSelectorFromString(@"setActiveVideoMinFrameDuration:"), frameDuration);
            if ([device respondsToSelector:NSSelectorFromString(@"setActiveVideoMaxFrameDuration:")])
                ((void (*)(id, SEL, CMTime))objc_msgSend)(device,
                    NSSelectorFromString(@"setActiveVideoMaxFrameDuration:"), frameDuration);
            ((void (*)(id, SEL))objc_msgSend)(device, NSSelectorFromString(@"unlockForConfiguration"));
        }
        NSError *error = nil;
        id input = ((id (*)(id, SEL, id, NSError **))objc_msgSend)((id)inputClass,
            NSSelectorFromString(@"deviceInputWithDevice:error:"), device, &error);
        if (!input) break;
        id session = ((id (*)(id, SEL))objc_msgSend)(((id (*)(id, SEL))objc_msgSend)(
            (id)sessionClass, NSSelectorFromString(@"alloc")), NSSelectorFromString(@"init"));
        ((void (*)(id, SEL, id))objc_msgSend)(session, NSSelectorFromString(@"setSessionPreset:"),
            @"AVCaptureSessionPreset640x480");
        if (!((BOOL (*)(id, SEL, id))objc_msgSend)(session, NSSelectorFromString(@"canAddInput:"), input)) break;
        ((void (*)(id, SEL, id))objc_msgSend)(session, NSSelectorFromString(@"addInput:"), input);

        id output = ((id (*)(id, SEL))objc_msgSend)(((id (*)(id, SEL))objc_msgSend)(
            (id)outputClass, NSSelectorFromString(@"alloc")), NSSelectorFromString(@"init"));
        ((void (*)(id, SEL, BOOL))objc_msgSend)(output,
            NSSelectorFromString(@"setAlwaysDiscardsLateVideoFrames:"), YES);
        NSDictionary *settings = @{(__bridge id)kCVPixelBufferPixelFormatTypeKey:
            @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)};
        ((void (*)(id, SEL, id))objc_msgSend)(output, NSSelectorFromString(@"setVideoSettings:"), settings);
        if (!((BOOL (*)(id, SEL, id))objc_msgSend)(session, NSSelectorFromString(@"canAddOutput:"), output)) break;
        ((void (*)(id, SEL, id))objc_msgSend)(session, NSSelectorFromString(@"addOutput:"), output);

        gCameraDelegate = camera_create_delegate();
        if (!gCameraDelegate) break;
        ((void (*)(id, SEL, id, dispatch_queue_t))objc_msgSend)(output,
            NSSelectorFromString(@"setSampleBufferDelegate:queue:"), gCameraDelegate, gCameraQueue);
        gCameraSession = session;
        gCameraOutput = output;
        camera_configure_connection(output);
        uint64_t now = camera_now_ms();
        atomic_store_explicit(&gCameraLastSampleMs, now, memory_order_release);
        atomic_store_explicit(&gCameraLastEncodedMs, now, memory_order_release);
        atomic_store_explicit(&gCameraLastDeliveredMs, now, memory_order_release);
        atomic_store_explicit(&gCameraActiveGeneration, gCameraGeneration, memory_order_release);
        if (atomic_load_explicit(&gCameraStoppedGeneration, memory_order_acquire) >= gCameraGeneration)
            atomic_store_explicit(&gCameraStoppedGeneration, 0, memory_order_release);
        atomic_store_explicit(&gCameraRunning, true, memory_order_release);
        camera_set_idle_timer_disabled(YES);
        ((void (*)(id, SEL))objc_msgSend)(session, NSSelectorFromString(@"startRunning"));
        ready = ((BOOL (*)(id, SEL))objc_msgSend)(session, NSSelectorFromString(@"isRunning"));
    } while (0);
    if (!ready) camera_stop_locked();
    return ready;
}

static NSDictionary *camera_fetch_state(void) {
    static dispatch_once_t identityOnce;
    dispatch_once(&identityOnce, ^{
        unsigned char bytes[16];
        arc4random_buf(bytes, sizeof(bytes));
        for (unsigned i = 0; i < 16; i++) snprintf(gCameraAgentIdentity + 2 * i, 3, "%02x", bytes[i]);
    });
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return nil;
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    struct timeval timeout = {.tv_sec = 2, .tv_usec = 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
    struct sockaddr_in address;
    memset(&address, 0, sizeof(address));
    address.sin_family = AF_INET;
    address.sin_port = htons(8080);
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (connect(fd, (struct sockaddr *)&address, sizeof(address)) != 0) {
        close(fd);
        return nil;
    }
    char request[256];
    int reqLen = snprintf(request, sizeof(request),
                          "GET /v1/cam_agent_state?agent=%s&stopped=%llu&pid=%d HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n",
                          gCameraAgentIdentity,
                          (unsigned long long)atomic_load_explicit(&gCameraStoppedGeneration, memory_order_acquire),
                          getpid());
    if (reqLen <= 0 || (size_t)reqLen >= sizeof(request) || !camera_write_full(fd, request, (size_t)reqLen)) {
        close(fd);
        return nil;
    }
    uint8_t raw[8192];
    size_t total = 0;
    while (total < sizeof(raw)) {
        ssize_t count = read(fd, raw + total, sizeof(raw) - total);
        if (count < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (count == 0) break;
        total += (size_t)count;
    }
    close(fd);
    const uint8_t *sep = (const uint8_t *)memmem(raw, total, "\r\n\r\n", 4);
    if (!sep) return nil;
    const uint8_t *bodyPtr = sep + 4;
    size_t bodyLen = total - (size_t)(bodyPtr - raw);
    if (!bodyLen) return nil;
    NSData *body = [NSData dataWithBytesNoCopy:(void *)bodyPtr length:bodyLen freeWhenDone:NO];
    id json = [NSJSONSerialization JSONObjectWithData:body options:0 error:nil];
    return [json isKindOfClass:[NSDictionary class]] ? json : nil;
}

void rctl_camera_agent_sync(void) {
    if (atomic_exchange_explicit(&gCameraSyncInFlight, true, memory_order_acq_rel)) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSDictionary *state = camera_fetch_state();
        dispatch_async(gCameraQueue, ^{
            @try {
                BOOL foreground = atomic_load_explicit(&gCameraAppActive, memory_order_acquire);
                BOOL enabled = [state[@"enabled"] boolValue] && foreground;
                uint64_t generation = [state[@"generation"] unsignedLongLongValue];
                int position = [state[@"position"] isEqual:@"front"] ? 2 : 1;
                int fps = [state[@"fps"] intValue];
                int bitrate = [state[@"bitrate"] intValue];
                BOOL changed = generation != gCameraGeneration || position != gCameraPosition ||
                               fps != gCameraFPS || bitrate != gCameraBitrate;
                if (atomic_load_explicit(&gCameraRunning, memory_order_acquire)) {
                    BOOL sessionRunning = gCameraSession &&
                        ((BOOL (*)(id, SEL))objc_msgSend)(gCameraSession,
                            NSSelectorFromString(@"isRunning"));
                    uint64_t now = camera_now_ms();
                    uint64_t sample = atomic_load_explicit(&gCameraLastSampleMs, memory_order_acquire);
                    uint64_t encoded = atomic_load_explicit(&gCameraLastEncodedMs, memory_order_acquire);
                    uint64_t delivered = atomic_load_explicit(&gCameraLastDeliveredMs, memory_order_acquire);
                    uint64_t sampleAge = (sample && now > sample) ? (now - sample) : 0;
                    uint64_t encodedAge = (encoded && now > encoded) ? (now - encoded) : 0;
                    uint64_t deliveredAge = (delivered && now > delivered) ? (now - delivered) : 0;
                    BOOL stalled = !sessionRunning || !sample || !encoded || !delivered ||
                        sampleAge > 4000 || encodedAge > 5000 || deliveredAge > 7000;
                    if (stalled) {
                        NSLog(@"[rctl-camera] restarting stalled pipeline running=%d sample=%llums encoded=%llums delivered=%llums",
                              sessionRunning,
                              (unsigned long long)sampleAge,
                              (unsigned long long)encodedAge,
                              (unsigned long long)deliveredAge);
                        camera_stop_locked();
                    }
                }
                if (!enabled) {
                    if (atomic_load_explicit(&gCameraRunning, memory_order_acquire)) camera_stop_locked();
                    // A registered response that never started is retired too.
                    if ([state[@"enabled"] boolValue] && generation)
                        atomic_store_explicit(&gCameraStoppedGeneration, generation, memory_order_release);
                    return;
                }
                if (!atomic_load_explicit(&gCameraRunning, memory_order_acquire) || changed) {
                    gCameraGeneration = generation;
                    gCameraPosition = position;
                    gCameraFPS = fps > 0 ? fps : 10;
                    gCameraBitrate = bitrate > 0 ? bitrate : 1500000;
                    camera_start_locked();
                }
            } @finally {
                atomic_store_explicit(&gCameraSyncInFlight, false, memory_order_release);
            }
        });
    });
}

static void camera_darwin_sync(CFNotificationCenterRef center, void *observer,
                               CFStringRef name, const void *object, CFDictionaryRef info) {
    (void)center; (void)observer; (void)name; (void)object; (void)info;
    rctl_camera_agent_sync();
}

static void camera_darwin_keyframe(CFNotificationCenterRef center, void *observer,
                                   CFStringRef name, const void *object, CFDictionaryRef info) {
    (void)center; (void)observer; (void)name; (void)object; (void)info;
    dispatch_async(gCameraQueue, ^{ if (gCameraEncoder) rctl_encoder_request_keyframe(gCameraEncoder); });
}

static void camera_refresh_ui_state_on_main(void) {
    UIApplication *application = [UIApplication sharedApplication];
    BOOL active = application && application.applicationState == UIApplicationStateActive;
    atomic_store_explicit(&gCameraAppActive, active, memory_order_release);
    if (application) {
        long o = application.statusBarOrientation;
        if (o >= 1 && o <= 4) atomic_store_explicit(&gCameraOrientation, o, memory_order_release);
    }
}

void rctl_camera_agent_initialize(rctl_camera_tcc_callback tcc_callback) {
    NSString *process = [NSProcessInfo processInfo].processName;
    if ([process isEqualToString:@"SpringBoard"]) return;
    gCameraTCCCallback = tcc_callback;
    gCameraQueue = dispatch_queue_create("com.greatlove.rctl.camera.capture", DISPATCH_QUEUE_SERIAL);
    gCameraNetworkQueue = dispatch_queue_create("com.greatlove.rctl.camera.network", DISPATCH_QUEUE_SERIAL);
    atomic_store(&gCameraSyncInFlight, false);
    atomic_store(&gCameraAppActive, false);

    dispatch_async(dispatch_get_main_queue(), ^{
        camera_refresh_ui_state_on_main();
        if (atomic_load_explicit(&gCameraAppActive, memory_order_acquire)) rctl_camera_agent_sync();
    });

    NSNotificationCenter *notifications = [NSNotificationCenter defaultCenter];
    [notifications addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        (void)note;
        camera_refresh_ui_state_on_main();
        rctl_camera_agent_sync();
    }];
    [notifications addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        (void)note;
        atomic_store_explicit(&gCameraAppActive, false, memory_order_release);
        dispatch_async(gCameraQueue, ^{ if (atomic_load_explicit(&gCameraRunning, memory_order_acquire)) camera_stop_locked(); });
    }];
    [notifications addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        (void)note;
        atomic_store_explicit(&gCameraAppActive, false, memory_order_release);
        dispatch_async(gCameraQueue, ^{ if (atomic_load_explicit(&gCameraRunning, memory_order_acquire)) camera_stop_locked(); });
    }];
    [notifications addObserverForName:UIApplicationDidChangeStatusBarOrientationNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        (void)note;
        camera_refresh_ui_state_on_main();
        dispatch_async(gCameraQueue, ^{
            if (atomic_load_explicit(&gCameraRunning, memory_order_acquire)) camera_start_locked();
        });
    }];

    CFNotificationCenterRef darwin = CFNotificationCenterGetDarwinNotifyCenter();
    CFNotificationCenterAddObserver(darwin, NULL, camera_darwin_sync,
        CFSTR("com.greatlove.rctl.cam.sync"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(darwin, NULL, camera_darwin_keyframe,
        CFSTR("com.greatlove.rctl.cam.keyframe"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    gCameraStateTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
        dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    dispatch_source_set_timer(gCameraStateTimer,
        dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), 5 * NSEC_PER_SEC,
        500 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(gCameraStateTimer, ^{
        if (atomic_load_explicit(&gCameraAppActive, memory_order_acquire) ||
            atomic_load_explicit(&gCameraRunning, memory_order_acquire)) {
            rctl_camera_agent_sync();
        }
    });
    dispatch_resume(gCameraStateTimer);
}
