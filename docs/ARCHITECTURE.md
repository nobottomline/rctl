# Architecture

Remote-control system for a jailbroken iOS device: view the screen, hear the device's
real playback audio, inject touch/keyboard/buttons from a browser, plus camera,
file transfer, a root web terminal, automation, and device control. Local LAN
control and self-hosted relay signaling with WebRTC are implemented; current
release acceptance and transport limitations are recorded in
`ROOTLESS-RELEASE.md` and `TRANSPORT.md`.

The original target is **iPad Air 3 (A12, arm64e), iOS 14.4, unc0ver +
Substitute** (NOT Cydia Substrate). Rootless qualification also uses an iPad Pro
on iPadOS 15.5 with ordinary Dopamine and ElleKit. Other bootstrap variants are
not implied to be qualified. Published versions are listed in the
[project status](../README.md#project-status).

Why jailbreak is required: App Store remote apps (TeamViewer/AnyDesk/RustDesk) can
only *view* an iOS screen — they can never inject input. Only root + a jailbreak's
AMFI bypass enable real touch/keyboard injection and camera-from-any-app.

---

## 1. Component map

```
  ┌─────────── iPad (jailbroken) ────────────────────────────┐
  │                                                          │
  │  SpringBoard ──[rctlsbcap.dylib]──┐   UIKit apps ──[rctlapp loader]
  │   screen capture + H.264 encode   │                  │ dlopen outside SB
  │   touch/key injection             │                  ▼
  │   SB private-API actions          │          [rctlappmedia.dylib]
  │   local output control            │           camera in FRONTMOST app
  │         │ Unix socket IPC         │                  │ loopback ingest
  │         ▼                         │                  ▼
  │   rctld  (root daemon) ◄──────────┴──────────────────┘
  │   HTTP :8080  (live /stream + REST /v1/*)              │
  │         ▲                                                │
  │         │ TCP 127.0.0.1:8079 PCM                         │
  │  mediaserverd ──[rctlaudio.dylib] system playback audio │
  └─────────┼────────────────────────────────────────────┘
            │ Wi-Fi / USB (iproxy) or relay/WebRTC
            ▼
       Browser (`web/` control app): video, audio, input, files, console
```

Seven runtime parts ship in each package lane's `.deb` (`com.greatlove.rctl`):

| Component | Where it runs | What it does |
|---|---|---|
| **rctlsbcap** (`springboard/`) | injected into SpringBoard | screen capture → VideoToolbox H.264 → IPC; touch/key injection; SB private APIs (Control Center, Cover Sheet, launch, alert, toast, clipboard, brightness, FX speak/sound/flash/banner); orientation; idle/active gating |
| **rctld** (`daemon/`) | root daemon (launchd KeepAlive) | HTTP server (chunked `/stream` + REST `/v1/*`), WebSocket terminal `/ws/term`, relays between browsers and SpringBoard over a local Unix socket; concurrent through a bounded, demand-driven worker pool |
| **rctlapp** (`app/`) | UIKit-filtered loader | supplies still-camera/TCC hooks, lazily installs the virtual-mic AudioUnit hook only in the active app, and explicitly rejects SpringBoard before loading foreground media code |
| **rctlappmedia** (`app/media/`) | manually loaded in ordinary UIKit apps | captures live video and provides realtime-safe virtual-mic post-processing; app-side VideoToolbox sends bounded H.264 to rctld |
| **rctlaudio** (`audio/`) | inactive payload for mediaserverd | activated only during `/v1/audio_capture`; copies system playback PCM from supported AudioQueue/AudioUnit paths and forwards it to rctld |
| **web** (`web/`) | the controlling browser | React/Vite control app. Primary path is WebRTC (H.264 RTP track + DataChannels); `/stream` WebCodecs remains a local/fallback path. `web/legacy/` keeps the old vanilla client for reference only. |
| **rctl-updater** (`updater/`) | detached root process only during an update | verifies the signed release catalog and target/rollback packages, performs clean reinstall, preserves relay identity, verifies daemon/SpringBoard/relay health, and rolls back under an external watchdog. See `docs/UPDATES.md`. |

`core/` holds the shared C/C++/ObjC modules (capture, encode, stream, net, input,
ipc) so rctlsbcap, rctld, and the media payloads don't duplicate code. `layout/`
is the static package payload (LaunchDaemon plist and maintainer scripts);
`Makefile` stages `web/dist/index.html` into `/var/mobile/rctl/index.html`
on rootful or `/var/jb/usr/local/share/rctl/web/index.html` on ordinary
Dopamine rootless.
That non-empty file is a required package artifact: staging, `postinst`, and the
public release audit validate it. `rctld` returns `503` and logs a diagnostic if
it is unavailable at runtime; there is no embedded legacy control-page fallback.
`relay/web-admin` is a separate admin SPA embedded into
`relay/internal/relay/webdist`; it is not the device control UI. `docs/` holds
these notes + the mediaserverd class dump.
`protocol/` owns cross-client wire versions, schemas, and fixtures. `mobile/`
owns independent native controller products; neither directory participates in
the device `.deb` build.
`scripts/deploy.sh` is the one-command safe deploy.

That deploy path is qualified for rootful only. The rootless lane builds with
`scripts/build-rootless.sh`; initial installation and independent SSH recovery
are described in
[`ROOTLESS.md`](ROOTLESS.md). Its code and static web client live below the
jailbreak root, while personal data and sockets retain their existing paths.
Both lanes support separately confirmed, signed transactional updates through
the relay admin page; exact-artifact acceptance is recorded in
[`ROOTLESS-RELEASE.md`](ROOTLESS-RELEASE.md).

Wizard-managed relay updates have a separate host owner: the systemd
`rctl-update-agent` runs the verified setup binary outside the relay container.
The unprivileged relay forwards a fixed authenticated update API over a Unix
socket; it never receives the Docker socket or arbitrary host-command access.
The agent verifies a purpose-separated signed catalog and artifact hashes before
running the target setup's existing backup/upgrade/recovery transaction. Jobs,
release high-water mark, and opt-in scheduling survive relay restarts outside
the deployment backup. Device updates remain separately confirmed and owned by
`rctl-updater`. See [SETUP.md](SETUP.md#admin-managed-server-updates) for the trust
boundary and [SETUP-QUALIFICATION.md](SETUP-QUALIFICATION.md) for delivery gates.

---

## 2. Data flow

**Screen → browser.** rctlsbcap captures the framebuffer via
`CARenderServerRenderDisplay` (off a render timer), encodes H.264 with
VideoToolbox, and ships Annex-B access units over the IPC socket to rctld. rctld
feeds the same access units to open WebRTC RTP video tracks and, for fallback,
to `/stream` subscribers as HTTP chunks with app-framing
`[1B type:0=delta,1=key,2=orient,3=reset][4B BE len][data]`. Capture/encode run
**only while a viewer is connected** (idle-by-default, §4).

**Input → device.** The browser sends `GET /input?phase=&id=&x=&y=` (touch) and
`/key?p=&u=&d=` (keyboard/buttons). rctld forwards them over IPC to rctlsbcap.
Touches use a **digitizer IOHIDEvent tagged with the real hardware senderID**;
text-mode keys use their existing single UIKit injection route. Optional Game
mode instead uses `POST /v1/keyboard`: ordered held-key snapshots go through IPC
to a SpringBoard-owned virtual HID service with a single-controller lease and
device-side expiry. No event is dual-dispatched between these keyboard routes.
See [`KEYBOARD.md`](KEYBOARD.md) for the protocol and device qualification limits.
Optional captured mouse input uses permission-gated `pointer` (reliable buttons
and lease) and `pointer-motion` (unordered, no retransmission) DataChannels and
a SpringBoard virtual mouse with bounded asynchronous IPC and its
own expiry; see [`POINTER.md`](POINTER.md). Ordinary pointer gestures continue
to emulate touch while capture is off.

**Audio → browser.** `rctld` activates the inactive `audio/` payload only on
`/v1/audio_capture?on=1`. After a coordinated mediaserverd restart,
`rctlaudio.dylib` copies supported Linear PCM from playback paths into a bounded
queue and sends timestamped packets to `rctld` over `127.0.0.1:8079`. `rctld`
broadcasts them on `/stream` as frame type `4`; the browser schedules playback
with Web Audio.

**Device audio output.** `/v1/audio_output?device=1|0|status=1` controls whether
the iPad itself stays audible while the browser receives audio. Muting saves the
previous volume and restore re-applies it.

**Browser microphone → device/app.** Browser Opus from the `mic-in` DataChannel
is decoded once in `rctld`. `/v1/talk_route` sends it to the existing speaker
AudioQueue, a bounded loopback PCM bus consumed by the foreground calling app's
RemoteIO/VoiceProcessingIO input, or both. Missing/stale PCM preserves the real
microphone. The first app-route burst lazily activates the hook in the foreground
app; no app audio function is intercepted during normal startup. See
`docs/VIRTUAL_MIC.md`.

**Photos/videos.** `rctld` reads visible Photos `ZASSET` metadata from the iOS
database without modifying it, validates local originals below
`/var/mobile/Media`, and serves bounded JPEG thumbnails/previews. Downloads use
the bounded HTTP stream; bounded preview/share operations use the P2P files
DataChannel. Confirmed deletion resolves an opaque asset ID to
its indexed Photos UUID and delegates one PhotoKit transaction to SpringBoard;
neither the daemon nor browser deletes files or writes Photos.sqlite. See
`docs/MEDIA.md`.

**Terminal.** `/ws/term` upgrades to a WebSocket and bridges raw binary frames to
a root PTY shell created with `forkpty()`. xterm.js in the browser handles ANSI
colors, cursor movement, Ctrl-C, and resize. See `docs/TERMINAL.md`.

**Automation.** REST `/v1/*` (tap/swipe/type/button/launch/alert/toast/clipboard/
brightness/openurl/apps/files/say/sound/flash/banner/camera/script/audio_capture/
audio_output) — curl- and script-friendly, separate from the realtime plane,
shares the IPC action path where SpringBoard context is required.
The JSON macro executor supports a bounded input-action subset, not arbitrary
REST requests. Device orientation, playback pause/export, and the current
qualification gaps are documented in [`CONTROL-QUALIFICATION.md`](CONTROL-QUALIFICATION.md).

**Compatibility.** `/v1/capabilities` reports daemon/browser versions, protocol
major/minor, and stable feature flags. The relay includes the same metadata in
the authenticated device hello and admin API. Version and minor differences are
warnings; only a protocol-major mismatch rejects a connection.

**Native controller clients.** The native iOS controller (`mobile/ios/`) is
implemented in source but not yet distributed; an Android controller is planned.
Both are clients of the same relay, signaling, REST and DataChannel contracts.
They do not replace the web client or move media ownership out of the existing
device processes. The native-first stack, controller enrollment model and
delivery gates are defined in `docs/MOBILE.md`.

**Temporary guest access.** The relay owns invitations, grants and revisions in
SQLite and closes guest sockets when a grant changes. The daemon enforces the
protected grant again on every channel and runs the typed guest dispatcher.
SpringBoard executes guest input and actions only for the current owner and
deadline, and the foreground app or `mediaserverd` keep their usual media
ownership. Retirement releases held input, transfers, capture and PTYs before
the device confirms it. See [`GUEST-ACCESS.md`](GUEST-ACCESS.md).

**Destructive actions.** File deletion, package removal, tweak toggles, respring,
and update start require `POST application/json` plus a short-lived one-time token
bound to the exact action and normalized target. System/package databases, rctl
runtime and identity, the rctl package, and Debian `Essential: yes` packages are
protected independently of the browser UI.

**Camera → browser.** Stills use `/v1/camera?pos=` and a one-shot foreground-app
JPEG upload. Live camera uses daemon-owned desired state, `AVCaptureVideoDataOutput`
and VideoToolbox inside the foreground app, framed loopback ingest on :8081, and a
dedicated H.264 WebRTC PeerConnection. See `docs/CAM.md`.

**IPC.** Unix socket `/var/run/rctl-ipc.sock`, framing `[1B type][4B BE len][payload]`.
Daemon listens (chmod 0777 so mobile-uid SpringBoard can connect); SB connects with
retry and auto-reconnects when the daemon restarts. Request/response (clipboard,
device info, app list, audio output status) uses a reqid + dispatch_semaphore on
the daemon side. Audio ingest is intentionally separate from this command channel.

---

## 3. Hard problems and their solutions

These solutions are not obvious from the code, and each one required
reverse-engineering.

**System-wide touch injection.** The naive path (enqueue into SpringBoard's
UIApplication with a fake senderID) only controls SpringBoard. The working method:
build a digitizer `IOHIDEvent` with **normalized [0,1] fixed-space coords** and the
**real hardware digitizer senderID** (captured once from a physical touch via
`IOHIDEventSystemClientRegisterEventCallback`, persisted to disk keyed by
`KERN_BOOTTIME`), then `IOHIDEventSystemClientDispatchEvent` — no `_enqueueHIDEvent:`,
no contextID. The genuine sender id makes the system route the event to the
foreground app. Coords are in the screen's FIXED (orientation-independent) space.

**Idle-by-default power saving.** Capture + encode + the keep-awake idle-timer ran
24/7 from boot → the display never slept and the battery drained (80%→12% in ~6h
idle). Fix: `rctld` sends independent screen-capture and keep-awake state. A screen
viewer enables both. Live camera disables the competing SpringBoard encoder but
keeps the display awake so iOS does not suspend the foreground camera owner. The
camera owner also saves and disables its own UIKit idle timer, then restores it on
stop; this is the authoritative Auto-Lock gate for a foreground AVCapture session.
With no media consumer, SpringBoard releases its assertion and the app restores
its prior state. Opening a viewer activates the media pipeline but does not bypass
the iOS lock screen or passcode; idle remains the default.

**Camera from ANY open app (the big one — see §5).**

**Roaming live camera.** `rctld` owns desired state and a generation; the currently
active foreground app owns `AVCaptureSession`. App switches transfer ownership,
Home reports `waiting_for_app`, and a browser lease prevents orphaned capture.
Camera RTP uses a separate PeerConnection because the iOS SRTP backend is kept to
one media SSRC per connection. See `docs/CAM.md`.

**System playback audio.** App audio is mixed inside mediaserverd, not SpringBoard
or the root daemon. The working boundary is a mediaserverd payload that copies PCM
from supported AudioQueue/AudioUnit playback paths and sends it to `rctld`. The
payload is opt-in, removable, guarded by a TTL watchdog, and coordinated with
video capture because restarting mediaserverd can stall the current H.264 session.

**Orientation.** Screen: the foreground app's `FBSOrientationObserver
activeInterfaceOrientation` (correct even for force-orientation apps), debounced.
Panel geometry is a separate, fixed transform: `UIScreen.nativeBounds` and
`CARenderServerRenderDisplay` do not always share axes. Capture reads the main
`CADisplay.bounds` and `nativeOrientation`, renders the complete native surface,
and normalizes nonzero panel offsets with lossless vImage quarter turns before
encoding or PNG export. The resulting pixels and touch coordinates keep their
existing UIKit fixed-space contract; clients still apply interface orientation.
The extra surface is capture-owned and freed at stop; zero-offset panels keep
the original direct path. See `ROOTLESS.md` for the measured rot270 iPad Pro
case and remaining physical regression checks.
Camera: set the capture connection's `videoOrientation` to the app's
`statusBarOrientation` (UIInterfaceOrientation 1..4 maps 1:1 to
AVCaptureVideoOrientation). FX overlays: size to `fixedCoordinateSpace.bounds` and
rotate the content to the current orientation (a SpringBoard window doesn't rotate
with the UI).

---

## 4. Idle/active gating detail

- IPC message `RCTL_MSG_ACTIVE [2B]` (daemon→SB): screen capture, then
  keep-awake. SpringBoard accepts legacy one-byte payloads by applying the value
  to both fields.
- rctld `on_session(active)`: serialize on a GCD queue, debounce idle by 4s (no
  thrash on refresh/Wi-Fi blip), derive media state from screen/WebRTC/camera
  ownership, and re-sync state to SB on (re)connect.
- SB `rctl_set_media_state(capture, awake)`: independently controls the capture
  and orientation pipeline and the balanced keep-awake assertion/timer. `%ctor`
  starts neither; the device remains idle until a media consumer connects.

---

## 5. Camera capture

**The gate.** iOS only lets the **frontmost app** use the camera. mediaserverd
enforces it: a daemon or SpringBoard is rejected at hardware client validation
(`BWFigVideoCaptureDevice initWith…applicationID:clientAuditToken:error:` returns
`-16401`; no `FigCaptureClientSessionMonitor` is even created, so the
foreground-state hook in mediaserverd can't help). Proven by injecting a diagnostic
dylib into mediaserverd (`docs/mediaserverd-capture-classes.txt` is the class dump).
SpringBoard never even reaches mediaserverd (its sandbox forbids it as a camera
client).

**The solution: capture IN the frontmost app.** `rctlapp` is injected into UIKit
processes (`Filter.Bundles = com.apple.UIKit`). It returns before loading media in
SpringBoard and manually opens the unfiltered `rctlappmedia` payload in ordinary
apps. On a Darwin-notification pulse from rctld, the foreground-active app (a
*valid* camera client) silently grabs a still with
`AVCaptureStillImageOutput` (driven via the ObjC runtime to dodge the AVFoundation
umbrella build issue), then ships it back. SpringBoard is explicitly excluded (it
reports Active but can't capture and would race the real app for the device).

**Three App-Store-app problems, all solved:**
1. **usage-description SIGABRT** — accessing the camera without an
   `NSCameraUsageDescription` aborts the process. Fix: `%hook NSBundle
   objectForInfoDictionaryKey:` returns a camera string for the main bundle.
2. **TCC** — the app agent gates private TCC preflight/request hooks only while an
   rctl-owned capture session is active. Package scripts no longer insert or
   delete camera rows in TCC.db; deleting broad rows could destroy user grants.
3. **Sandbox + ATS** — a sandboxed App Store app can't write `/tmp` (outside its
   container) and ATS blocks `NSURLSession http://`. Fix: rctlapp POSTs the JPEG over
   a **raw loopback socket** (`connect 127.0.0.1:8080`, hand-written HTTP) — exempt
   from ATS, allowed by the sandbox; the root daemon writes the file.
   This also forced the HTTP server to serve connections concurrently, because
   `/v1/camera` (which polls for the upload) would otherwise deadlock the in-app
   `/v1/cam_upload`. It now uses a bounded worker pool that scales to the
   connection limit and reaps idle workers, so an idle daemon holds no threads.

**Limitation.** Works only while an *app* is foreground. On the home screen the
frontmost "app" is SpringBoard, which can't capture — the user just opens any app.

**Live path.** `/v1/cam_live` keeps desired state in `rctld`. The active app uses
`AVCaptureVideoDataOutput`, encodes bounded 640x480 frames with VideoToolbox, and
sends Annex-B H.264 to loopback port 8081. `rctld` forwards it through a dedicated
camera WebRTC PeerConnection and may write the same access units to MPEG-TS. A
30-second browser lease and five-second app heartbeat stop orphaned capture. See
`docs/CAM.md` for protocol and validation details.

**Why the split payload exists.** The UIKit bundle filter also reaches
SpringBoard. Linking live camera, VideoToolbox and virtual-mic C++ state directly
into that filtered dylib prevented later Substitute payloads from loading even
when a constructor returned early. The filtered `rctlapp` is now deliberately
small; `rctlappmedia.dylib` has no filter plist and is opened only after the
process guard. Its camera delegate class is created through the Objective-C
runtime to avoid an iOS 14 arm64e pointer-authentication crash during late
`dlopen` of static class metadata.

**Why not the daemon-side approaches:** a standalone helper (`rctlcam`, since
removed) with `com.apple.private.tcc.allow` + an embedded usage-description got
`authorizationStatus=3` but the session was still rejected at the hardware
validation — confirming the capturer must be a real foreground app.

---

## 6. Internet access (P3, implemented)

The personalized package keeps an outbound authenticated device connection to
the self-hosted Go relay. The relay owns enrollment, approval, browser sessions,
admin access, signaling, HTTP/terminal fallback, rate limits, and TLS termination.
No inbound port or public address is required on the iPad.

The primary remote media path is WebRTC through `libdatachannel`: H.264 RTP for
screen/camera and reliable DataChannels for control and audio, with STUN/TURN for
NAT traversal. Large file downloads use the authenticated relay stream tunnel;
normal REST calls use the bounded HTTP request/response tunnel. See `RELAY.md`
and `TRANSPORT.md` for protocol and deployment invariants.

The local `:8080` service remains intentionally independent and unauthenticated
for LAN/USB operation by default. An approved relay administrator may explicitly
select Relay-only mode, which binds the same service to loopback so the on-device
relay tunnel still works. It must never be exposed directly to the public
internet; internet clients terminate TLS and authenticate at the relay.

**Local discovery.** After the LAN listener is ready, and before exposing the
policy-changing REST handler, the daemon registers `_rctl._tcp` through the
system DNS-SD responder. Relay-only mode does
not register; a policy change deregisters before the scheduled daemon restart.
Registration/retry failure never affects HTTP or Relay. The iOS controller opts
into foreground-only Bonjour browsing, validates raw TXT and private IPv4 before
connecting, and requires confirmation before replacing a saved endpoint.
Discovery is not authentication. See `protocol/discovery-v1.md` and
`docs/MOBILE-LAN.md`; protected local pairing remains behind a separate gate.

---

## 7. Build, deploy, and on-device gotchas

- **Theos aggregate** (`SUBPROJECTS = springboard daemon app updater`; `audio/` is
  built and staged separately in `after-stage`). One `.deb` per package lane.
- **On-device re-sign with `ldid -S`** in `postinst` — macOS ad-hoc signatures are
  rejected by on-device AMFI on arm64e (the binary loads non-executable → SIGBUS).
- **Never upgrade-in-place.** Upgrading a dylib over a running SpringBoard leaves a
  stale codesign state → SpringBoard SIGBUS-crashes at load and can loop into
  Substitute safe mode. `deploy.sh` does `dpkg -r` (clean respring) then `dpkg -i`,
  under a watchdog that disables the dylib + resprings if a new crash appears.
- **`mediaserverd` audio payload** (`audio/`) needs `killall mediaserverd` to
  load/unload. `rctld` coordinates this by idling video capture, restarting
  mediaserverd, signaling a stream reset, and resuming video if a viewer remains.
  Do not manually kill mediaserverd while streaming.
- **Same-basename `.o` collision:** two subprojects both named `Tweak.xm` collide in
  `.theos/obj`. Name each tweak's source after the tweak (`rctlsbcap.xm`,
  `rctlapp.xm`). This is also the answer to "Tweak.xm vs rctlcam.xm": unique names
  per tweak in a monorepo.
- **AVFoundation umbrella won't build in a `.xm`** — it drags in camera/simd headers
  whose libc++ `<cmath>` isn't on the include path. Drive AVFoundation classes via
  the ObjC runtime (NSClassFromString + objc_msgSend), no header import; link the
  framework only.
- **C functions in a `.mm`/`.xm`** need `extern "C"` prototypes (else the C++-mangled
  symbol isn't found at link, e.g. `AudioServicesPlaySystemSound`).
- **ARC + dispatch sources:** a helper taking `dispatch_source_t *` needs the
  `__strong` qualifier; forward-declare functions used before their definition.
- **No `awk`/`seq`/`defaults`/`plutil -p`** on this device; `plutil -key`, `sqlite3`,
  `dpkg`, `ldid`, `cut` are present.
- A direct Wi-Fi SSH target can be more reliable than the USB iproxy tunnel.
  Deploy with `RCTL_SSH=<device-host> scripts/deploy.sh` when appropriate.
- After a deploy/respring the first camera capture can `http=000` for a few seconds
  while the device settles — retry.

---

## 8. Security posture

- **Camera access hooks run inside UIKit apps** = a sensitive trust boundary.
  They are gated to rctl capture lifetime and capture requires foreground state.
  Native iOS camera and microphone privacy indicators remain enabled. Package
  scripts own no persistent TCC rows and therefore delete none on uninstall. TCC
  is still per-process, so this boundary must be revalidated for every supported
  jailbreak/iOS combination.
- **`:8080` is intentionally unauthenticated.** Its default all-interface bind is
  only supported on a fully trusted LAN or USB tunnel. Relay-only mode restricts
  it to loopback; internet access uses the authenticated TLS relay (see §6 and
  `docs/SECURITY.md`).
- **The daemon is root** and exposes file read/write (`/v1/ls,pull,push,rm`), app
  launch, input injection, and a root PTY terminal. Anyone who reaches `:8080`
  controls the device.
- The screen stream and camera are obviously sensitive; the whole system is a
  surveillance/remote-admin tool by design and should only run on a device the
  operator owns.

---

## 9. Platform portability

Rootful (`iphoneos-arm`, iOS 14) and ordinary Dopamine rootless
(`iphoneos-arm64`, iOS 15+) are separate build lanes with separate artifacts and
qualification. Evidence on one device does not qualify another iOS version,
device, or bootstrap. The compatibility matrix, path inventory and acceptance
gates are in [`PORTABILITY.md`](PORTABILITY.md); published versions are in the
[project status](../README.md#project-status).

---

## 10. Known limitations

- Relay and device qualification is version-scoped. Open checks for each
  release are recorded in [`ROOTLESS-RELEASE.md`](ROOTLESS-RELEASE.md) and
  [`SETUP-QUALIFICATION.md`](SETUP-QUALIFICATION.md); the bare-IP TLS profile
  remains a separate qualification lane (§6, §9).
- Local `:8080` has no authentication by design; use trusted LAN/USB networks or
  the explicit loopback-only policy (§6, §8).
- Camera works only with an app foreground (§5).
- There is no on-device Settings/PreferenceBundle; configuration comes from the
  relay admin page and package personalization.
