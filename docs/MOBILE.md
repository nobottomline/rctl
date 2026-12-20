# Native Mobile Controller Architecture

Status: architecture in implementation. The iOS contract, identity, realtime
modules, and the first iOS controller product slice exist; Android and public
mobile distribution remain planned. This document does not describe a released
mobile binary.

## Decision

Build two native controller applications around one versioned wire contract:

| Surface | Primary stack | Platform media and integration |
|---|---|---|
| iOS | Swift 6, UIKit, structured concurrency | upstream WebRTC Objective-C SDK, Core Image/Metal, AVFoundation, AVKit, LocalAuthentication, Keychain, PhotosUI |
| Android | Kotlin, Jetpack Compose, coroutines/Flow | upstream WebRTC Android SDK, Android Views interop, AudioTrack/AudioRecord, PiP, Keystore, BiometricPrompt, Storage Access Framework |
| Browser | existing React/Vite client | browser WebRTC/WebCodecs; remains supported |
| Controlled iPad | existing Objective-C++/C++ runtime | libdatachannel remains inside `rctld` |
| Relay | existing Go service | auth, presence, signaling, TURN credentials, HTTP and stream tunnels |

Do not start with Flutter, React Native, Compose Multiplatform, Kotlin
Multiplatform, or a Rust shared runtime. Do not replace the working web client,
Go relay, or device-side libdatachannel transport.

This is a native-first decision, but not a license to hand-roll codecs, RTP,
congestion control, or cryptography. The controller applications should use a
pinned build of upstream libwebrtc. The old-iPad constraint that makes full
libwebrtc inappropriate inside the `.deb` does not apply to a modern App Store
or Play Store controller application.

## Why This Fits rctl

The hardest mobile screen is not a collection of forms. It is a long-lived,
latency-sensitive remote viewport surrounded by platform integration:

- hardware H.264 decode and presentation;
- high-rate multitouch, keyboard, pointer and orientation mapping;
- two independent screen/camera PeerConnections;
- custom Opus DataChannels for playback audio, room microphone and Talk;
- Picture in Picture and background audio lifecycle;
- native files, Photos, share sheets and resumable downloads;
- secure per-controller credentials and biometric authorization;
- reconnection across Wi-Fi/cellular transitions and app suspension.

On iOS the whole application is UIKit, so the realtime viewport is an ordinary
view in the same hierarchy as its chrome; the reasons are recorded under
[iOS Architecture](#ios-architecture). On Android, Compose is appropriate for
navigation, device lists, settings, files, media, terminal chrome and control
surfaces, and the realtime viewport is a View hosted through Compose
`AndroidView`. Either way libwebrtc's renderer and lifecycle stay out of a
declarative rendering loop without giving up native application UI.

A WebView wrapper is rejected as the product architecture. It would preserve
the mobile browser limitations that motivate this work, complicate native media
and background behavior, and risk App Store guideline 4.2 for repackaged web
experiences.

## Corrections To The Generic Shared-Core Proposal

The proposed model in which roughly 60 percent of the application immediately
moves into a Rust `rctl-core` does not match the current repository:

1. The realtime transport is already a standard WebRTC PeerConnection. A Rust
   networking runtime would either wrap libwebrtc through another FFI boundary
   or reimplement behavior that libwebrtc and the platforms already own.
2. The custom wire surface is small: signaling JSON, REST resources, six named
   DataChannels, compact control JSON, Opus frames and the file channel framing.
   It needs a contract and fixtures before it needs a runtime abstraction.
3. Reconnection, audio sessions, PiP, background execution, permission prompts,
   downloads and secure storage have different ownership on iOS and Android.
   Hiding them behind one abstraction would not make their failure modes equal.
4. A Rust core introduces a third mobile build system, two FFI layers, an async
   runtime boundary, cross-language cancellation and memory ownership before a
   second native implementation has proved what is actually duplicated.
5. Existing `core/` is device-runtime code shared by injected iOS components.
   It must not be repurposed as a controller SDK or made responsible for mobile
   application lifecycle.

Share contracts, fixtures and generated value types first. Extract executable
shared code only after both native clients contain the same stable, platform-
independent state machine and extraction measurably removes more complexity than
its FFI introduces.

If that threshold is reached, a future Rust library may contain pure codecs,
validation, checksums or deterministic protocol state. It must not own UI,
PeerConnection objects, platform audio sessions, secure storage, background
execution or OS permissions. Kotlin Multiplatform remains a valid later option
for repositories and value models, but adopting it before the Android client
exists would optimize an unmeasured duplication.

## Existing Contracts To Preserve

The mobile clients are new consumers of the current protocol, not a protocol
rewrite.

### Connection planes

- Native device discovery uses signed `GET /api/controller/devices`.
- Native screen signaling uses signed
  `/api/controller/devices/{id}/signal`.
- Native camera signaling adds the canonical `media=camera` query.
- Admin-browser control retains `/proxy`, `/stream`, `/term`, and `/signal`;
  scoped native equivalents are introduced per feature rather than reusing an
  admin cookie or exposing the relay administrator secret.
- Direct LAN signaling uses the device `/ws/signal` endpoint.
- `/v1/capabilities` gates optional features and protocol compatibility.

Only a protocol-major mismatch is fatal. Minor versions and feature differences
remain warnings or unavailable controls.

### WebRTC topology

`rctld` remains the offerer. It creates:

- one H.264 RTP track on the screen PeerConnection;
- a separate H.264 RTP track on the camera PeerConnection;
- reliable ordered `control`, `audio`, `room-mic`, `mic-in`, and `files`
  DataChannels on the screen PeerConnection;
- a reliable ordered `state` DataChannel on both screen and camera
  PeerConnections. Native controller scopes are authenticated by the relay and
  enforced again by `rctld`; browser-admin and local-LAN sessions preserve the
  existing full-trust channel set.

The legacy `files` channel stays unavailable to scoped native sessions. Its
replies are routed per channel, but v1 keeps one process-global upload slot and
has no transfer ids. Native files over the relay use the session-owned
[controller-transfer v2](../protocol/datachannel/controller-transfer-v2.md)
contract once the device advertises `controller.transfer_v2`; other relay tools
use [controller operations](../protocol/controller-operations-v1.md).

Do not combine screen and camera into one PeerConnection until the proven
device-side second-SSRC failure has been removed and physically qualified.

The controller should use libwebrtc's native jitter buffer, NACK/PLI handling,
H.264 depacketization, hardware decode and statistics. It should not initially
route RTP through FFmpeg, a custom jitter buffer, or a hand-written Metal/Vulkan
decoder. Metal or Vulkan is justified only by a measured rendering limitation.

### DataChannel formats

- `control`: UTF-8 JSON. Touch is `{t:"t",p,i,x,y}` and keyboard is
  `{t:"k",pg,u,d}`.
- `audio`: binary `[channels:1 byte][Opus packet]`, 48 kHz, 20 ms frames.
- `room-mic`: the same binary format, mono.
- `mic-in`: one raw Opus packet per binary message, mono 48 kHz.
- `files`: UTF-8 JSON control messages plus ordered binary chunks as documented
  in `web/src/lib/files.ts` and mirrored by `rctld`.
- `state`: versioned UTF-8 JSON device state. Version 1 carries the current
  `UIInterfaceOrientation` so fixed-portrait H.264 buffers render upright and
  input maps back to framebuffer coordinates without a privileged HTTP poll.

These formats currently rely on ordering and implicit message context. Before a
mobile release, assign each format an explicit schema version, maximum message
size, state diagram and golden malformed-input fixtures. Do not silently change
the existing version-1 bytes.

The native iOS text composer maps at most 256 ASCII characters to keyboard-page
HID usages. Ordinary keys use the existing atomic `d=2` transition and are paced
at 40 ms; modifiers remain explicit ordered press/release messages. Unsupported
Unicode fails visibly instead of being dropped or transliterated. Full Unicode
input belongs to the future scoped clipboard contract so it can preserve text
semantics without assuming that the controller and iPad keyboard layouts match.

## Repository Layout

Native clients live under `mobile/` without moving established directories:
`mobile/ios/` holds the UIKit application and its local Swift packages
(`RctlProtocol`, `RctlClient`, `RctlRealtime`); `mobile/android/` is reserved for
the planned Kotlin/Compose application. The full tree and planned Android
modules are in the [implementation plan](MOBILE-PLAN.md#monorepo-layout).

[`protocol/`](../protocol/README.md) is the source of truth for wire contracts:
versioned schemas, DataChannel framing, fixtures, and deterministic generation
of constants and value types. Hand-written network clients remain thin and
platform-native. Generated code is checked for reproducibility and never
contains relay origins, credentials or personal data.

## iOS Architecture

The iOS controller is a UIKit application for iOS 13 and later with feature
screens and observable domain models. Long-lived connection objects live in
models and sessions, never in a view or view controller.

```text
Rctl
  AppEnvironment (per scene)
    ControllerAppModel        relay profiles, credentials, devices, presence
    LocalDevicesModel         saved and discovered LAN devices
    RelayAdminModel           per-area relay administration stores
    AppRouter                 typed routes, one navigation stack
  Features
    Devices / Pairing / LocalDevice / Remote / RelayAdmin
  DesignSystem
    tokens, components, menus, sheets, dialogs, RenderScheduler
  Packages
    RctlProtocol / RctlClient / RctlRealtime
```

Relay administration is not a separate app or tab. A controller holding
`relay.admin` reaches it from the relay section on Devices (a row with pending
approvals as its badge, and Manage relay in the Relay menu); other controllers
never see it. The screens, their layout and secret handling are described in
the [iOS README](../mobile/ios/README.md#relay-administration).

Keep transport and hardware decode in the upstream WebRTC Objective-C SDK. The
pinned SDK's Metal view accepted decoded frames without presenting them during
physical-device validation, so the controller uses a bounded Core Image/Metal
surface for decoded `CVPixelBuffer` presentation in the remote session screen.
PiP requires a dedicated renderer path compatible with `AVSampleBufferDisplayLayer` and
`AVPictureInPictureVideoCallViewController`; implement it after the base renderer
passes media qualification. Do not make a custom `MTKView` the default merely because
it is available.

Use `AVAudioEngine` or the appropriate AudioUnit path for Opus playback and
capture. The Talk path must preserve the current raw-input contract: do not
apply controller-side AEC, AGC or noise suppression by default because the
calling application on the iPad owns its voice-processing stage. Interruptions,
route changes, Bluetooth changes and phone calls must explicitly suspend or
rebuild the pipeline.

Store controller private keys and refresh credentials in Keychain. Sensitive
actions use LocalAuthentication at the point of use, not only at application
launch. Ordinary display names, relay metadata and cached capabilities may live
in a normal application database; secrets and media content may not.

### Why UIKit

Decision (2026-12): the controller is UIKit only. The earlier SwiftUI app
(`RctlMobile`, iOS 16+) and a UIKit app lived side by side under different
bundle identifiers, and neither was released. The SwiftUI app is removed; the
UIKit app is the `Rctl` project with the canonical `com.greatlove.rctl`
bundle identifier. The SwiftUI build's qualification records remain in
[MOBILE-LAN.md](MOBILE-LAN.md) as evidence for that build only.

- **Reach.** The controller is meant for whatever phone the owner has, often an
  old one. UIKit reaches iOS 13; the SwiftUI app needed iOS 16 for
  `NavigationStack`, and back-porting it would have meant a second navigation
  model.
- **Responsiveness.** Screens diff new state into existing views and
  `RenderScheduler` coalesces model changes into one `render()` per run-loop
  turn. Lists and frequently updated chrome use frame-based layout. Nothing
  re-evaluates a view tree on state change, so press feedback, pushes and
  live metrics do not compete with the video surface.
- **Render control.** The video view, touch mapping, overlays and their layer
  costs (shadow paths, no blur over moving content, no offscreen passes) are
  explicit rather than inferred from view identity. Video presentation and
  touch input follow the same view geometry.
- **One app to qualify.** Two controllers with one product contract doubled
  the testing surface and invited behavior drift.

Alternatives considered: keeping SwiftUI with UIKit islands for the viewport
(rejected: iOS 16 floor, and the chrome around the viewport would still be
re-rendered by view identity); SwiftUI back-deployed to iOS 13 (rejected: no
`NavigationStack`, and older navigation APIs would need a second model); a
cross-platform UI toolkit (rejected in the decision above).

Invariants: the app consumes only the local packages and no third-party UI
framework; models are the only callers of the packages and change only with a
matching lifecycle test; launch does no network, discovery or WebRTC work
before the first frame. The [controller README](../mobile/ios/README.md)
holds the design system, performance rules and test coverage.

### iOS visual system

The controller uses a small RCTL-owned visual layer instead of styling every
screen independently. Semantic colors, compact button treatments, interaction
states, haptics, and domain glyphs live beside the feature that owns them. The
remote viewport uses the same charcoal, amber, mint, and danger semantics as the
web operator console without copying browser layout into a native application.

Navigation uses one UIKit navigation stack with the system back gesture.
Menus, sheets and dialogs are rctl components built on UIKit, because iOS 13
lacks the system menu and sheet behavior the product needs; they keep platform
behavior for VoiceOver (escape, modal focus), Dynamic Type, haptics and
destructive confirmations. Icons are the Lucide set shared with the web client,
generated to native paths at build time, not a runtime dependency. An external
icon or component package must have a pinned stable release, an acceptable
license, accessibility support, and clear maintenance value. Appearance alone
is not enough reason to add a runtime dependency.

The live viewport keeps only frequent actions in its persistent chrome. Source,
`View` / `Control`, Home, and session tools remain reachable at phone widths;
less frequent hardware actions use a scrollable sheet. Fixed viewport chrome
caps extreme text growth and substitutes labeled controls with accessible icons
when space is exhausted. Content sheets remain fully scalable and switch to a
single-column layout at accessibility sizes.

## Android Architecture

Use a single-activity Compose application with feature modules and
ViewModel/coroutine state. Host the libwebrtc renderer through `AndroidView` so
the media surface is not redrawn by Compose.

```text
Application
  RelayStore
  ControllerCredentialStore
  DeviceRepository
  SessionCoordinator
Features
  devices / control / files / photos / terminal / settings
Realtime
  signaling / screen / camera / audio / files / input
Platform
  keystore / biometric / pip / foreground-service / transfers
```

Use libwebrtc's platform renderer and hardware decoder first. Use AudioTrack and
AudioRecord for the custom Opus channels, with audio focus and explicit route
handling. Background playback or microphone use must be user-initiated and use
the correct foreground-service type and visible notification. The application
must never try to start microphone capture silently from the background.

Use Android Keystore for controller keys. Use the system Photo Picker, Storage
Access Framework and MediaStore instead of broad storage permissions. Support
PiP through the platform/Jetpack API and hide all controls that are not useful
inside the PiP window.

## Mobile Controller Authentication

The current relay browser cookie is appropriate for the admin website but is
not the final mobile credential model. A native app must not retain the relay's
master admin password or reuse an unrestricted browser session indefinitely.

Add a separate controller identity and session model:

1. An authenticated relay administrator creates a single-use controller pairing
   request, choosing a name, scopes and expiry.
2. Relay admin displays a QR code containing the HTTPS origin, request id,
   single-use secret, expiry, protocol major and relay identity fingerprint.
3. The app validates the origin and expiry, creates a non-exportable signing key
   in Secure Enclave/Keychain or Android Keystore, and submits its public key.
4. The relay consumes the pairing secret atomically and creates a controller
   record. Pairing secrets are stored hashed, expire within minutes and never
   appear in normal access URLs or logs.
5. The relay issues a hashed opaque refresh credential sender-constrained to the
   controller key. Access credentials are short lived. Refresh requires a fresh
   proof of possession, replaces outstanding access credentials, and renews the
   refresh credential's inactivity expiry without changing its secret.
6. Each controller can be listed, renamed and revoked independently. Revocation
   closes its signaling, terminal and stream sessions without rotating the iPad
   `DeviceSecret` or other controllers.

Suggested scopes are `screen.view`, `device.control`, `audio.listen`,
`microphone.talk`, `camera`, `files.read`, `files.write`, `terminal`,
`system.destructive`, `device.update` and `relay.admin`. The normal owner preset
may grant all device scopes; `relay.admin` is never part of a preset. Only the
password-authenticated browser admin can grant or remove it, and a controller
holding it administers its relay natively within the limits in
[CONTROLLER-AUTH.md](CONTROLLER-AUTH.md#relay-administration).

Native HTTPS and WebSocket requests can carry an `Authorization` header. Do not
put access or refresh credentials in query strings. Continue to use Secure,
HttpOnly, SameSite cookies for browser sessions; controller auth is additive and
must not weaken the web path.

Controller self-revocation and foreground presence are implemented separately
from local profile removal and device online status. See
[`controller-lifecycle-v1.md`](../protocol/controller-lifecycle-v1.md) for the
signed endpoints, 90-second presence lease, compatibility and verification.

The relay is self-hosted, so the mobile application has no mandatory rctl cloud
account and does not require Sign in with Apple or Google. The iOS app stores
multiple relay profiles and independent LAN addresses. The Relay menu selects
one server or adds another; there is no fixed saved-relay count limit. Only the
selected relay is fetched, avoiding unbounded background requests. Profiles
migrate from the original single-profile store without re-pairing. Selection
clears volatile tokens/devices and cancels old refresh work; removal deletes
only that relay's Keychain identity. Sessions pin the full originating profile,
so identical device IDs on different relays cannot redirect a reconnect.

Saved profiles and Keychain credentials record controller scopes as strings,
including `relay.admin` and scopes a newer relay added. Builds from before
relay administration decode scopes into a closed enum and reject a profile
holding any scope they do not know. Downgrading the app on a phone paired with
`relay.admin` (or with a newer relay scope) is therefore a known limitation:
the older build cannot read that profile and the phone must be paired again.

## Relay And Direct-LAN Modes

The current iOS app implements both relay pairing and explicit direct-LAN
connections. A public LAN-only device package is sufficient for the latter.
The implemented flow, security boundary, supported address forms, and remaining
physical-device qualification are documented in [`MOBILE-LAN.md`](MOBILE-LAN.md).

Relay mode is the primary mobile path even when the phone and iPad share Wi-Fi.
ICE can still choose a direct peer-to-peer route while the relay supplies auth,
signaling and TURN fallback. This avoids exposing the unauthenticated local API
to a mobile credential model.

Direct LAN remains an explicit recovery/offline profile:

- the user supplies or selects a local address;
- iOS declares and explains Local Network access;
- Android must restrict cleartext policy to the deliberate local profile when
  its LAN flow is implemented;
- the UI identifies the profile as trusted-LAN control;
- no automatic broad subnet scan runs before user intent;
- relay and direct-LAN sessions never share credentials.

The current `:8080` API is intentionally unauthenticated on a trusted LAN. A
future authenticated local pairing protocol is desirable, but mobile work must
not quietly redefine that existing product contract. Relay-only mode continues
to make the local listener loopback-only.

## Media And Session Lifecycle

The implemented iOS slice uses `RemoteSessionModel` for user intent and
`RctlRealtimeSession` for transport ownership. It now enforces explicit Control
re-arming, decoded-frame freshness, bounded input scheduling, three automatic
reconnect attempts, continuous selected-route diagnostics, and bounded relay
HTTP reads. See the [controller reliability contract](../mobile/ios/README.md#connection-reliability)
for thresholds, cancellation semantics, verification, and remaining physical
qualification. This does not implement the future audio/PiP/background features
described below.

`SessionCoordinator` is the single owner of active mobile resources. Views issue
intent; they do not independently own PeerConnections, audio engines, camera
leases or background assertions.

- Foreground control may own screen, input and optional audio.
- PiP may retain screen video but never remote touch input.
- Background Listen may retain audio only after an explicit user action and only
  while the OS background mode permits it.
- Talk stops immediately when permission, audio focus, foreground eligibility or
  the user-held control is lost.
- Camera lease renewal stops when its view and recording are no longer active.
- Viewer loss closes both media sessions and releases device capture.
- Reconnection is generation-based; callbacks from an old generation cannot
  mutate a replacement session.
- Network changes trigger ICE recovery or a bounded reconnect, not parallel
  unbounded PeerConnections.

Every queue is bounded. Video prefers the newest decodable frame. Audio drops
stale backlog rather than increasing latency. File transfer has explicit
backpressure, cancellation and integrity state. Application suspension must not
leave camera, microphones, recordings or iPad power assertions active.

## Remote Tools And Access Paths

Decision (2026-12): the iOS controller reaches parity with the browser device
client through one Tools surface in Session Controls, gated by a single
capability table (`App/Core/Remote/RemoteFeature.swift`). The access path, not
the screen, decides what a tool may do:

| Capability | Direct LAN | Relay (native controller) |
|---|---|---|
| Screen, touch, keyboard, hardware buttons, macros | yes | `screen.view` / `device.control` over DataChannels |
| Trackpad / pointer | yes | `device.control` (`pointer`, `pointer-motion`) |
| Talk (phone microphone to iPad) | yes | `microphone.talk` (`mic-in`); the route is per session (`talk.route.*`) |
| Live camera | yes, with front/back switch | `camera`; the track is the lease |
| Listen (iPad playback), room microphone | yes | `audio.listen`: `audio.playback.*` / `audio.microphone.*` join shared capture, packets on `audio` / `room-mic` |
| Microphone recording | yes, with download | `audio.listen`: start, stop, discard, status, also while showing the camera when relay and device support controller identity; saving is `capture.download` on the screen peer's transfer channel |
| iPad speaker | yes | `device.control` (`audio.output.*`) |
| Camera switch | yes | `camera`; also while showing the camera on current devices |
| Camera recording | yes, with download | `camera`: start, stop, discard, status while showing the camera, when the relay and the device both advertise `controller.identity_v1`; saving is `capture.download` on the screen peer's transfer channel |
| Camera stills | yes | `camera`: `camera.snapshot` on the transfer channel; refused while the camera is live |
| Console: device info, diagnostics | yes | `screen.view` |
| Console: apps, URLs, typed text, alerts, effects, brightness | yes | `device.control`; typed text is US-ASCII only |
| Console scripts (`/v1/script`) | yes | `device.control` over `control` (plus `apps.launch` on `controller-operations` when launching apps), executed step-by-step on the controller so revocation or disconnect stops immediately; never `/v1/script` |
| Clipboard, orientation, pasted Unicode text | yes | `device.control`; clipboard text up to 32 KiB |
| Quality | yes | `screen.view`; refused while a LAN `/stream` viewer is connected |
| System inventory (packages, tweaks, libraries, owners) | yes | `device.control`, read-only |
| Tweak toggle, package removal, respring | yes | `system.destructive`: confirmed operations, one single-use token each; rctl and protected packages are refused |
| Files: browse, download | yes | `files.read`: the whole filesystem except protected paths |
| Files: upload, replace, delete | yes | `files.write`, inside /var/mobile; replace and delete need a token. Outside /var/mobile also `terminal`, then Face ID or the passcode (a phone passcode is required) before the token |
| Photos | yes | `files.read`: browse, server-side search (`q`) and cache refresh (`refresh`) on current devices (client-side name filter fallback on older devices), thumbnails, previews, originals. `files.write`: delete with a token |
| Terminal | yes (`/ws/term`) | `terminal` on `controller-terminal`; every open needs Face ID, Touch ID or the passcode, then a single-use token |
| Screenshot | full-resolution PNG | full-resolution PNG (`screen.snapshot`); the latest decoded frame on devices without the transfer channel |

Relay controllers have no generic device tunnel (see
[CONTROLLER-AUTH.md](CONTROLLER-AUTH.md#relay-administration)); `/proxy`,
`/stream` and `/term` stay browser-only. The relay rows above travel on the
current peer's `controller-operations` channel (the screen, or the camera on
current devices)
([controller operations v1](../protocol/controller-operations-v1.md)). Rows
that move bytes (files, Photos, stills, screenshots, recording exports) and
the confirmed system actions also need the screen peer's
`controller-transfer` channel
([transfer v2](../protocol/datachannel/controller-transfer-v2.md)). A relay
capability is offered only when the relay device list advertises
`controller.operations_v1` (and `controller.transfer_v2` for those rows), the
channels are open on the current peer and the controller holds the scope the
generated operation table names for each of its operations
(`capture.download` takes the scope of its `kind`); when the device list lacks
`controller.operations_v1`, `controller.transfer_v2`, or
`controller.terminal_v1`, those controls report "Update device" rather than
claiming the feature is local-network only, and there is no fallback to an HTTP
tunnel. The transfer rows are implemented in the app
and host-tested against an in-memory device; they are not yet qualified on a
physical iPad over a real relay.

The relay terminal also needs `controller.terminal_v1` in the device list
and the `controller-terminal` channel open on the screen peer (the camera
peer has none: "Screen view only"). Its operations still travel on
`controller-operations`, so `controller.operations_v1` is required as well.
Each open runs LocalAuthentication (`.deviceOwnerAuthentication`) at the
point of use, then `confirmation.issue` for `terminal.open {cols, rows}`
and `terminal.open` with that token; cancelling the prompt sends nothing.
`TerminalSocket` runs the unchanged LAN framing over the channel. Output
waits in the attachment, up to 8 MiB, until the screen draws it; the channel
has no flow control toward the app (the device paces to the network only), so
output that keeps arriving while the app cannot draw ends the terminal
instead of growing memory. Closing
the screen, backgrounding and session end detach from the channel at once
and send `terminal.close`; reconnecting is an explicit tap with a new prompt
and token.

Invariants:

- The table is a UI gate only. The relay and `rctld` enforce authorization
  again, and the LAN HTTP client is constructed only for LAN sessions.
- Unknown device features fail closed once the device has answered; a closed
  channel makes its capability unavailable until it reopens. On the relay,
  unknown features always fail closed.
- `RemoteToolServiceFactory` picks each tool's implementation for the
  session (LAN HTTP, relay operations, or the demo). Tools check
  capabilities, never the access path.
- Operations use the current peer's channel, whatever it shows. Devices open
  `controller-operations` on the camera peer too (its own lease, no transfer,
  terminal, `audio` or `room-mic` channel; `talk.route.set`, listening starts
  and every transfer and terminal operation answer `operation_unavailable`
  there); the channel opening is the signal, no feature is advertised. Older
  devices open it only on the screen peer: while a relay session shows the
  camera without that channel, operation-backed capabilities report "Screen
  view only", and transfer rows report it on every device.
- Recordings work on the camera peer only when the relay (`/v1/capabilities`)
  and the device (relay device list) both advertise `controller.identity_v1`:
  the relay then names this controller to the device, and the recording
  belongs to the controller across its screen and camera peers. Otherwise
  camera recording over the relay reports "Update relay" (older relay) or
  "Update device" (older device), and microphone recording stays on the screen
  peer. The device releases a controller's recording when its last
  peer closes, so switching between screen and camera connects the new peer
  before the old one is stopped (make before break). Only a connected peer is
  kept, at most one and never past the switch (25 s at most); a second switch
  before the first connected keeps it, and a failed switch releases it. The
  kept peer closes its `controller-transfer` and `controller-terminal`
  channels at once. The device releases file descriptors, removes partial
  uploads and hangs up the shell on channel closure. A new peer is required
  to use these channels again, even if the switch fails. The recording
  is exported with `capture.download` on the screen peer.
- `ControllerTransferClient` (RctlRealtime) moves the bytes. Downloads go
  straight to an owner-only temporary file through one serial write queue
  with a bounded backlog (a transfer that outruns the disk fails instead of
  growing memory), and the file's SHA-256 is checked against
  `transfer.finish` before a tool sees it. Frames follow the device's
  receiver rules; anything after a download's eof is refused without
  touching it. Frames that arrive before their opening reply are held in a
  bounded buffer; held frames and queued writes are charged a per-frame
  overhead, so empty frames are bounded too, and an empty frame that does not
  end the object is neither a write nor progress for the stall watchdog. A
  transfer number already in use, or a resumed opening whose `etag` differs,
  is refused before anything is registered. Uploads hash the staged file
  first, send 16 KiB frames while the channel buffers less than 256 KiB and
  the device has acknowledged all but 4 MiB, read `transfer.status` when acks
  stop (the device drops them under load), and commit with the digest. At
  most four downloads run at once, like the device's limit. An opening the
  device answers after the caller left (cancelled, or timed out) is cancelled
  on the device as soon as the reply arrives. A cancelled read keeps its
  slot while cleanup is pending. For both reads and uploads, a full send
  buffer, a busy or rate-limited response, or a timeout can trigger up to
  five retries after 0.5, 1, 2, 4 and 8 seconds. A second timeout, a
  permanent refusal or channel closure ends retries. The client releases
  the slot when cleanup succeeds or stops. Closing the channel stops
  pending cancellations and busy retries of opening requests before
  they can reach a replacement peer.
- When the transfer channel closes (the peer is replaced), a file or Photos
  original reopens at the bytes already stored with its first `etag`, a
  preview or recording export restarts, and a snapshot fails rather than
  being taken again. While the channel is open, `transfer.status` recovers
  the upload offset after a missed acknowledgement. Channel closure discards
  the partial upload, so the person must retry it on the new peer.
  Resume state lives in the running call only, never on disk.
  Closing the tool, backgrounding and the session's end cancel transfers on
  the device and delete their files.
- Relay file writes stay inside /var/mobile. A controller without `terminal`
  is told so before anything is sent (the device also refuses links out of
  the area). With `terminal`, every write that needs a token (replace,
  delete, outside /var/mobile) asks for Face ID, Touch ID or the passcode
  first, and refuses a phone without a passcode, because only the device can
  tell whether a link makes a path inside /var/mobile a system path; an
  upload the device answers with `confirmation_required` asks then and
  retries with a token.
- The operations client mirrors the contract's limits (six outstanding, 120
  per second, request and reply size) and refuses locally instead of
  queueing. A timed-out or cancelled request keeps its slot until the late
  reply or a grace period, because the device still runs it. `busy` is
  retried only for reads. Closing or replacing the peer, suspension and
  session end fail every pending request; the device releases what the
  session held when its peer closes.
- `RemoteDeviceServices` belongs to the session screen. Closing it invalidates
  the LAN client, sockets, audio pipelines, leases and timers of every tool;
  backgrounding stops media and input. Pushed workspaces keep the session
  running so Talk and Listen continue while a panel is open.
- Media lanes (Opus playback, Talk, pointer) bypass the transport queue on a
  locked channel registry that `stop()` clears synchronously, so a replaced
  peer can neither deliver nor accept a packet. Talk drops frames when more
  than ~8 KiB is buffered instead of adding delay.
- Opus uses AudioToolbox's built-in codec through `AVAudioConverter`
  (available since iOS 11); no libopus build is added to the app.
- The controller's `AVAudioSession` is `.playAndRecord` with mode
  `.default`, configured once per activation and never switched while
  engines run. Voice-processing modes would add echo cancellation, AGC and
  noise suppression to Talk, which must stay raw; `.measurement` would lower
  the speaker level Listen needs. A2DP and AirPlay are allowed; HFP is not,
  because it would drop Listen to telephone quality. The session is not
  mixable and deactivates with `.notifyOthersOnDeactivation` once every lane
  stops. Talking with Listen on the speaker feeds iPad audio back into the
  microphone; that is accepted rather than adding processing by default.
- Audio stops on background, interruption, route loss and media-services
  reset. There is no background audio mode yet; an explicit, user-started
  background Listen is a separate decision.

## Files, Photos And Terminal

Large downloads continue through the authenticated HTTP stream tunnel directly
to a platform file destination. Do not assemble them in RAM. Bounded previews,
share preparation and current uploads may use the `files` DataChannel.

Before claiming resumable transfer, add a version-2 file protocol with transfer
ids, offsets, expected length, content hash, cancellation and expiry. HTTP range
support or an equivalent server-side resume contract is required for interrupted
large downloads; local UI persistence alone is not resume.

Photos should consume the existing opaque media ids and preview endpoints.
Native apps gain platform share/save UI but do not receive filesystem paths or
write Photos.sqlite. Confirmed deletion keeps the existing one-time token and
PhotoKit transaction on the controlled device.

Use an established terminal emulator component after a license, maintenance and
malformed-sequence review. A terminal is not a styled text view. Keep the PTY
framing unchanged on every transport. Over the relay, every root shell open
requires Face ID, Touch ID or the passcode before the app asks the device for
its confirmation token; a direct LAN session keeps the trusted-LAN contract.

## Product UI

The mobile first screen is the device list, not a marketing page. Selecting an
online device opens the remote viewport immediately. The viewport owns the first
screen; secondary controls use compact native sheets, menus and toolbars.

Primary mobile controls:

- reconnect and connection-path status;
- keyboard, clipboard, Home and orientation;
- app audio, iPad output, room microphone and Talk route;
- camera front/back and recording;
- files and Photos;
- terminal and advanced system actions;
- quality presets and diagnostics.

Do not expose every daemon endpoint as an equal button. Frequent actions remain
one gesture away; dangerous and rare actions live in an advanced surface with
full target text, confirmation token and optional biometric gate.

Share design tokens such as semantic colors, spacing, icon names and motion
durations as data, not cross-platform UI code. Each platform applies its native
typography, accessibility, safe-area, keyboard and navigation behavior. Custom
visual components are justified by the remote-control workflow or by a missing
system control on the oldest supported OS, not by a desire to hide standard
system controls.

## Performance Contract

Measure the real path on physical devices. Framework choice is not accepted as
proof of performance.

- Input mapping and enqueue should complete within one display frame at p95.
- No controller-owned video queue may retain more than the minimum required for
  decode; stale video must not grow behind network delay.
- Audio playout targets a small bounded jitter window and must recover after
  route changes without reconnecting the entire screen session.
- A reachable session should reconnect automatically after Wi-Fi/cellular
  handoff; failure remains visible and cancellable.
- Screen and camera statistics report ICE candidate type, RTT, jitter, frames
  decoded/dropped, freeze count and bitrate without media content or secrets.
- CPU, thermal state, battery and memory are acceptance metrics on both a lower-
  tier supported phone and a current high-refresh phone.

Automatic encoder adaptation is not initially owned by each controller. The
iPad currently has a shared encoder; competing viewers changing quality would
fight. Start with explicit presets and diagnostics. A later daemon-owned policy
may aggregate receiver feedback and choose one encoder profile for all viewers.

## Dependency Policy

The preferred media dependency is a pinned upstream WebRTC commit built into an
XCFramework and AAR by reproducible CI scripts. Publish checksums, provenance,
licenses and an SBOM for those derived binaries. Do not depend on an unversioned
tip-of-tree package or commit opaque third-party binaries without provenance.

Use a pinned upstream libopus build for the custom audio channels. FFmpeg is not
part of the realtime path. Add it only for a concrete container/codec operation
that AVFoundation, MediaMuxer or a smaller audited demuxer cannot perform, and
only after size, license and security-update ownership are accepted.

Every additional UI, terminal, image or networking library requires:

- active maintenance and a pinned immutable version;
- compatible license and complete notices;
- no bundled analytics or undisclosed network traffic;
- supply-chain provenance and vulnerability monitoring;
- a demonstrated reduction in code or risk.

## App Store And Play Distribution

The application is a controller for a user-owned remote device. It does not
install a jailbreak, download executable features, execute remote code on the
phone, or bypass the controller phone's sandbox. Store metadata and review notes
must describe its actual behavior; advanced features must not be hidden from
review.

Provide App Review with a stable demo relay and a fully usable synthetic device
mode so reviewers do not need a jailbroken iPad. The demo exercises navigation,
screen playback, gestures, files, Photos, terminal presentation and permission
explanations without granting access to production infrastructure.

Microphone, Photos, local-network and notification permissions are requested at
the feature that needs them, with a useful denial path. Background audio and
Android foreground services exist only for an active user-visible session.
Privacy disclosures cover data that transits the self-hosted relay even when the
project operator cannot read or retain it.

Push notification delivery is not an MVP promise. APNs credentials belong to
the app publisher, so arbitrary self-hosted relays cannot independently send
APNs notifications under the app's topic. A future push feature needs an
explicit optional project-operated broker or another clearly documented trust
model; it must not quietly turn a self-hosted product into a mandatory cloud
service.

## Delivery Plan

### Phase 0: contract and security foundation

1. Inventory every REST, signaling and DataChannel message used by `web/`.
2. Add versioned schemas, size limits, state diagrams and golden fixtures.
3. Implement controller pairing, scoped credentials, recoverable refresh,
   revocation and audit events in the relay.
4. Add a synthetic device/relay test harness that contains no personal data.

### Phase 1: media qualification

Qualify the native iOS and Android media implementations before broadening the
production navigation:

1. Pair and authenticate to a test relay.
2. Answer the device-created screen offer and render H.264 for 30 minutes.
3. Send touch/key control and verify orientation mapping.
4. Decode both Opus listening channels and encode `mic-in` Talk.
5. Exercise forced TURN UDP/TCP, packet loss, network handoff and reconnect.
6. Prove iOS and Android PiP/background lifecycle on physical devices.

Do not commit to a binary WebRTC distribution until this spike passes with a
pinned upstream revision on both platforms.

### Phase 2: iOS vertical product slice

Ship internally with pairing, device list, screen, touch, keyboard, clipboard,
quality, app audio, Talk, reconnect, diagnostics and credential revocation.
Then add files, Photos, camera, recording, PiP, terminal and destructive actions.

### Phase 3: Android parity

Implement the same contract with native Android ownership. Do not port Swift
architecture line-for-line; match behavior and acceptance tests. Extract shared
runtime code only after measured duplication justifies it.

### Phase 4: store qualification

Run TestFlight and Play internal testing, privacy review, permission denial,
background lifecycle, accessibility, network conditioning, lower-tier device
performance and demo-review qualification before public submission.

## Go/No-Go Gates

Do not call the mobile architecture validated until all of these pass:

- screen and camera H.264 decode on supported physical iOS and Android devices;
- control stays responsive during video loss and large transfers;
- app audio, room microphone and Talk do not accumulate unbounded latency;
- screen/camera recover after app backgrounding and network transitions;
- relay session revocation terminates active native connections promptly;
- losing one phone does not require rotating an iPad device secret;
- direct LAN remains available when relay is unavailable and explicitly chosen;
- closing every viewer releases device capture and power assertions;
- store demo mode reveals the real product without production credentials;
- all third-party binaries have reproducible provenance, licenses and SBOMs.

## References

- Apple UIKit:
  <https://developer.apple.com/documentation/uikit>
- Apple Picture in Picture for video calls:
  <https://developer.apple.com/documentation/avkit/adopting-picture-in-picture-for-video-calls>
- Apple Keychain Services:
  <https://developer.apple.com/documentation/security/keychain-services>
- Apple local-network privacy:
  <https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy>
- Apple App Review Guidelines:
  <https://developer.apple.com/app-store/review/guidelines/>
- Upstream WebRTC iOS SDK/build documentation:
  <https://webrtc.googlesource.com/src/+/main/docs/native-code/ios/README.md>
- Upstream WebRTC Objective-C SDK:
  <https://webrtc.googlesource.com/src/+/refs/heads/main/sdk/objc/>
- Upstream WebRTC Android SDK:
  <https://webrtc.googlesource.com/src/+/main/sdk/android/README>
- Android Compose/View interoperability:
  <https://developer.android.com/develop/ui/compose/migrate/interoperability-apis/views-in-compose>
- Android Picture in Picture:
  <https://developer.android.com/develop/ui/views/picture-in-picture>
- Android foreground-service types:
  <https://developer.android.com/develop/background-work/services/fgs/service-types>
- Android Keystore:
  <https://developer.android.com/privacy-and-security/keystore>
- Kotlin Multiplatform code-sharing model:
  <https://kotlinlang.org/docs/multiplatform/multiplatform-share-on-platforms.html>
