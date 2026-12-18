#import "GameKeyboard.h"
#include "KeyboardLease.h"
#include "InputJsonFast.h"
#import "ScriptValidation.h"
#import <dlfcn.h>
#import <mach/mach_time.h>
#import <QuartzCore/QuartzCore.h>
#include <cstdio>
#include <cstring>

namespace {
using Ref = CFTypeRef;
// Legacy callback ABI used by Apple's IOHIDFamily TestVirtualService.m.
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
    Ref (*key)(CFAllocatorRef, uint64_t, uint32_t, uint32_t, bool, uint32_t);
} hid;
Ref client, service;
dispatch_queue_t queue;
dispatch_source_t timer;
NSMutableDictionary *properties;
rctl::KeyboardLease lease;
uint64_t emittedMask[4] = {};

uint64_t nowMS() { return (uint64_t)(CACurrentMediaTime() * 1000); }
void notified(void *, void *, Ref, uint32_t, CFDictionaryRef) {}
bool setProperty(void *, void *, Ref, CFStringRef key, Ref value) {
    if (!key || !value) return false;
    properties[(__bridge NSString *)key] = (__bridge id)value;
    return true;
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
        LOAD(key, "IOHIDEventCreateKeyboardEvent");
#undef LOAD
    });
    return hid.clientCreate && hid.schedule && hid.unschedule && hid.serviceCreate && hid.remove && hid.send && hid.key;
}

inline bool send_key_on_queue(uint16_t usage, bool down) {
    Ref event = hid.key(kCFAllocatorDefault, mach_absolute_time(), 7, usage, down, 0);
    if (!event) return false;
    bool ok = hid.send(service, event);
    CFRelease(event);
    return ok;
}

// Emit all released keys first, then modifiers (224..231), then ordinary keys,
// in ONE dispatch_sync roundtrip while tracking emittedMask accurately so
// partial dispatch failures still release every actually-pressed key on stop.
bool emit_transition(const uint64_t nextMask[4]) {
    if (!service || !queue) return false;
    struct Mask256 { uint64_t w[4]; };
    Mask256 toRelease = {}, toPress = {};
    bool any = false;
    for (int w = 0; w < 4; ++w) {
        toRelease.w[w] = emittedMask[w] & ~nextMask[w];
        toPress.w[w] = nextMask[w] & ~emittedMask[w];
        if (toRelease.w[w] | toPress.w[w]) any = true;
    }
    if (!any) return true;

    __block bool ok = true;
    dispatch_sync(queue, ^{
        // 1. Release removed keys first.
        for (int w = 0; w < 4; ++w) {
            uint64_t bits = toRelease.w[w];
            while (bits) {
                unsigned bit = static_cast<unsigned>(__builtin_ctzll(bits));
                bits &= bits - 1;
                uint16_t usage = static_cast<uint16_t>(w * 64 + bit);
                bool sent = send_key_on_queue(usage, false);
                if (sent) emittedMask[w] &= ~(1ULL << bit);
                ok = sent && ok;
            }
        }
        // 2. Press modifiers (224..231 live in word 3, bits 32..39) before ordinary keys.
        uint64_t modBits = toPress.w[3] & (0xFFULL << 32);
        while (modBits) {
            unsigned bit = static_cast<unsigned>(__builtin_ctzll(modBits));
            modBits &= modBits - 1;
            uint16_t usage = static_cast<uint16_t>(3 * 64 + bit);
            bool sent = send_key_on_queue(usage, true);
            if (sent) emittedMask[3] |= (1ULL << bit);
            ok = sent && ok;
        }
        // 3. Press remaining ordinary chord keys (usages 4..164 live in words 0..2).
        for (int w = 0; w < 3; ++w) {
            uint64_t bits = toPress.w[w];
            while (bits) {
                unsigned bit = static_cast<unsigned>(__builtin_ctzll(bits));
                bits &= bits - 1;
                uint16_t usage = static_cast<uint16_t>(w * 64 + bit);
                bool sent = send_key_on_queue(usage, true);
                if (sent) emittedMask[w] |= (1ULL << bit);
                ok = sent && ok;
            }
        }
    });
    return ok;
}

NSString *success() {
    if (lease.owner.empty() && lease.sequence == 0) {
        return @"{\"ok\":true,\"active\":false,\"lease_ms\":1500,\"sequence\":0}";
    }
    char buf[112];
    int n = snprintf(buf, sizeof(buf),
                     "{\"ok\":true,\"active\":%s,\"lease_ms\":%llu,\"sequence\":%llu}",
                     lease.owner.empty() ? "false" : "true",
                     (unsigned long long)rctl::KeyboardLease::durationMS,
                     (unsigned long long)lease.sequence);
    return [[NSString alloc] initWithBytes:buf length:(NSUInteger)(n > 0 ? n : 0) encoding:NSUTF8StringEncoding];
}

inline bool owner_matches_lease(const char *owner32, uint64_t now) {
    return lease.matches(owner32, 32, now);
}

bool start() {
    if (!available()) return false;
    // Simple client (4), as in Apple's virtual-service test. No monitor callback
    // is registered: this component never observes physical keyboard input.
    client = hid.clientCreate(kCFAllocatorDefault, 4, NULL);
    if (!client) return false;
    queue = dispatch_queue_create("rctl.keyboard.hid", DISPATCH_QUEUE_SERIAL);
    if (!queue) { CFRelease(client); client = NULL; return false; }
    properties = [@{@"PrimaryUsagePage": @1, @"PrimaryUsage": @6,
        @"DeviceUsagePairs": @[@{@"DeviceUsagePage": @1, @"DeviceUsage": @6}],
        @"Product": @"rctl remote keyboard", @"Transport": @"Virtual",
        @"VendorID": @0xff00, @"ProductID": @0xff00,
        @"PhysicalDeviceUniqueID": [[NSUUID UUID] UUIDString]} mutableCopy];
    hid.schedule(client, queue);
    dispatch_sync(queue, ^{
        Callbacks callbacks = {notified, setProperty, copyProperty, copyEvent, outputEvent};
        service = hid.serviceCreate(client, NULL, callbacks, NULL, NULL);
    });
    if (!service) { rctl_game_keyboard_stop(); return false; }
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    if (!timer) { rctl_game_keyboard_stop(); return false; }
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC),
                             100 * NSEC_PER_MSEC, 10 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(timer, ^{
        if (lease.expired(nowMS())) rctl_game_keyboard_stop();
    });
    dispatch_resume(timer);
    return true;
}

NSString *handle_parsed(const rctl::FastKeyboardRequest &req, uint64_t now) {
    if (!req.validActionStr || !req.validOwner) return @"{\"error\":\"invalid_keyboard_request\"}";
    if (req.action == rctl::FastKeyboardRequest::Acquire) {
        if (!lease.owner.empty())
            return owner_matches_lease(req.owner, now) ? success() : @"{\"error\":\"keyboard_busy\"}";
        if (!start()) return @"{\"error\":\"hardware_keyboard_unavailable\"}";
        lease.acquire(std::string(req.owner, 32), now);
        return success();
    }
    if (req.action == rctl::FastKeyboardRequest::Release) {
        if (lease.owner.empty()) return success();
        if (!owner_matches_lease(req.owner, now)) return @"{\"error\":\"keyboard_not_owned\"}";
        rctl_game_keyboard_stop();
        return success();
    }
    if (req.action != rctl::FastKeyboardRequest::State)
        return @"{\"error\":\"invalid_keyboard_action\"}";
    if (!req.validSeq || !req.hasKeys || req.keysError == rctl::FastKeyboardRequest::KeysInvalidState)
        return @"{\"error\":\"invalid_keyboard_state\"}";
    if (req.keysError == rctl::FastKeyboardRequest::KeysInvalidUsage)
        return @"{\"error\":\"invalid_keyboard_usage\"}";
    if (req.keysError == rctl::FastKeyboardRequest::KeysDuplicateUsage)
        return @"{\"error\":\"duplicate_keyboard_usage\"}";
    rctl::KeyboardLease::Result updated = lease.replace_mask(req.owner, 32, req.sequence, req.keyMask, now);
    if (updated == rctl::KeyboardLease::Result::Missing)
        return @"{\"error\":\"keyboard_not_owned\"}";
    if (updated == rctl::KeyboardLease::Result::Stale)
        return @"{\"error\":\"stale_keyboard_sequence\"}";
    if (!emit_transition(req.keyMask)) {
        rctl_game_keyboard_stop();
        return @"{\"error\":\"keyboard_dispatch_failed\"}";
    }
    return success();
}
}

void rctl_game_keyboard_stop(void) {
    if (timer) { dispatch_source_cancel(timer); timer = nil; }
    if (queue) {
        dispatch_sync(queue, ^{
            if (service) {
                for (int w = 0; w < 4; ++w) {
                    uint64_t bits = emittedMask[w];
                    while (bits) {
                        unsigned bit = static_cast<unsigned>(__builtin_ctzll(bits));
                        bits &= bits - 1;
                        send_key_on_queue(static_cast<uint16_t>(w * 64 + bit), false);
                    }
                    emittedMask[w] = 0;
                }
                hid.remove(service);
                CFRelease(service);
                service = NULL;
            }
            if (client) hid.unschedule(client, queue);
        });
    }
    if (client) { CFRelease(client); client = NULL; }
    memset(emittedMask, 0, sizeof(emittedMask));
    queue = nil;
    properties = nil;
    lease.clear();
}

NSString *rctl_game_keyboard_request(NSData *request) {
    const uint64_t now = nowMS();
    if (lease.expired(now)) rctl_game_keyboard_stop();
    const NSUInteger len = request.length;
    if (!len || len > 2048) return @"{\"error\":\"invalid_keyboard_request\"}";

    rctl::FastKeyboardRequest fast;
    rctl::FastJsonStatus st = rctl::parse_fast_keyboard_request(
        static_cast<const uint8_t *>(request.bytes), len, &fast);
    if (st == rctl::FastJsonStatus::OK) return handle_parsed(fast, now);
    if (st == rctl::FastJsonStatus::Invalid) return @"{\"error\":\"invalid_keyboard_request\"}";

    // Fallback for escaped/complex JSON syntax.
    id object = [NSJSONSerialization JSONObjectWithData:request options:0 error:nil];
    if (![object isKindOfClass:[NSDictionary class]]) return @"{\"error\":\"invalid_keyboard_request\"}";
    NSString *action = object[@"action"], *owner = object[@"owner"];
    if (!rctl_script_string(action, 16) || !rctl_script_string(owner, 32) || owner.length != 32)
        return @"{\"error\":\"invalid_keyboard_request\"}";
    const char *ownerUTF8 = owner.UTF8String;
    if (!ownerUTF8 || !rctl::is_lower_hex_32(ownerUTF8, strlen(ownerUTF8)))
        return @"{\"error\":\"invalid_keyboard_request\"}";

    rctl::FastKeyboardRequest parsed;
    parsed.hasAction = parsed.validActionStr = true;
    if ([action isEqualToString:@"state"]) parsed.action = rctl::FastKeyboardRequest::State;
    else if ([action isEqualToString:@"acquire"]) parsed.action = rctl::FastKeyboardRequest::Acquire;
    else if ([action isEqualToString:@"release"]) parsed.action = rctl::FastKeyboardRequest::Release;
    parsed.hasOwner = parsed.validOwner = true;
    memcpy(parsed.owner, ownerUTF8, 33);
    if (parsed.action == rctl::FastKeyboardRequest::State) {
        id seq = object[@"sequence"];
        NSArray *keys = object[@"keys"];
        if (rctl_script_number(seq, 1, UINT32_MAX, true)) {
            parsed.validSeq = true;
            parsed.sequence = [seq unsignedLongLongValue];
        }
        parsed.hasKeys = true;
        if (![keys isKindOfClass:[NSArray class]] || keys.count > 32) {
            parsed.keysError = rctl::FastKeyboardRequest::KeysInvalidState;
        } else {
            parsed.keysError = rctl::FastKeyboardRequest::KeysOK;
            for (id key in keys) {
                if (!rctl_script_number(key, 4, 231, true)) {
                    parsed.keysError = rctl::FastKeyboardRequest::KeysInvalidUsage;
                    break;
                }
                unsigned usage = [key unsignedIntValue];
                if (usage > 164 && usage < 224) {
                    parsed.keysError = rctl::FastKeyboardRequest::KeysInvalidUsage;
                    break;
                }
                uint64_t bit = 1ULL << (usage & 63u);
                if (parsed.keyMask[usage >> 6] & bit) {
                    parsed.keysError = rctl::FastKeyboardRequest::KeysDuplicateUsage;
                    break;
                }
                parsed.keyMask[usage >> 6] |= bit;
                parsed.keyCount++;
            }
        }
    }
    return handle_parsed(parsed, now);
}
