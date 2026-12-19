# rctl for iOS

The native iOS controller for rctl devices, shown to users as `rctl`. It is a
UIKit application for iOS 13 and later on iPhone and iPad, written in Swift 6
with strict concurrency. It owns its views, rendering and lifecycle directly,
including WebRTC rendering and media integration, and does not wrap the
browser UI in a WebView. [docs/MOBILE.md](../../docs/MOBILE.md#why-uikit)
records why the controller is UIKit rather than SwiftUI.

The Devices screen supports saved local addresses and opt-in Bonjour discovery
without relay setup, alongside authenticated relay pairing. Both paths share
the native WebRTC implementation:

- scan or paste the relay admin's one-time controller pairing JSON;
- create and retain the P-256 controller identity in Keychain;
- renew sender-constrained refresh credentials and keep access credentials in
  memory only;
- list only approved devices through signed controller requests;
- open scoped screen or camera signaling over WSS;
- negotiate WebRTC, render decoded H.264 through Core Image/Metal, and report
  DataChannel state;
- render fixed-framebuffer video upright from the versioned state channel;
- map bounded multitouch through aspect-fit and orientation transforms;
- require an explicit `Control` mode before forwarding touches or system actions;
- keep source, safety mode, Home, and session tools reachable at phone widths;
- type bounded ASCII text and send Escape, Tab, Return, deletion, and arrow keys
  through the scoped control channel;
- send Home, lock, volume, Control Center, and Notification Center commands over
  the scoped control channel, with confirmation for device lock.

| | |
|---|---|
| Project / scheme | `Rctl.xcodeproj` / `Rctl` (tests: `RctlTests`, real-touch smoke tests: `RctlUITests`) |
| Bundle ID | `com.greatlove.rctl` (tests: `.tests`, UI tests: `.uitests`) |
| Display name | `rctl` |
| Deployment target | iOS 13.0, iPhone + iPad, Swift 6, strict concurrency, warnings as errors |
| Dependencies | Local packages only. No third-party UI frameworks (launch time, binary size). |
| Icons | Lucide (same set as the web client), generated to native paths: `Tools/icons` |

## Packages

The app consumes four local Swift packages:

- `Modules/RctlProtocol`: bounded native models for the shared wire contracts;
- `Modules/RctlClient`: QR pairing validation, P-256 request proofs,
  Secure Enclave/Keychain identity, refresh credential storage, and relay auth;
- `Modules/RctlRealtime`: vendor-isolated signaling, PeerConnection lifecycle,
  bounded DataChannels, and hardware-accelerated video rendering backed by an
  exact, checksum-verified XCFramework.
- `Modules/RctlTerminal`: the terminal's VT engine (a wrapper over
  libghostty-vt, built by `make deps-mobile`) and its bounded PTY connection,
  over the LAN WebSocket or the relay's `controller-terminal` channel.

Ordinary contributors need Xcode and the repository only. The sole generated
media dependency is fetched at an exact revision as a checksum-verified
immutable artifact. No relay origin, pairing payload, controller credential,
signing identity, or captured media is stored in the project.

## Signing

Signing is machine-local. Debug and Release include the git-ignored
`Config/Local.xcconfig`; copy `Config/Local.xcconfig.example` there and set
`DEVELOPMENT_TEAM`, or select a team in Xcode and move the resulting value into
that file. Never commit a team ID or provisioning material. Product identifiers
use the `com.greatlove.rctl` namespace; `nobottomline` is reserved for GitHub
and GHCR coordinates.

## Build and test

Before the first build, from the repository root:

```sh
make deps-mobile           # installs or builds the terminal's VT engine (libghostty-vt), once
```

It needs only Xcode. When a prebuilt archive is published for the pinned
inputs, it is downloaded from this repository's GitHub releases, checked
against the SHA-256 pinned in `scripts/build-libghostty-vt.sh`, and unpacked
into `.derivedData/libghostty-vt`. Otherwise, or if anything about the
download does not match, the pinned Ghostty commit is fetched and built there
from source (a few minutes the first time), with a pinned Zig downloaded into
`.derivedData/tools` when a matching one is not on `PATH`.
`RCTL_GHOSTTY_PREBUILT=0` forces the source build. The commands below run it
first and return at once when it is current; Xcode shows "libghostty-vt is not
built. Run `make deps-mobile`" until it has run. Maintainers prepare the
archive with `scripts/publish-libghostty-vt.sh`;
[TERMINAL.md](../../docs/TERMINAL.md#prebuilt-archive) describes the checks
and the publishing steps.

```sh
make mobile-ios-test       # protocol fixtures and the package test suites
make mobile-ios-build      # Debug simulator + Release device builds, no signing
make mobile-ios-app-test   # unit, lifecycle and UI tests on a disposable simulator
make mobile-ios-typecheck-ios13  # API availability against the iOS 13 target
make mobile-test           # all of the above
```

Current Xcode refuses an iOS 13 deployment target, so the builds above run at
iOS 15 and would accept an API introduced in iOS 14 or 15 without complaint.
`scripts/typecheck-mobile-ios13.sh` closes that gap: it builds the four
packages for `arm64-apple-ios13.0-simulator` with `swiftc` and type-checks all
of `App/` in Debug and Release with warnings as errors, using the WebRTC
framework resolved in `.derivedData`. It proves that every API used without an
`#available` check exists on iOS 13; it does not link, run SIL diagnostics, or
show that the app behaves correctly on an iOS 13 device.

`scripts/test-mobile-ios.sh` creates its own simulator, runs the shared
scheme with ad-hoc signing (needed by Keychain; no Apple account), and deletes
only that simulator afterward. Extra arguments go to `xcodebuild`, for example
`-only-testing:RctlTests`. The equivalent commands from this directory:

```sh
# Simulator build (no signing)
xcodebuild -project Rctl.xcodeproj -scheme Rctl -configuration Debug \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath .derivedData \
  CODE_SIGNING_ALLOWED=NO build

# Unit + lifecycle + UI tests on a disposable simulator (ad-hoc signing for Keychain)
xcodebuild -project Rctl.xcodeproj -scheme Rctl -configuration Debug \
  -destination "platform=iOS Simulator,id=<udid>" -derivedDataPath .derivedData \
  -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= test
```

Create and delete your own simulator for tests (`xcrun simctl create …`);
never reuse or erase a personal one. The WebRTC binary package is resolved
into `.derivedData/SourcePackages`; seed it from another checkout with an APFS
clone (`cp -cR`) instead of downloading it again.

Build settings live in reviewed `.xcconfig` files under `Config/`, the scheme
is shared, and automation calls `xcodebuild`. Bazel and project generators are
not required unless the measured project graph later crosses the migration
criteria in [MOBILE-PLAN.md](../../docs/MOBILE-PLAN.md).

## Connection Reliability

The shared LAN/Relay session has a bounded recovery policy, not an always-on
background connection:

- Transient failures retry at most three times, after 1, 2, and 4 seconds. Each
  attempt repeats the capabilities/authentication preparation and replaces the
  old peer. The budget resets only on an explicit new connection or foreground
  resume, not on a brief successful connection. Certificate/authentication
  failures during HTTP preparation, protocol rejection, and input congestion
  do not trigger this recovery loop. Transport signaling failures use the same
  bounded budget and must pass HTTP preparation again before opening a socket.
- Every connection, interruption, suspension, and recovery returns to **View**.
  Re-entering **Control** always requires an explicit action.
- A decoded-frame observer samples frame arrival at most every 250 ms; a
  500 ms watchdog marks video stale after 3 seconds without frames and disables
  control. After 15 seconds without frames the peer fails and can reconnect.
  Frame time, session generation, and track identity are checked; a delayed
  first-frame notification alone cannot authorize input. This detects decoder
  progress, not proof that the GPU presented the frame.
- Sent touches and held keys are tracked by the transport. Leaving Control
  cancels queued input and sends their releases independently of the UI mode.
  Release delivery is best effort when the channel has already failed; it is
  not a guarantee of remote cleanup after network loss or process termination.
- Keyboard batches are admitted atomically, with a 10.5-second total scheduling
  window. The shared input queue permits at most 1,024 messages / 64 KiB, has
  one timer and coalesced drain work, and invalidates old queued generations.
  WebRTC's buffered bytes are limited to 64 KiB. Only intermediate touch moves
  may be dropped under backpressure; failure to send other input ends control
  visibly instead of silently losing a press or release.
- Session Controls displays per-second decoded FPS, video bitrate, interval
  packet loss, ICE RTT, and the selected Direct/TURN media route. Unavailable
  metrics remain unknown, not zero. The route is separate from LAN/Relay access:
  relay signaling can still negotiate direct media.
- Relay JSON reads enforce the 1 MiB bound while receiving, including error
  bodies. Declared oversize responses and redirects are rejected, cancellation
  aborts the task, and a 20-second total deadline bounds slow responses.

Closed and failed sessions show an explicit end/reconnect state, not an endless
loading indicator. Physical network handoff, forced TURN, long-running camera
sessions, and release delivery during an active gesture remain release gates.

## Devices And Pairing

Devices is the root of one `RCNavigationController`; pairing, the scanner, the
local-device editor, and the remote session are pushes with a working back
button and edge swipe. The screen draws the ambient background described in
[MOBILE-DESIGN.md](../../docs/MOBILE-DESIGN.md) and follows the Appearance
setting; the scanner and the remote stage are always dark. Saved local devices
show a best-effort reachability chip from the bounded capabilities probe, or
`Discovered` while their exact address is advertised; relay devices show
online, update, and compatibility state, and an unavailable relay device
explains why when tapped.

`Nearby` renders the opt-in discovery flow with explicit searching, empty,
permission-denied, unavailable, resolving, and checking states, and keeps
`Add by address` and `Stop` reachable in every state. Selecting a device
re-resolves it, then a decision sheet offers `Open in View mode`, `Save
device`, or a confirmed address replacement for a saved entry; the editor's
`Update address` mode shows the current and found addresses before anything
changes. LAN/Relay stays visible in the session header and Session Controls.

Pairing opens an intro with the three relay-admin steps, then a full-screen
scanner whose reticle follows the detected code, confirms a lock-on, and claims
the code in place. Non-pairing QR codes are rejected locally, a failed claim
ignores the same payload briefly, and paste plus torch are always available.

The Relay menu supports **Add relay** and switching between saved servers,
with a checkmark on the selected server. There is no fixed saved-relay count
limit. Each server keeps its own Keychain identity; device lists and volatile
tokens belong to the selected profile only. Removing one profile preserves the
others. **Delete relay** is the single destructive action: it revokes the
selected controller on its relay, then removes the profile and keys from the
phone. Local deletion waits for the relay's acknowledgement. When the relay
cannot confirm (offline, or the controller was already revoked from relay
admin, which the app recognizes by a rejected refresh credential) the app says
so and offers **Delete anyway**; nothing is removed until that choice. A
controller deleted only locally stays listed in relay admin until revoked there.

After pairing the app reports a bounded device profile to the relay (protocol
and schema version, install channel, the capability tokens this build supports,
hardware identifier and marketing name, iOS version and build, app version,
device name, locale, time zone, screen, CPU count and memory) and re-sends it
when that profile changes. Only a matching schema acknowledgement confirms
synchronization; older relays are retried at most every five foreground
minutes. The foreground heartbeat carries battery level and state, Low Power
Mode, thermal state, network type with metered/Low Data flags, the phone's
private Wi-Fi address, and memory available to the app. Disk space and boot
uptime are not collected for automatic reporting. Release install channel is
unknown rather than guessed. No vendor, advertising or hardware serial
identifiers leave the phone. Because iOS 16+ returns a bare "iPhone" as the
device name to apps without Apple's entitlement, a new controller is named
after its marketing model by default. Relay admin shows last-reported values
with their age in the controller's detail card. These reports are linked to a
persistent controller ID and are not anonymous.

Current controller name and permissions are refreshed from `/api/controller/me`
on refresh, heartbeat and session preparation. Identity and pairing credentials
are preserved. If permissions change during a negotiated session, it closes;
reconnection starts in View and never automatically starts camera or Control.

The selected relay receives a signed heartbeat every 30 seconds while the app
is active, including during a remote session. Backgrounding or switching relays
lets the old 90-second lease expire. Admin shows authorization separately from
Online/Offline and open signaling sessions. Legacy clients without heartbeats
have unknown presence. See [controller lifecycle](../../protocol/controller-lifecycle-v1.md).

The original single-profile store migrates automatically. Re-pairing an
already saved relay is rejected before making a claim; select its profile
instead. A session cannot reconnect through a different selected relay.

## Relay Administration

A controller paired with the `relay.admin` scope, on a relay that advertises
`controller.relay_admin_v1`, administers that relay natively. The wire
contract is [controller-admin-v1](../../protocol/controller-admin-v1.md); who
may grant the scope, and why, is in
[CONTROLLER-AUTH.md](../../docs/CONTROLLER-AUTH.md#relay-administration).
Nothing changes for other controllers.

**Where it lives.** Devices shows a **Relay administration** row in the relay
section (pending approvals or an available relay update as its badge) and
**Manage relay** in the Relay menu. Both open the hub
(`RelayAdminViewController`, route `.relayAdmin(section:)`): the relay's
identity, attention items and eight areas (Overview, Devices, Enrollment,
Controllers, Guest access, Sessions, Activity, Updates). Item details are
routes too (`.relayAdminDevice`, `.relayAdminController`,
`.relayAdminSession`); forms and screens that hold a secret are pushed, never
routed. Code is in `App/Features/RelayAdmin` and `App/Core/RelayAdmin`.

**Layout.** Compact widths show the hub as one list and push the chosen area.
A regular size class at least 700 pt wide turns the hub into a sidebar with
the area embedded beside it; resizing moves that screen between the column
and the navigation stack without rebuilding it. Drill-downs always push onto
the app's single `RCNavigationController`, so Back and the edge swipe behave
as everywhere else. `UISplitViewController` is not used: its column API needs
iOS 14, and it brings navigation stacks of its own beside the app's one.
Three bases keep screens consistent:

- `AdminSectionViewController` for areas and item details: collapsing title,
  pull to refresh, skeleton, empty and failed states with Retry, a stale-data
  notice, polling while visible, and confirm → device-owner prompt → action →
  toast through `perform`;
- `AdminColumnsSectionViewController` for details that split into two columns
  on wide windows (up to 960 pt; sections listed once in reading order);
- `AdminPageViewController` for pushed forms and secret screens: pinned commit
  bar, keyboard avoidance, no loading states of its own.

**Data.** `RelayAdminModel` (owned by `AppEnvironment`) has one store per
area. A store keeps its last value when a refresh fails, and screens show it
with a notice instead of an error page. Stores poll only while a visible
screen holds a polling token and the scene is active, and reset when the relay
identity changes or administration is lost. Mutations refresh the areas they
affect; nothing is retried automatically. Requests go through
`ControllerAppModel.authorizedRequest`: shared token refresh, one retry after
401, and results discarded after a relay switch. Every action that confirms,
asks for the device owner or holds a draft captures the relay first and runs
through `RelayAdminModel.run(on:)`; after a switch both the stores and the
live service drop it before anything is sent. A screen is busy from the first
tap until the relay answers, and leaving it cancels a pending device-owner
prompt. Showing the screens is only a UI gate: the relay checks the scope on
every request, and `403 insufficient_scope` re-reads `/me` so the screens
close at once.

**Device-owner authentication.** Face ID or the passcode is asked for right
before an action that creates a secret or grants access: pairing codes,
enrollment tokens and packages, guest links, permission changes, approving a
device, local network access, respring, starting a device or relay update,
turning on automatic relay updates, and moving their maintenance hour while
they are on (a new hour can start an install within the minute). Revocation,
deletion, signing out browser sessions, clearing history and renaming only
confirm: an emergency removal is never slowed down, and none of them grants
anything.

**Secrets.** Pairing codes, enrollment tokens, guest links and packages are
returned once and are presented by the screen that created them; they are
never routed, logged or stored. A snapshot shield covers those screens while
the scene is inactive. Copies are local-only and expire, including Copy from
selectable secret text, which offers nothing else (no Share, Look Up or
Translate). Share sheets leave out the system Copy, Reading List and similar
synced destinations. Packages stream into an owner-only, app-private
directory that is deleted after sharing, on any failure or cancellation,
when administration closes, and at the next launch if the app died first;
cancelling one share target keeps the file until the sheet closes. Every way
out of a pairing code (Done, Back, the edge swipe, the VoiceOver escape)
closes it on the relay it was created on, unless the relay already answered
that it is closed: a controller that looks like the claimant, or the phone's
clock, is not proof. After a relay switch or loss of administration no
request may reach that relay, so an open code expires on its own.

**Relay behaviors the app works around.** Approving a pending device while it
is offline makes the relay store a credential it can no longer deliver, and
the device is then refused for good, so Approve is offered only for connected
devices and is otherwise shown disabled with the reason. Signing out a browser
session stops new requests but does not close sockets it already opened
(terminal, live control), so the confirmation says so instead of promising a
disconnect.

**Demo and tests.** `DemoRelayAdminService` is an in-memory relay with
mutations behind `--rctl-demo --rctl-route=relay-admin`
(`--rctl-admin-section=<area>`, `--rctl-device-auth=allow|deny|cancel`); it
backs UI tests and screenshots and touches no network, Keychain or stored
data. Unit tests use `RelayAdminModelHarness` and `ScriptedRelayAdminService`
(`Tests/RelayAdmin/RelayAdminTestSupport.swift`) for failures, held requests
and call counts. `make mobile-ios-typecheck-ios13` checks this code against
the iOS 13 API surface (see [Build and test](#build-and-test)).

## Local Network

Choose **Add local device**, enter its private IP (port 8080 by default), and
optionally name it. Connect checks device capabilities, saves the address, and
opens video in View mode. Control requires an explicit mode change. Long-press a
saved device to edit or remove it; separate devices may share a port.

The public LAN-only `.deb` is sufficient. No VPS, domain, certificate setup,
controller identity, or relay enrollment is needed. The current unauthenticated
HTTP/WS device API is for trusted networks only. Relay credentials are never
sent to LAN; relay failures never automatically fall back to local control.
Manual entry accepts only private IPv4 and bracketed IPv6 ULA literals; Bonjour
resolves and validates private IPv4 before connecting. Link-local IPv6 is not
implemented. See [MOBILE-LAN.md](../../docs/MOBILE-LAN.md) for qualification
limits.

Simulator supports paste pairing and validates application lifecycle, but
physical devices are required to qualify QR capture, hardware decode, and
network behavior. Debug builds launched with
`RCTL_CONTROLLER_ALLOW_INSECURE_LOOPBACK=1` or `--rctl-allow-insecure-loopback`
may pair only to an explicit loopback HTTP relay origin. Release builds ignore
both relay opt-ins and require HTTPS for relay profiles. Explicit validated LAN
connections are a separate path.

## Release Qualification

Before distributing the application, verify on a physical controller iPhone and
controlled iPad:

1. QR claim, process restart, Keychain restore, and refresh recovery.
2. Screen and camera H.264 rendering over direct ICE and TURN relay paths.
3. Expected scoped DataChannels and rejection of unavailable scopes.
4. Touch, paced text input, special keys, and mode gating in foreground apps.
5. Repeated connect, mode switch, background/foreground, and force-close cleanup.
6. At least 30 minutes of video with frame, thermal, memory, and reconnect data.
7. Launch, scrolling and pushes on the oldest supported phone (iOS 13 on
   `arm64`), not only on a current iPad.

The current product slice does not yet implement Unicode clipboard input, audio
consumers, files, or statistics export. These are tracked product increments;
a successful build is not a release qualification.

## Regression Tests

`make mobile-ios-app-test` runs both test targets on a temporary simulator.
Xcode, Node.js, and an installed iOS simulator runtime are required. By
default the newest iOS 16+ runtime is used; `RCTL_IOS_TEST_RUNTIME=15.5`
selects an exact installed runtime the app supports (iOS 13+), for example to
exercise back-deployed Swift concurrency.

`RctlTests` holds HTTP responses with `URLProtocol` on per-test sessions
and uses isolated Keychain and UserDefaults namespaces. It covers profile
removal during refresh/device-list requests, stale operation cleanup, shared
concurrent refresh, terminal control cleanup, fresh-frame control gating, the
three-attempt recovery budget, retry cancellation on background, and explicit
control re-arming after interruption. LAN tests cover bounded capability reads,
cancellation, address persistence/deduplication, invalid saved data, and
credential isolation. Design-system and screen tests cover layout, menus,
dialogs, sheets, render coalescing, and color contrast. By default no real
relay or physical device is contacted.

`RctlUITests` drives the app through the system event pipeline: taps,
long presses, press-and-drag menu selection, typing, pull to refresh, and sheet
swipes. It uses Debug launch arguments and seeded launch-argument defaults, so
it never touches stored data or the network.

Set `RCTL_LAN_TEST_ADDRESS` to an owned device's private address to opt into
real LAN video, live Direct-route diagnostics, and suspend/resume testing
(no touch or keyboard input).

Realtime package tests also exercise foreign PeerConnection callbacks through a
loopback WebSocket endpoint and invalidate already queued main-thread events.
Pure-state regressions cover input admission, ordered release generation,
cancelled keyboard batches, frame freshness, and statistics counter resets.
Client tests cover exact/oversized/unknown-length/error responses and
cancellation; a real loopback HTTP server verifies header rejection and
redirect refusal after only one body byte, without waiting for the advertised
body to complete. Peer ownership checks happen on the transport queue; public
start/stop invalidate event delivery synchronously, and the app receives events
directly on MainActor. Refresh results are committed only to the profile
generation that requested them.

Refresh keeps the sender-constrained secret stable while renewing its
inactivity expiry and replacing the access token. A process that dies before
committing the response to Keychain can safely repeat the operation with a
fresh signed nonce.

## Debug Launch Arguments

Release builds ignore these; Debug reads them through
`App/Application/DebugLaunch.swift`:

- `--rctl-route=pair|scan|local|edit|save|replace|first-local|remote|gallery`
- `--rctl-push=local|pair` — animated push 1.5 s after launch with a black marker (latency measurement)
- `--rctl-appearance=system|warm|console`
- `--rctl-demo` — screens that support it render synthetic fixtures (no network, no stored data)
- `--rctl-scanner-demo` — scripted QR detections in the scanner (`--rctl-scanner-demo-script=idle` keeps it searching)
- `--rctl-scanner-state=denied|unavailable`, `--rctl-pairing-action=paste|claim-invalid` — camera-less scanner states and pairing actions without network
- `--rctl-editor-error` / `--rctl-editor-pending` — local device editor error and checking states without network (`--rctl-editor-focus=address|name` focuses a field)
- `--rctl-remote-demo=connecting|live|control|camera|failed|reconnecting|stalled|ended|keyboard|tools|lock|source-menu|missing|cycle` with `--rctl-route=remote` (`--rctl-remote-demo-path=relay`, `--rctl-remote-demo-orientation=landscape`) — remote session states without a connection
- `--rctl-demo=first-run|nearby-denied|nearby-searching|nearby-empty|relay-loading`, `--rctl-demo-menu=<menu or dialog>`, `--rctl-demo-sheet`, `--rctl-demo-cycle`, `--rctl-scroll=<pt>` — Devices screen fixtures, menus and states
- `--rctl-allow-insecure-loopback` / `RCTL_CONTROLLER_ALLOW_INSECURE_LOOPBACK=1` — loopback HTTP relay for tests
- `--rctl-devices-script=discovery` — Devices turns Nearby discovery on, restarts, stops and starts it again on a timer (no `--rctl-demo`); `--rctl-landscape` — rotates to landscape on iOS 16+
- `--rctl-route=relay-admin` with `--rctl-demo` (`--rctl-admin-section=overview|devices|enrollment|controllers|guests|sessions|activity|updates`) — relay administration on the in-memory demo relay: synthetic profile with `relay.admin`, no network, no Keychain or stored data
- `--rctl-device-auth=allow|deny|cancel` — device-owner prompts answer without Face ID or a passcode
- `--rctl-admin-guests=create|search|edit|conflict|invitation|qr|ended|revoke` with `--rctl-admin-section=guests` — opens a guest access form, state or invitation once the demo relay has loaded; `--rctl-admin-guests-scroll=<pt>` scrolls a guest form
- `--rctl-demo-pairing=claim` — the demo relay claims a new controller pairing code 4 s after it is created (shows the claimed state)
- `--rctl-route=gallery` with `--rctl-gallery=<section id>` (`primitives`, `lists`, `admin`, …) — design-system specimens; `--rctl-gallery-part=<part>[@<skip>]` narrows primitives, `--rctl-gallery-scroll=<pt>` scrolls, `--rctl-gallery-open=<specimen>[,…]` opens menus, dialogs or `ambient`, `--rctl-gallery-cycle` steps through menus
- `--rctl-gallery-lists-press|focus|autoplay`, `--rctl-chrome-scroll=<key>`, `--rctl-chrome-demo=pulse|pull|refreshing`, `--rctl-ambient-paused`, `--rctl-ambient-idle=<s>`, `--rctl-ambient-resize`, `--rctl-ambient-live-resize`, `--rctl-ambient-overlay` — gallery list, chrome and ambient-background poses for screenshots

## Architecture

```
Rctl.xcodeproj   Checked-in app graph and the shared `Rctl` scheme
Config/          Reviewed Base/Debug/Release settings; ignored Local.xcconfig
Modules/         RctlProtocol, RctlClient, RctlRealtime (local Swift packages)
Tools/           App icon renderer and the Lucide icon generator
App/
  Application/   AppDelegate, SceneDelegate, AppEnvironment, AppRouter, RCNavigationController, DebugLaunch
  Core/          Domain models (auth, presence, LAN, sessions)
    RelayAdmin/  Relay administration service, model, per-area stores, formatting
    Security/    Device-owner authentication, secret pasteboard, snapshot shield, QR, share files
  DesignSystem/
    Tokens/      RCColor, RCTypography, RCSpace/RCRadius/RCLayout, RCMotion, RCShadow, RCHaptics, RCAppearance
    Foundation/  RCView/RCControl base classes, RCLabel, RenderScheduler
    Icons/       RCIconGlyph (generated), RCIcon, RCIconView
    Components/  Buttons, indicators, surfaces, lists, inputs, chrome (top bar, ambient, refresh)
    Overlays/    RCMenu, RCContextMenuInteraction, RCSheet, RCDialog, RCToast
  Features/      Devices, Pairing, LocalDevice, Remote, RelayAdmin, Gallery (DEBUG)
  Resources/     Info.plist, assets, launch screen, privacy manifest
Tests/           XCTest target (hosted)
UITests/         XCUITest smoke tests with real taps, long presses, typing and swipes
```

The project uses Xcode file-system synchronized groups: every file under
`App/`, `Tests/` and `UITests/` is part of its target automatically. Do not add file
references to `project.pbxproj`.

**Models.** `Core/` holds `ObservableObject` models (`ControllerAppModel`,
`LocalDevicesModel`, `RemoteSessionModel`, …) with revision and cancellation
logic. They are the only place that talks to the packages. Their behavior is covered by the lifecycle tests; change
them only with a matching test.

**Screens** are `RCViewController` subclasses created by `AppRouter` from a
typed `AppRoute`. Each receives the scene's `AppEnvironment` (models, router,
appearance, lifecycle). Screens observe models through `RenderScheduler`,
which coalesces `objectWillChange` into one `render()` per run-loop turn; a
screen's `render()` diffs the new state into existing views and never
recreates the hierarchy. Pure "view state" builders (model → display values)
are kept free of UIKit so they can be unit-tested.

**Navigation.** One `RCNavigationController` rooted at Devices, bar hidden,
edge-swipe back preserved (`allowsInteractivePop` lets a screen veto it).
Status bar style, home indicator and deferred screen edges follow the top
screen. Pairing success pops to Devices (`AppRouter.startObservingPairing`).

**Presence and global errors.** `AppEnvironment` owns the presence heartbeat
(runs while the scene is active and a relay is selected, restarts on identity
change) and presents `presentedError` / local-device errors as dialogs.

## Design language

"Warm instrument": calm grounds, precise hairlines, one signal color, motion
that explains cause and effect. A small set of composable primitives on
semantic tokens; no decoration without a job.

- **Palette.** The web client's two token sets (`web/src/index.css`):
  *Warm* (parchment, ink, terracotta signal, sage online) and *Console*
  (charcoal, amber signal, green online). Front-door screens follow the
  Appearance setting (System / Warm / Console); the remote stage and camera
  scanner are always Console on black. Use `RCColor` tokens only. Grounds
  and fills match the web exactly; text is native-only WCAG AA: a slightly
  deeper `textTertiary`, and `successText` / `accentText` / `dangerText` for
  tone text and glyphs on soft washes (badges, callouts, destructive rows).
  `textQuaternary` is for placeholders, disabled items and decoration only.
  `Tests/Tokens/RCColorContrastTests` enforces the ratios and documents the
  one exception (labels on the Warm terracotta fill, raised under Increase
  Contrast).
- **Type.** San Francisco with tightened tracking on large sizes; SF Mono for
  addresses and metrics; tabular digits for live numbers. `RCTextStyle`
  covers everything; all styles support Dynamic Type with sane caps.
- **Shape.** Continuous corners: 12 controls, 16 cards, 20 menus/toasts,
  26 sheets/dialogs. 1 px hairline borders (`line`), strong borders
  (`lineStrong`) only on inputs and secondary buttons.
- **Depth.** Two quiet elevations: cards (contact + soft ambient shadow) and
  overlays (menus, dialogs, sheets). Shadows always from explicit paths. No
  glassmorphism and no blur over animated content.
- **Icons.** Lucide, 2 px optical stroke at 24 pt (thinner at small sizes),
  tinted by tokens. Every icon-only control has an accessibility label.
- **Motion.** Springs from `RCMotion` (`standard`, `snappy`, `smooth`,
  `bouncy`), interruptible property animators, Core Animation for anything
  continuous. Press feedback within 1 frame. Under Reduce Motion movement
  becomes a short crossfade. Haptics follow `RCHaptics` semantics.
- **Layout.** 20 pt gutters, 620 pt readable column on wide screens, 44 pt
  minimum hit targets, content respects safe areas and the keyboard.

## Performance rules

1. No work on the main thread that scales with time: continuous effects run
   on the render server (Core Animation) and pause off-screen.
2. Never rebuild view hierarchies on state change; diff into existing views.
   Frame-based layout (`layoutSubviews` + `sizeThatFits`) in lists and in
   chrome that updates frequently; Auto Layout only in static forms.
3. Shadows need `shadowPath`; no `masksToBounds` + `cornerRadius` on views
   with shadows; avoid offscreen passes (masks, group opacity on big trees,
   `shouldRasterize` on changing content).
4. Resolve dynamic colors into layers in `updateAppearance()`; wrap
   non-animated layer writes in `withoutImplicitAnimations`.
5. Cache fonts (`RCTypography`), icon paths/images (`RCIcon`), and text
   measurements that are reused during layout.
6. The video path (`RctlRemoteVideoView`) is owned by RctlRealtime; the
   remote screen must not add layers, blurs or transforms above the video
   that force recomposition every frame beyond simple opaque chrome.
7. Launch does no network, discovery or WebRTC work before first frame.

## Accessibility

VoiceOver labels, traits and values on every control; state is never color
alone (badges have text); Dynamic Type through `RCLabel`/`RCTypography`;
Reduce Motion honored by all motion helpers; 44 pt targets; `View` mode
blocks all remote input and is the default after every (re)connection.
