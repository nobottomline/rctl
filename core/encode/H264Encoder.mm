// H264Encoder.mm — VideoToolbox hardware H.264 encoder.
//
// Input: BGRA IOSurface frames. Output: Annex-B access units (start-code framed),
// with SPS/PPS prepended on each keyframe so the stream is self-contained.

#import "encode/H264Encoder.h"
#import "encode/AnnexB.h"
#import <VideoToolbox/VideoToolbox.h>
#import <VideoToolbox/VTPixelTransferProperties.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <pthread.h>
#import <stdatomic.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>

// VTPixelTransferSession.h is missing from the stripped iOS SDK; declare what we use.
// The symbols live in VideoToolbox.framework, so linking resolves them.
#if TARGET_OS_IPHONE
typedef struct OpaqueVTPixelTransferSession *VTPixelTransferSessionRef;
extern "C" {
OSStatus VTPixelTransferSessionCreate(CFAllocatorRef allocator, VTPixelTransferSessionRef *out);
OSStatus VTPixelTransferSessionTransferImage(VTPixelTransferSessionRef session,
                                             CVPixelBufferRef src, CVPixelBufferRef dst);
void VTPixelTransferSessionInvalidate(VTPixelTransferSessionRef session);
}
#endif

struct rctl_encoder {
    VTCompressionSessionRef session;
    VTPixelTransferSessionRef transfer; // GPU scaler (NULL if no scaling)
    CVPixelBufferPoolRef pool;          // dest buffers (NULL if no scaling)
    rctl_nal_cb cb;
    void *ctx;
    int srcW, srcH, dstW, dstH;
    int fps;
    bool transfer_warned;               // log VTPixelTransfer/pool fallback once per session
    _Atomic int nal_header_len;         // cached AVCC NAL length size (4 for VideoToolbox H.264)
    _Atomic int target_bitrate;         // updated lock-free by rctl_encoder_set_bitrate
    _Atomic bool bitrate_dirty;         // applied on the encode thread (no UAF vs rebuild)
    _Atomic bool apply_rate_limits;     // set once rctl_encoder_set_bitrate is invoked
    _Atomic int force_keyframe;         // set by rctl_encoder_request_keyframe; consumed in encode
    _Atomic uint64_t frames_in;
    _Atomic uint64_t frames_out;        // stall watchdog (a mediaserverd restart kills the session silently)
    pthread_mutex_t out_lock;           // guards reusable Annex-B & non-contiguous scratch buffers
    rctl_annexb_buf out_buf;
    rctl_annexb_buf scratch_buf;
};

static CFDictionaryRef force_keyframe_props(void) {
    static CFDictionaryRef dict = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const void *k = kVTEncodeFrameOptionKey_ForceKeyFrame;
        const void *v = kCFBooleanTrue;
        dict = CFDictionaryCreate(kCFAllocatorDefault, &k, &v, 1,
                                  &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    });
    return dict;
}

static void emit_annexb(rctl_encoder *e, CMSampleBufferRef sb, bool keyframe) {
    const uint8_t *psPtrs[8];
    size_t psSizes[8];
    size_t psCount = 0;
    int cachedHdrLen = atomic_load_explicit(&e->nal_header_len, memory_order_relaxed);
    int nalHeaderLen = cachedHdrLen ? cachedHdrLen : 4;

    if (keyframe || !cachedHdrLen) {
        CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(sb);
        if (fmt) {
            size_t count = 0;
            int hdrLen = 4;
            if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, 0, NULL, NULL, &count, &hdrLen) == noErr) {
                if (hdrLen != 4 && hdrLen != 2 && hdrLen != 1) hdrLen = 4;
                nalHeaderLen = hdrLen;
                atomic_store_explicit(&e->nal_header_len, hdrLen, memory_order_relaxed);
                if (keyframe) {
                    if (count > 8) count = 8;
                    for (size_t i = 0; i < count; i++) {
                        const uint8_t *ps = NULL;
                        size_t psSize = 0;
                        if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, i, &ps, &psSize, NULL, NULL) == noErr &&
                            ps && psSize) {
                            psPtrs[psCount] = ps;
                            psSizes[psCount] = psSize;
                            psCount++;
                        }
                    }
                }
            }
        }
    }

    CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
    if (!bb) return;

    pthread_mutex_lock(&e->out_lock);
    const uint8_t *avcc = NULL;
    size_t total = 0;
    bool ok = true;

    size_t lengthAtOffset = 0;
    char *data = NULL;
    OSStatus ptrStatus = CMBlockBufferGetDataPointer(bb, 0, &lengthAtOffset, &total, &data);
    if (ptrStatus == noErr && data && lengthAtOffset == total) {
        avcc = (const uint8_t *)data;
    } else {
        total = CMBlockBufferGetDataLength(bb);
        if (total > 0) {
            if (rctl_annexb_buf_reserve(&e->scratch_buf, total) &&
                CMBlockBufferCopyDataBytes(bb, 0, total, e->scratch_buf.data) == noErr) {
                avcc = e->scratch_buf.data;
            } else {
                ok = false;
            }
        }
    }

    if (ok) {
        ok = rctl_annexb_pack(&e->out_buf, psPtrs, psSizes, psCount, avcc, total, nalHeaderLen);
    }

    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sb);
    CMTime ptsScaled = CMTIME_IS_VALID(pts) ? CMTimeConvertScale(pts, 1000000, kCMTimeRoundingMethod_Default)
                                            : kCMTimeZero;
    int64_t pts_us = ptsScaled.value;
    // An allocation failure mid-frame would leave a NAL hole in an otherwise
    // decodable stream; drop the frame instead of shipping the corruption, and
    // request an IDR keyframe so subsequent P-frames do not reference it.
    if (!ok) {
        rctl_encoder_request_keyframe(e);
    } else if (e->cb && e->out_buf.data && e->out_buf.len) {
        e->cb(e->out_buf.data, e->out_buf.len, keyframe, pts_us, e->ctx);
    }
    rctl_annexb_buf_trim(&e->out_buf);
    rctl_annexb_buf_trim(&e->scratch_buf);
    pthread_mutex_unlock(&e->out_lock);
}

static void output_cb(void *refcon, void *src, OSStatus status,
                      VTEncodeInfoFlags flags, CMSampleBufferRef sb) {
    (void)src;
    (void)flags;
    if (status != noErr || !sb || !CMSampleBufferDataIsReady(sb)) {
        if (status != noErr) fprintf(stderr, "[enc] output status=%d\n", (int)status);
        return;
    }
    rctl_encoder *e = (rctl_encoder *)refcon;
    atomic_fetch_add_explicit(&e->frames_out, 1, memory_order_relaxed);
    bool keyframe = true;
    CFArrayRef att = CMSampleBufferGetSampleAttachmentsArray(sb, false);
    if (att && CFArrayGetCount(att)) {
        CFDictionaryRef d = (CFDictionaryRef)CFArrayGetValueAtIndex(att, 0);
        CFBooleanRef notSync = NULL;
        if (d && CFDictionaryGetValueIfPresent(d, kCMSampleAttachmentKey_NotSync, (const void **)&notSync) &&
            notSync && CFBooleanGetValue(notSync)) {
            keyframe = false;
        }
    }
    emit_annexb(e, sb, keyframe);
}

static void set_int(VTCompressionSessionRef s, CFStringRef key, int v) {
    CFNumberRef n = CFNumberCreate(NULL, kCFNumberIntType, &v);
    if (!n) return;
    VTSessionSetProperty(s, key, n);
    CFRelease(n);
}

static void apply_bitrate(VTCompressionSessionRef s, int bitrate_bps) {
    if (!s || bitrate_bps < 100000) return;
    set_int(s, kVTCompressionPropertyKey_AverageBitRate, bitrate_bps);
    // Hard cap on short bursts (~1.5x average over 1s) so a single large IDR
    // cannot blow the link budget. DataRateLimits is [bytes, seconds].
    int capBytes = (int)((double)bitrate_bps / 8.0 * 1.5);
    CFNumberRef bytesNum = CFNumberCreate(NULL, kCFNumberIntType, &capBytes);
    double oneSec = 1.0;
    CFNumberRef secNum = CFNumberCreate(NULL, kCFNumberDoubleType, &oneSec);
    if (bytesNum && secNum) {
        const void *vals[2] = { bytesNum, secNum };
        CFArrayRef limits = CFArrayCreate(NULL, vals, 2, &kCFTypeArrayCallBacks);
        if (limits) {
            VTSessionSetProperty(s, kVTCompressionPropertyKey_DataRateLimits, limits);
            CFRelease(limits);
        }
    }
    if (bytesNum) CFRelease(bytesNum);
    if (secNum) CFRelease(secNum);
}

static void free_sessions(rctl_encoder *e) {
    if (e->session) { VTCompressionSessionInvalidate(e->session); CFRelease(e->session); e->session = NULL; }
    if (e->transfer) { VTPixelTransferSessionInvalidate(e->transfer); CFRelease(e->transfer); e->transfer = NULL; }
    if (e->pool) { CFRelease(e->pool); e->pool = NULL; }
}

// (Re)build the VideoToolbox session + GPU scaler from the stored params. Used on
// create AND to self-heal after the session dies: enabling system-audio capture
// restarts mediaserverd, and the H.264 hardware encoder lives in mediaserverd too,
// so its session is invalidated and every EncodeFrame then fails. Silent on failure
// (the caller decides whether to log / retry next frame). Returns noErr on success.
static OSStatus configure_session(rctl_encoder *e) {
    free_sessions(e); // start clean (also covers a rebuild)
    e->transfer_warned = false;
    atomic_store_explicit(&e->nal_header_len, 0, memory_order_relaxed);
    OSStatus s = VTCompressionSessionCreate(NULL, e->dstW, e->dstH, kCMVideoCodecType_H264,
                                            NULL, NULL, NULL, output_cb, e, &e->session);
    if (s != noErr || !e->session) { e->session = NULL; return s != noErr ? s : -1; }

    // GPU scaler + dest pool, only when downscaling.
    if (e->dstW != e->srcW || e->dstH != e->srcH) {
        if (VTPixelTransferSessionCreate(NULL, &e->transfer) == noErr) {
            VTSessionSetProperty((VTSessionRef)e->transfer, kVTPixelTransferPropertyKey_ScalingMode,
                                 kVTScalingMode_Normal);
        }
        NSDictionary *attrs = @{
            (__bridge id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
            (__bridge id)kCVPixelBufferWidthKey:           @(e->dstW),
            (__bridge id)kCVPixelBufferHeightKey:          @(e->dstH),
            (__bridge id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        };
        CVPixelBufferPoolCreate(NULL, NULL, (__bridge CFDictionaryRef)attrs, &e->pool);
    }
    VTSessionSetProperty(e->session, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
    VTSessionSetProperty(e->session, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
    set_int(e->session, kVTCompressionPropertyKey_MaxFrameDelayCount, 0); // emit each frame ASAP (low latency)
    // The WebRTC offer advertises Constrained Baseline. Keep the encoded
    // bitstream in the Baseline family as well: native receivers may reject
    // High/CABAC frames even though browsers often tolerate that mismatch.
    VTSessionSetProperty(e->session, kVTCompressionPropertyKey_ProfileLevel,
                         kVTProfileLevel_H264_Baseline_AutoLevel);
    VTSessionSetProperty(e->session, kVTCompressionPropertyKey_H264EntropyMode,
                         kVTH264EntropyMode_CAVLC);
    // Downscaling = the remote (WebRTC) profile: NACK + PLI recover from loss and
    // the browser pulls a keyframe on join, so use a long GOP. A periodic
    // full-intra frame is large and briefly saturates the uplink -- a visible
    // freeze every GOP -- so stretching it from 2s to ~10s removes most of them
    // (PLI still gives instant recovery when actually needed). Full-res = the LAN
    // path, which keeps the short GOP to bound new-subscriber join corruption.
    int keyint = (e->dstW != e->srcW || e->dstH != e->srcH) ? e->fps * 10 : e->fps * 2;
    set_int(e->session, kVTCompressionPropertyKey_MaxKeyFrameInterval, keyint);
    (void)atomic_exchange_explicit(&e->bitrate_dirty, false, memory_order_acq_rel);
    int bitrate = atomic_load_explicit(&e->target_bitrate, memory_order_acquire);
    if (atomic_load_explicit(&e->apply_rate_limits, memory_order_acquire)) {
        apply_bitrate(e->session, bitrate);
    } else {
        set_int(e->session, kVTCompressionPropertyKey_AverageBitRate, bitrate);
    }
    set_int(e->session, kVTCompressionPropertyKey_ExpectedFrameRate, e->fps);
    VTCompressionSessionPrepareToEncodeFrames(e->session);
    return noErr;
}

rctl_encoder *rctl_encoder_create(int srcW, int srcH, int dstW, int dstH,
                                  int fps, int bitrate, rctl_nal_cb cb, void *ctx) {
    if (srcW <= 0 || srcH <= 0 || dstW <= 0 || dstH <= 0) return NULL;
    if (fps <= 0) fps = 30;
    if (bitrate < 100000) bitrate = 100000;
    rctl_encoder *e = (rctl_encoder *)calloc(1, sizeof(rctl_encoder));
    // The encoder runs inside SpringBoard (screen capture) and the camera app
    // agent; both callers already handle a NULL encoder (session teardown,
    // retry on the next frame), so allocation failure must degrade instead of
    // respringing the system.
    if (!e) return NULL;
    if (pthread_mutex_init(&e->out_lock, NULL) != 0) {
        free(e);
        return NULL;
    }
    e->cb = cb; e->ctx = ctx;
    e->srcW = srcW; e->srcH = srcH; e->dstW = dstW; e->dstH = dstH;
    e->fps = fps;
    atomic_init(&e->target_bitrate, bitrate);
    atomic_init(&e->bitrate_dirty, false);
    atomic_init(&e->apply_rate_limits, false);
    atomic_init(&e->force_keyframe, 0);
    atomic_init(&e->frames_in, 0);
    atomic_init(&e->frames_out, 0);

    OSStatus s = configure_session(e);
    if (s != noErr || !e->session) {
        fprintf(stderr, "[enc] VTCompressionSessionCreate failed %d\n", (int)s);
        free_sessions(e);
        pthread_mutex_destroy(&e->out_lock);
        free(e);
        return NULL;
    }
    fprintf(stderr, "[enc] H.264 %dx%d -> %dx%d @%dfps %dbps ready\n",
            srcW, srcH, dstW, dstH, fps, bitrate);
    return e;
}

void rctl_encoder_encode_pixel_buffer(rctl_encoder *e, CVPixelBufferRef src, int64_t pts_us) {
    if (!e || !src) return;
    // Self-heal a lost session (mediaserverd restarted/crashed -- e.g. enabling the
    // system-audio tweak). Silent retry each frame until the service is back; the
    // fresh session emits an IDR, so the video self-recovers within a few frames.
    if (!e->session) {
        if (configure_session(e) != noErr || !e->session) return;
        atomic_store_explicit(&e->frames_in, 0, memory_order_relaxed);
        atomic_store_explicit(&e->frames_out, 0, memory_order_relaxed);
        fprintf(stderr, "[enc] H.264 session rebuilt after loss\n");
    }

    if (atomic_exchange_explicit(&e->bitrate_dirty, false, memory_order_acq_rel)) {
        apply_bitrate(e->session, atomic_load_explicit(&e->target_bitrate, memory_order_relaxed));
    }

    CVPixelBufferRef frame = src; // what we hand to the encoder
    CVPixelBufferRef scaled = NULL;
    if (e->transfer && e->pool) {
        CVReturn poolErr = CVPixelBufferPoolCreatePixelBuffer(NULL, e->pool, &scaled);
        if (poolErr == kCVReturnSuccess && scaled) {
            OSStatus xferErr = VTPixelTransferSessionTransferImage(e->transfer, src, scaled);
            if (xferErr == noErr) {
                frame = scaled;
            } else {
                if (!e->transfer_warned) {
                    fprintf(stderr, "[enc] VTPixelTransfer failed %d; falling back to internal VT scaling\n", (int)xferErr);
                    e->transfer_warned = true;
                }
                CVPixelBufferRelease(scaled);
                scaled = NULL;
            }
        } else {
            if (!e->transfer_warned) {
                fprintf(stderr, "[enc] CVPixelBufferPoolCreatePixelBuffer failed %d; falling back to internal VT scaling\n", (int)poolErr);
                e->transfer_warned = true;
            }
            if (scaled) { CVPixelBufferRelease(scaled); scaled = NULL; }
        }
    }

    CMTime pts = CMTimeMake(pts_us, 1000000);
    VTEncodeInfoFlags flags = 0;
    CFDictionaryRef frameProps = NULL;
    if (atomic_exchange_explicit(&e->force_keyframe, 0, memory_order_acq_rel)) {
        frameProps = force_keyframe_props();
    }
    OSStatus s = VTCompressionSessionEncodeFrame(e->session, frame, pts, kCMTimeInvalid, frameProps, NULL, &flags);
    // EncodeFrame is async: a session killed by a mediaserverd restart often keeps
    // returning noErr while output_cb silently stops firing. So detect the stall by
    // tracking queued-vs-emitted frames, not just the return code, then rebuild.
    uint64_t fin = atomic_fetch_add_explicit(&e->frames_in, 1, memory_order_relaxed) + 1;
    uint64_t fout = atomic_load_explicit(&e->frames_out, memory_order_relaxed);
    int64_t pending = (fin >= fout) ? (int64_t)(fin - fout) : 0;
    // Only rebuild on a real death -- a long output stall (~1.5s @60fps) or the explicit
    // invalid-session codes. A lower bar also fires on the brief encode hiccups the
    // in-mediaserverd audio tap causes, and each rebuild is itself a visible hitch.
    if (s != noErr || pending > 90) {
        fprintf(stderr, "[enc] EncodeFrame err=%d pending=%lld -> session lost, rebuilding\n", (int)s, (long long)pending);
        free_sessions(e); // next frame rebuilds; the fresh session emits an IDR so video self-recovers
    }

    if (scaled) CVPixelBufferRelease(scaled);
}

void rctl_encoder_encode(rctl_encoder *e, IOSurfaceRef surface, int64_t pts_us) {
    if (!e || !surface) return;
    CVPixelBufferRef pb = NULL;
    if (CVPixelBufferCreateWithIOSurface(NULL, surface, NULL, &pb) != kCVReturnSuccess || !pb) {
        fprintf(stderr, "[enc] CVPixelBuffer fail\n");
        return;
    }
    rctl_encoder_encode_pixel_buffer(e, pb, pts_us);
    CVPixelBufferRelease(pb);
}

void rctl_encoder_set_bitrate(rctl_encoder *e, int bitrate_bps) {
    if (!e || bitrate_bps < 100000) return;
    atomic_store_explicit(&e->target_bitrate, bitrate_bps, memory_order_relaxed);
    atomic_store_explicit(&e->apply_rate_limits, true, memory_order_relaxed);
    atomic_store_explicit(&e->bitrate_dirty, true, memory_order_release);
}

void rctl_encoder_request_keyframe(rctl_encoder *e) {
    if (!e) return;
    atomic_store_explicit(&e->force_keyframe, 1, memory_order_release);
}

void rctl_encoder_destroy(rctl_encoder *e) {
    if (!e) return;
    if (e->session) {
        VTCompressionSessionCompleteFrames(e->session, kCMTimeInvalid);
        VTCompressionSessionInvalidate(e->session);
        CFRelease(e->session);
        e->session = NULL;
    }
    if (e->transfer) { VTPixelTransferSessionInvalidate(e->transfer); CFRelease(e->transfer); e->transfer = NULL; }
    if (e->pool) { CFRelease(e->pool); e->pool = NULL; }
    pthread_mutex_lock(&e->out_lock);
    rctl_annexb_buf_free(&e->out_buf);
    rctl_annexb_buf_free(&e->scratch_buf);
    pthread_mutex_unlock(&e->out_lock);
    pthread_mutex_destroy(&e->out_lock);
    free(e);
}
