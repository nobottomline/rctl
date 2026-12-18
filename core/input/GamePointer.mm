#import "GamePointer.h"
#include "PointerLease.h"
#include "PointerEvents.h"
#include "InputJsonFast.h"
#import "ScriptValidation.h"
#import <dlfcn.h>
#import <mach/mach_time.h>
#import <QuartzCore/QuartzCore.h>
#include <cstdio>
#include <cstring>

namespace {
using Ref = CFTypeRef;
// Apple's legacy virtual-service callback ABI, also used by GameKeyboard.
struct Callbacks {
    void (*notify)(void *, void *, Ref, uint32_t, CFDictionaryRef);
    bool (*setProperty)(void *, void *, Ref, CFStringRef, CFTypeRef);
    Ref (*copyProperty)(void *, void *, Ref, CFStringRef);
    Ref (*copyEvent)(void *, void *, Ref, uint32_t, Ref, uint32_t);
    int (*outputEvent)(void *, void *, Ref, Ref);
};
struct HID {
    Ref (*clientCreate)(CFAllocatorRef, int, CFDictionaryRef);
    void (*schedule)(Ref, dispatch_queue_t);
    void (*unschedule)(Ref, dispatch_queue_t);
    Ref (*serviceCreate)(Ref, CFDictionaryRef, Callbacks, void *, void *);
    void (*remove)(Ref);
    bool (*send)(Ref, Ref);
    rctl::PointerEvents pointer;
    Ref (*scroll)(CFAllocatorRef, uint64_t, double, double, double, uint32_t);
} hid;
Ref client, service;
dispatch_queue_t queue;
dispatch_source_t timer;
NSMutableDictionary *properties;
rctl::PointerLease lease;
uint32_t emittedButtons = 0;
uint64_t nowMS() { return (uint64_t)(CACurrentMediaTime() * 1000); }
void notified(void *, void *, Ref, uint32_t, CFDictionaryRef) {}
bool setProperty(void *, void *, Ref, CFStringRef key, Ref value) {
    if (!key || !value) return false;
    properties[(__bridge NSString *)key] = (__bridge id)value; return true;
}
Ref copyProperty(void *, void *, Ref, CFStringRef key) {
    id value = key ? properties[(__bridge NSString *)key] : nil;
    return value ? CFRetain((__bridge Ref)value) : NULL;
}
Ref copyEvent(void *, void *, Ref, uint32_t, Ref, uint32_t) { return NULL; }
int outputEvent(void *, void *, Ref, Ref) { return 0; }
bool available() {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW);
#define LOAD(member, symbol) hid.member = (decltype(hid.member))dlsym(RTLD_DEFAULT, symbol)
        LOAD(clientCreate, "IOHIDEventSystemClientCreateWithType");
        LOAD(schedule, "IOHIDEventSystemClientScheduleWithDispatchQueue");
        LOAD(unschedule, "IOHIDEventSystemClientUnscheduleFromDispatchQueue");
        LOAD(serviceCreate, "IOHIDVirtualServiceClientCreate");
        LOAD(remove, "IOHIDVirtualServiceClientRemove");
        LOAD(send, "IOHIDVirtualServiceClientDispatchEvent");
        LOAD(pointer.create, "IOHIDEventCreateRelativePointerEvent");
        LOAD(pointer.children, "IOHIDEventGetChildren");
        LOAD(pointer.type, "IOHIDEventGetType");
        LOAD(pointer.setInteger, "IOHIDEventSetIntegerValue");
        LOAD(scroll, "IOHIDEventCreateScrollEvent");
#undef LOAD
    });
    return hid.clientCreate && hid.schedule && hid.unschedule && hid.serviceCreate && hid.remove && hid.send && hid.pointer.available() && hid.scroll;
}
bool emit(double dx, double dy, uint32_t buttons, double wheel) {
    if (!service) return false;
    __block bool ok = true;
    dispatch_sync(queue, ^{
        Ref event = hid.pointer.mouse(mach_absolute_time(), dx, dy, buttons, emittedButtons);
        ok = event && hid.send(service, event);
        if (ok) emittedButtons = buttons;
        if (event) CFRelease(event);
        if (ok && wheel != 0) {
            event = hid.scroll(kCFAllocatorDefault, mach_absolute_time(), 0, wheel, 0, 0);
            ok = event && hid.send(service, event);
            if (event) CFRelease(event);
        }
    });
    return ok;
}
NSString *success() {
    if (lease.owner.empty() && lease.sequence == 0) {
        return @"{\"ok\":true,\"active\":false,\"pointer_version\":1,\"lease_ms\":1500,\"sequence\":0}";
    }
    char buf[128];
    int n = snprintf(buf, sizeof(buf),
                     "{\"ok\":true,\"active\":%s,\"pointer_version\":1,\"lease_ms\":%llu,\"sequence\":%llu}",
                     lease.owner.empty() ? "false" : "true",
                     (unsigned long long)rctl::PointerLease::durationMS,
                     (unsigned long long)lease.sequence);
    return [[NSString alloc] initWithBytes:buf length:(NSUInteger)(n > 0 ? n : 0) encoding:NSUTF8StringEncoding];
}
inline bool owner_matches_lease(const char *owner32, uint64_t now) {
    return lease.matches(owner32, 32, now);
}
bool start() {
    if (!available()) return false;
    client = hid.clientCreate(kCFAllocatorDefault, 4, NULL);
    if (!client) return false;
    queue = dispatch_queue_create("rctl.pointer.hid", DISPATCH_QUEUE_SERIAL);
    if (!queue) { CFRelease(client); client = NULL; return false; }
    properties = [@{@"PrimaryUsagePage": @1, @"PrimaryUsage": @2,
        @"DeviceUsagePairs": @[@{@"DeviceUsagePage": @1, @"DeviceUsage": @2}],
        @"Product": @"rctl remote mouse", @"Transport": @"Virtual",
        @"VendorID": @0xff00, @"ProductID": @0xff00,
        @"PhysicalDeviceUniqueID": [[NSUUID UUID] UUIDString]} mutableCopy];
    hid.schedule(client, queue);
    dispatch_sync(queue, ^{
        Callbacks callbacks = {notified, setProperty, copyProperty, copyEvent, outputEvent};
        service = hid.serviceCreate(client, NULL, callbacks, NULL, NULL);
    });
    if (!service) { rctl_game_pointer_stop(); return false; }
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    if (!timer) { rctl_game_pointer_stop(); return false; }
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), 100 * NSEC_PER_MSEC, 10 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(timer, ^{ if (lease.expired(nowMS())) rctl_game_pointer_stop(); });
    dispatch_resume(timer);
    return true;
}

NSString *handle_parsed(const rctl::FastPointerRequest &req, uint64_t now) {
    if (!req.validActionStr || !req.validOwner) return @"{\"error\":\"invalid_pointer_request\"}";
    if (req.action == rctl::FastPointerRequest::Acquire) {
        if (!lease.owner.empty())
            return owner_matches_lease(req.owner, now) ? success() : @"{\"error\":\"pointer_busy\"}";
        if (!start()) return @"{\"error\":\"hardware_pointer_unavailable\"}";
        lease.acquire(std::string(req.owner, 32), now);
        return success();
    }
    if (req.action == rctl::FastPointerRequest::Release) {
        if (lease.owner.empty()) return success();
        if (!owner_matches_lease(req.owner, now)) return @"{\"error\":\"pointer_not_owned\"}";
        rctl_game_pointer_stop();
        return success();
    }
    bool motion = (req.action == rctl::FastPointerRequest::Move);
    if (!motion && req.action != rctl::FastPointerRequest::State)
        return @"{\"error\":\"invalid_pointer_action\"}";
    if (!req.validSeq || (!motion && !req.validButtons) || !req.validDx || !req.validDy || !req.validWheel)
        return @"{\"error\":\"invalid_pointer_state\"}";
    if (!owner_matches_lease(req.owner, now)) return @"{\"error\":\"pointer_not_owned\"}";
    bool accepted = motion
        ? lease.move(req.owner, 32, req.sequence, now)
        : lease.apply(req.owner, 32, req.sequence, req.buttons, now);
    if (!accepted) return @"{\"error\":\"stale_pointer_sequence\"}";
    if (!emit(req.dx, req.dy, lease.buttons, req.wheel)) {
        rctl_game_pointer_stop();
        return @"{\"error\":\"pointer_dispatch_failed\"}";
    }
    return success();
}
}

void rctl_game_pointer_stop(void) {
    if (timer) { dispatch_source_cancel(timer); timer = nil; }
    if (queue) {
        dispatch_sync(queue, ^{
            if (service) {
                if (emittedButtons) {
                    Ref event = hid.pointer.mouse(mach_absolute_time(), 0, 0, 0, emittedButtons);
                    if (event) { hid.send(service, event); CFRelease(event); }
                    emittedButtons = 0;
                }
                hid.remove(service);
                CFRelease(service);
                service = NULL;
            }
            if (client) hid.unschedule(client, queue);
        });
    }
    if (client) { CFRelease(client); client = NULL; }
    queue = nil; properties = nil; emittedButtons = 0; lease.clear();
}

NSString *rctl_game_pointer_request(NSData *request) {
    const uint64_t now = nowMS();
    if (lease.expired(now)) rctl_game_pointer_stop();
    const NSUInteger len = request.length;
    if (!len || len > 1024) return @"{\"error\":\"invalid_pointer_request\"}";

    rctl::FastPointerRequest fast;
    rctl::FastJsonStatus st = rctl::parse_fast_pointer_request(
        static_cast<const uint8_t *>(request.bytes), len, &fast);
    if (st == rctl::FastJsonStatus::OK) return handle_parsed(fast, now);
    if (st == rctl::FastJsonStatus::Invalid) return @"{\"error\":\"invalid_pointer_request\"}";

    // Fallback for escaped/complex JSON syntax.
    id object = [NSJSONSerialization JSONObjectWithData:request options:0 error:nil];
    if (![object isKindOfClass:[NSDictionary class]]) return @"{\"error\":\"invalid_pointer_request\"}";
    NSString *action = object[@"action"], *owner = object[@"owner"];
    if (!rctl_script_string(action, 16) || !rctl_script_string(owner, 32) || owner.length != 32)
        return @"{\"error\":\"invalid_pointer_request\"}";
    const char *ownerUTF8 = owner.UTF8String;
    if (!ownerUTF8 || !rctl::is_lower_hex_32(ownerUTF8, strlen(ownerUTF8)))
        return @"{\"error\":\"invalid_pointer_request\"}";

    rctl::FastPointerRequest parsed;
    parsed.hasAction = parsed.validActionStr = true;
    if ([action isEqualToString:@"move"]) parsed.action = rctl::FastPointerRequest::Move;
    else if ([action isEqualToString:@"state"]) parsed.action = rctl::FastPointerRequest::State;
    else if ([action isEqualToString:@"acquire"]) parsed.action = rctl::FastPointerRequest::Acquire;
    else if ([action isEqualToString:@"release"]) parsed.action = rctl::FastPointerRequest::Release;
    parsed.hasOwner = parsed.validOwner = true;
    memcpy(parsed.owner, ownerUTF8, 33);
    if (parsed.action == rctl::FastPointerRequest::Move || parsed.action == rctl::FastPointerRequest::State) {
        id seq = object[@"sequence"], btns = object[@"buttons"], dx = object[@"dx"], dy = object[@"dy"], wheel = object[@"wheel"];
        if (rctl_script_number(seq, 1, UINT32_MAX, true)) { parsed.validSeq = true; parsed.sequence = [seq unsignedLongLongValue]; }
        if (rctl_script_number(btns, 0, 31, true)) { parsed.validButtons = true; parsed.buttons = [btns unsignedIntValue]; }
        if (rctl_script_number(dx, -2048, 2048, false)) { parsed.validDx = true; parsed.dx = [dx doubleValue]; }
        if (rctl_script_number(dy, -2048, 2048, false)) { parsed.validDy = true; parsed.dy = [dy doubleValue]; }
        if (rctl_script_number(wheel, -120, 120, false)) { parsed.validWheel = true; parsed.wheel = [wheel doubleValue]; }
    }
    return handle_parsed(parsed, now);
}
