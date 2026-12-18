#pragma once
#import <Foundation/Foundation.h>
#include <math.h>

static inline bool rctl_script_number_cf(CFTypeRef value, double min, double max, bool integral, double *outVal) {
    if (!value) return false;
    static CFTypeID kCFNumberID = 0;
    static CFTypeID kCFBoolID = 0;
    static Class kNumberClass = Nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        kCFNumberID = CFNumberGetTypeID();
        kCFBoolID = CFBooleanGetTypeID();
        kNumberClass = [NSNumber class];
    });
    CFTypeID tid = CFGetTypeID(value);
    double n = 0;
    if (tid == kCFNumberID) {
        if (!CFNumberGetValue((CFNumberRef)value, kCFNumberFloat64Type, &n)) {
            n = [(__bridge NSNumber *)value doubleValue];
        }
    } else {
        if (tid == kCFBoolID) return false;
        __unsafe_unretained id obj = (__bridge id)value;
        if (![obj isKindOfClass:kNumberClass]) return false;
        n = [obj doubleValue];
    }
    if (!isfinite(n) || n < min || n > max || (integral && trunc(n) != n)) return false;
    if (outVal) *outVal = n;
    return true;
}

static inline bool rctl_script_number(id value, double min, double max, bool integral = false) {
    return rctl_script_number_cf((__bridge CFTypeRef)value, min, max, integral, NULL);
}

static inline bool rctl_script_string_cf(CFTypeRef value, NSUInteger limit, NSUInteger *outUtf16Len) {
    if (!value) return false;
    static CFTypeID kCFStringID = 0;
    static Class kStringClass = Nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        kCFStringID = CFStringGetTypeID();
        kStringClass = [NSString class];
    });
    if (CFGetTypeID(value) != kCFStringID && ![(__bridge id)value isKindOfClass:kStringClass]) return false;
    NSUInteger utf16Len = (NSUInteger)CFStringGetLength((CFStringRef)value);
    if (utf16Len > limit) return false;
    if (utf16Len > limit / 3 &&
        [(__bridge NSString *)value lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > limit) {
        return false;
    }
    if (outUtf16Len) *outUtf16Len = utf16Len;
    return true;
}

static inline bool rctl_script_string(id value, NSUInteger limit) {
    return rctl_script_string_cf((__bridge CFTypeRef)value, limit, NULL);
}

static inline bool rctl_script_button_name(CFStringRef name) {
    CFIndex len = CFStringGetLength(name);
    if (len < 2 || len > 5) return false;
    switch (CFStringGetCharacterAtIndex(name, 0)) {
        case 'h': return CFEqual(name, CFSTR("home"));
        case 'l': return CFEqual(name, CFSTR("lock"));
        case 'v': return CFEqual(name, CFSTR("volup")) || CFEqual(name, CFSTR("voldn"));
        case 'c': return CFEqual(name, CFSTR("cc"));
        case 's': return CFEqual(name, CFSTR("shade"));
        default: return false;
    }
}

// Validate the entire plan before scheduling anything. Limits bound dispatch
// allocations and prevent malformed JSON from invoking arbitrary ObjC selectors.
static inline bool rctl_script_valid(NSArray *actions) {
    static CFTypeID kCFArrayID = 0;
    static CFTypeID kCFDictID = 0;
    static Class kArrayClass = Nil;
    static Class kDictClass = Nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        kCFArrayID = CFArrayGetTypeID();
        kCFDictID = CFDictionaryGetTypeID();
        kArrayClass = [NSArray class];
        kDictClass = [NSDictionary class];
    });
    if (!actions) return false;
    CFTypeRef arrRef = (__bridge CFTypeRef)actions;
    if (CFGetTypeID(arrRef) != kCFArrayID && ![actions isKindOfClass:kArrayClass]) return false;
    CFIndex count = CFArrayGetCount((CFArrayRef)arrRef);
    if (count > 10000) return false;

    double seconds = 0;
    for (CFIndex i = 0; i < count; ++i) {
        CFTypeRef item = CFArrayGetValueAtIndex((CFArrayRef)arrRef, i);
        if (!item || (CFGetTypeID(item) != kCFDictID && ![(__bridge id)item isKindOfClass:kDictClass])) return false;
        CFDictionaryRef a = (CFDictionaryRef)item;
        CFTypeRef typeRef = CFDictionaryGetValue(a, CFSTR("type"));
        NSUInteger typeLen = 0;
        if (!rctl_script_string_cf(typeRef, 32, &typeLen) || !typeLen) return false;
        CFStringRef type = (CFStringRef)typeRef;
        switch (CFStringGetCharacterAtIndex(type, 0)) {
            case 'w': {
                if (!CFEqual(type, CFSTR("wait"))) return false;
                double msVal = 0;
                if (!rctl_script_number_cf(CFDictionaryGetValue(a, CFSTR("ms")), 0, 600000, false, &msVal)) return false;
                seconds += msVal / 1000.0;
                break;
            }
            case 't': {
                if (CFEqual(type, CFSTR("tap"))) {
                    if (!rctl_script_number_cf(CFDictionaryGetValue(a, CFSTR("x")), 0, 1, false, NULL) ||
                        !rctl_script_number_cf(CFDictionaryGetValue(a, CFSTR("y")), 0, 1, false, NULL)) return false;
                    seconds += .12;
                } else if (CFEqual(type, CFSTR("type"))) {
                    NSUInteger textLen = 0;
                    if (!rctl_script_string_cf(CFDictionaryGetValue(a, CFSTR("text")), 4096, &textLen)) return false;
                    seconds += textLen * .1 + .05; // conservative preflight bound
                } else return false;
                break;
            }
            case 'i': {
                if (CFEqual(type, CFSTR("input"))) {
                    if (!rctl_script_number_cf(CFDictionaryGetValue(a, CFSTR("x")), 0, 1, false, NULL) ||
                        !rctl_script_number_cf(CFDictionaryGetValue(a, CFSTR("y")), 0, 1, false, NULL) ||
                        !rctl_script_number_cf(CFDictionaryGetValue(a, CFSTR("phase")), 0, 2, true, NULL) ||
                        !rctl_script_number_cf(CFDictionaryGetValue(a, CFSTR("id")), 0, 9, true, NULL)) return false;
                } else if (CFEqual(type, CFSTR("input_key"))) {
                    CFTypeRef p = CFDictionaryGetValue(a, CFSTR("p"));
                    CFTypeRef d = CFDictionaryGetValue(a, CFSTR("d"));
                    if (!rctl_script_number_cf(CFDictionaryGetValue(a, CFSTR("u")), 0, 65535, true, NULL) ||
                        (p && !rctl_script_number_cf(p, 0, 65535, true, NULL)) ||
                        (d && !rctl_script_number_cf(d, 0, 2, true, NULL))) return false;
                } else return false;
                break;
            }
            case 's': {
                if (!CFEqual(type, CFSTR("swipe"))) return false;
                if (!rctl_script_number_cf(CFDictionaryGetValue(a, CFSTR("x1")), 0, 1, false, NULL) ||
                    !rctl_script_number_cf(CFDictionaryGetValue(a, CFSTR("y1")), 0, 1, false, NULL) ||
                    !rctl_script_number_cf(CFDictionaryGetValue(a, CFSTR("x2")), 0, 1, false, NULL) ||
                    !rctl_script_number_cf(CFDictionaryGetValue(a, CFSTR("y2")), 0, 1, false, NULL)) return false;
                CFTypeRef ms = CFDictionaryGetValue(a, CFSTR("ms"));
                double msVal = 0;
                if (ms && !rctl_script_number_cf(ms, 0, 60000, false, &msVal)) return false;
                seconds += (msVal > 0 ? msVal : 300.0) / 1000.0 + .05;
                break;
            }
            case 'k': {
                if (!CFEqual(type, CFSTR("key"))) return false;
                CFTypeRef p = CFDictionaryGetValue(a, CFSTR("p"));
                CFTypeRef d = CFDictionaryGetValue(a, CFSTR("d"));
                if (!rctl_script_number_cf(CFDictionaryGetValue(a, CFSTR("u")), 0, 65535, true, NULL) ||
                    (p && !rctl_script_number_cf(p, 0, 65535, true, NULL)) ||
                    (d && !rctl_script_number_cf(d, 0, 2, true, NULL))) return false;
                seconds += .05;
                break;
            }
            case 'l': {
                if (!CFEqual(type, CFSTR("launch"))) return false;
                NSUInteger bundleLen = 0;
                if (!rctl_script_string_cf(CFDictionaryGetValue(a, CFSTR("bundle")), 255, &bundleLen) || !bundleLen) return false;
                seconds += .8;
                break;
            }
            case 'b': {
                if (!CFEqual(type, CFSTR("button"))) return false;
                CFTypeRef nameRef = CFDictionaryGetValue(a, CFSTR("name"));
                if (!rctl_script_string_cf(nameRef, 32, NULL) || !rctl_script_button_name((CFStringRef)nameRef)) return false;
                seconds += .2;
                break;
            }
            default:
                return false;
        }
        if (seconds > 3600) return false;
    }
    return true;
}
