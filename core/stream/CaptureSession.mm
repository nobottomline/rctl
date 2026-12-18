// CaptureSession.mm — drives capture + encode on a timer.

#import "stream/CaptureSession.h"
#import "capture/ScreenCapture.h"
#import <Foundation/Foundation.h>
#import <stdatomic.h>
#import <stdio.h>
#import <stdlib.h>
#import <time.h>
#include <new>

struct rctl_session {
    rctl_capture *capture = NULL;
    rctl_encoder *enc = NULL;
    dispatch_queue_t queue = nil;
    dispatch_source_t timer = nil;
    int64_t startUs = 0;
    int64_t frames = 0;
    int undimStride = 450;
};

static int64_t now_us(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000000 + ts.tv_nsec / 1000;
}

// One PTS base for the whole process, set on the first session and never reset.
// Each (re)started session continues this timeline instead of restarting at 0, so
// the encode/RTP timestamps stay monotonic across a stop/start (e.g. the camera
// pause). A reset PTS makes a live WebRTC RTP track see time run backwards and
// freezes the video until the page is reloaded.
static _Atomic int64_t gPtsBaseUs = 0;

rctl_session *rctl_session_start(int fps, int bitrate, double scale, rctl_nal_cb cb, void *ctx) {
    if (fps <= 0) fps = 30;
    if (scale <= 0 || scale > 1.0) scale = 1.0;
    rctl_capture_wake_display();

    // Capture full screen at native resolution; the encoder GPU-downscales.
    size_t w = 0, h = 0;
    rctl_capture *capture = rctl_capture_create(&w, &h);
    if (!capture) { fprintf(stderr, "[session] no surface\n"); return NULL; }

    int dstW = (int)(((size_t)(w * scale)) & ~1UL);
    int dstH = (int)(((size_t)(h * scale)) & ~1UL);
    if (dstW < 2) dstW = 2;
    if (dstH < 2) dstH = 2;
    rctl_encoder *enc = rctl_encoder_create((int)w, (int)h, dstW, dstH, fps, bitrate, cb, ctx);
    if (!enc) { rctl_capture_destroy(capture); return NULL; }

    rctl_session *s = new (std::nothrow) rctl_session();
    if (!s) { rctl_encoder_destroy(enc); rctl_capture_destroy(capture); return NULL; }
    s->capture = capture;
    s->enc = enc;
    s->undimStride = fps * 15;
    if (s->undimStride < 15) s->undimStride = 15;
    int64_t expectedBase = 0;
    int64_t currentBase = now_us();
    if (atomic_compare_exchange_strong(&gPtsBaseUs, &expectedBase, currentBase)) {
        s->startUs = currentBase;
    } else {
        s->startUs = expectedBase; // continue the PTS timeline, don't reset it (RTP continuity)
    }
    s->queue = dispatch_queue_create("com.greatlove.rctl.capture", DISPATCH_QUEUE_SERIAL);
    s->timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, s->queue);
    if (!s->queue || !s->timer) {
        rctl_session_stop(s);
        return NULL;
    }

    uint64_t interval = NSEC_PER_SEC / (uint64_t)fps;
    dispatch_source_set_timer(s->timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)interval),
                              interval, interval / 10);
    dispatch_source_set_event_handler(s->timer, ^{
        IOSurfaceRef surface = rctl_capture_render(s->capture);
        if (surface) rctl_encoder_encode(s->enc, surface, now_us() - s->startUs);
        if ((s->frames % s->undimStride) == 0) rctl_capture_undim(); // keep the screen on (~every 15s)
        s->frames++;
    });
    dispatch_resume(s->timer);

    fprintf(stderr, "[session] started %zux%zu @%dfps\n", w, h, fps);
    return s;
}

void rctl_session_set_bitrate(rctl_session *s, int bitrate_bps) {
    if (s && s->enc) rctl_encoder_set_bitrate(s->enc, bitrate_bps);
}

void rctl_session_request_keyframe(rctl_session *s) {
    if (s && s->enc) rctl_encoder_request_keyframe(s->enc);
}

int rctl_session_snapshot_png(rctl_session *s, const char *path) {
    if (!s || !s->queue || !s->capture || !path) return -1;
    // Run on the capture queue: serialized with the render+encode loop, so the
    // grab never races the render server. Render one fresh native-res frame, then
    // encode it losslessly. The PNG pass briefly pauses the stream -- acceptable
    // for an occasional screenshot, and the device user's UI is never blocked.
    __block int rc = -1;
    dispatch_sync(s->queue, ^{
        IOSurfaceRef surface = rctl_capture_render(s->capture);
        rc = rctl_surface_to_png(surface, path);
    });
    return rc;
}

void rctl_session_stop(rctl_session *s) {
    if (!s) return;
    if (s->timer) {
        dispatch_source_cancel(s->timer);
        if (s->queue) dispatch_sync(s->queue, ^{}); // drain any in-flight encode before destroying VT/IOSurface
        s->timer = nil;
    }
    if (s->enc) { rctl_encoder_destroy(s->enc); s->enc = NULL; }
    if (s->capture) { rctl_capture_destroy(s->capture); s->capture = NULL; }
    s->queue = nil;
    fprintf(stderr, "[session] stopped after %lld frames\n", (long long)s->frames);
    delete s;
}
