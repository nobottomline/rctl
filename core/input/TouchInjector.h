#pragma once

#ifdef __cplusplus
extern "C" {
#endif

// Inject a touch. phase: 0 = down/begin, 1 = move, 2 = up/end.
// (nx, ny) are normalized [0,1] in the framebuffer (panel-native) coordinate space.
// `finger` distinguishes simultaneous touches (0..15).
// Main-thread variants for authorization-checked, session-owned dispatch.
void rctl_input_touch_now(int finger, double nx, double ny, int phase);
void rctl_input_key_now(int page, int usage, int down);
void rctl_input_touch(int finger, double nx, double ny, int phase);

// Convenience: a quick tap (down then up) at a normalized point.
void rctl_input_tap(double nx, double ny);

// The key window's interface orientation (UIInterfaceOrientation 1..4), or 0.
// More reliable than FBSOrientationObserver and consistent with touch mapping.
int rctl_input_window_orientation(void);

// Inject a HID key/button event. `page` is the HID usage page (0x07 =
// Keyboard/Keypad, 0x0C = Consumer for Home/Power/Volume). `usage` is the usage
// code on that page; down=1 press, down=0 release.
void rctl_input_key(int page, int usage, int down);

// Release any currently-held synthetic fingers (called on viewer/daemon loss
// so idle never leaves phantom touches stuck).
void rctl_input_release_all_touches(void);

#ifdef __cplusplus
}
#endif
