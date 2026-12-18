# Changelog

Version headings may describe unpublished candidates. Release availability is
determined by GitHub Releases, not by the presence of a changelog entry.

## Unreleased

Changes since `0.4.5`:

### Added

- Native iOS relay administration for controllers with the `relay.admin` scope:
  devices, enrollment and pairing, controllers, guest access, browser sessions,
  activity, and relay updates. The relay advertises `controller.relay_admin_v1`;
  only a browser admin session can grant or remove the scope.
- Basic guest permission presets in the protocol registry and a generated Swift
  permission catalog.
- `scripts/release.sh` for release preflight, preparation, tagging, draft
  verification, preview and stable publication, and relay candidates, with
  `docs/RELEASING.md` as the single release runbook.
- `scripts/deploy-relay.sh` for verified relay deployment to an unmanaged
  systemd host, with backup, acceptance checks, and automatic rollback.

### Changed

- Performance and reliability work across the device runtime (capture, encode,
  audio, input, IPC, HTTP worker pool, WebRTC), the relay (WebSocket, tunnels,
  SQLite, authentication), both web clients, and the native iOS modules.
- Release workflows validate rollback tags up front, separate preview from
  stable publication, and publish in resumable stages.

### Fixed

- The local device service rejects cross-origin WebSocket handshakes on
  `/ws/term` and `/ws/signal`, and WebRTC file channels are isolated per session.
- Every relay admin route enforces the same-origin check; admin actions are
  attributed only to verified sessions; fresh browser sign-ins cannot be revoked
  by a controller.
- Bounded relay tunnel response buffers, segmented HTTP request parsing on the
  device, and connection-thread limits.
- The rootful iOS 14 build under Xcode 27 libc++.

The native iOS controller is in development and is not distributed. Device
packages, update catalogs and APT are unchanged until a release is published.

## 0.4.5

Published pre-release for opt-in testing; not GitHub latest and not in APT.
Changes since stable `0.4.4`:

### Added

- Temporary browser invitations for one device, with expiry, view-only presets,
  and 46 explicit permissions for input, audio, camera, files, media, terminal,
  and supported system operations. The relay and device enforce each operation.
- Admin management of guest grants and sessions. Permission changes, revocation,
  and expiry retire device authority and guest-owned resources; the admin shows
  whether device retirement has been confirmed.
- Automatic invitation entry into the themed device workspace, with compact
  permission-specific tools, responsive layouts, and clear reconnect, expiry,
  and owner-revocation states.
- Separate experimental tailnet qualification probes with authenticated HTTPS
  browser enrollment and terminal transport. These are opt-in engineering tools.

### Fixed

- An arm64e SpringBoard crash during asynchronous guest-resource retirement.
- Idle signaling disconnects, stale ICE events, and handling of rejected
  downloads and failed guest replies.
- Guest tool state and focus across panel changes, plus accurate expiry and
  permission-change presentation after connection teardown.
- Unmanaged TURN socket binding and deployment installation/log diagnostics.
- GitHub Actions workflow lint for relay candidate release notes.
- Vulnerable `fast-uri` and `brace-expansion` development dependencies in the
  protocol validator and admin lint toolchain.

Physical guest camera, input retirement, Talk audibility, partition recovery, and
rootless runtime qualification remain open; see `docs/GUEST-ACCESS.md`. Screen
video recording and guest package installation are not implemented product
features. Native controllers remain in development and are not distributed in
the device packages. Candidate builds do not advance stable catalogs or APT.

## 0.4.4

Consolidates the unpublished candidates and qualification prereleases below.
Changes since stable `0.3.2`:

### Added

- Ordinary Dopamine rootless support with a separate `iphoneos-arm64` package;
  rootful devices continue to use `iphoneos-arm`.
- Game Keyboard with held keys and WASD, plus captured mouse movement, buttons,
  and scrolling. Session loss releases held input.
- Device orientation locking, recorded-input playback pause/resume and JSON
  export, screenshot previews, and device volume controls.
- Personalized rootless packages and signed transactional device updates from
  relay admin, with rollback and preservation of device identity.
- Signed relay update discovery, installation from the admin page, and opt-in
  scheduled server updates with backup, health verification, and recovery.
  Device package installation still requires separate confirmation.
- Installer domain selection, public-address inference, optional Docker
  provisioning, clearer progress, and terminal-aware colors.
- Controller permissions, presence, audit history, Bonjour discovery, and an
  explicit LAN + Relay / Relay only access policy.

### Fixed

- Rootless screen orientation and touch geometry, video thumbnails, microphone
  recording, Talk playback, shell prompts, and duplicate tweak listings.
- Duplicate keyboard input, stuck modifiers, inverted trackpad scrolling, and
  input-session timeouts during mouse capture.
- Installing a package for an additional relay now preserves existing relay
  bindings and consumes the new enrollment instead of discarding it.
- TURN/TCP negotiation and RTP packet sizing; stale web clients can no longer
  survive package rebuilds. Experimental video pacing is not included.
- Controller pairing now validates relay identity and origin; permission changes
  invalidate stale sessions, and device updates reject downgrades.
- Interrupted relay updates recover before new work starts, updater connections
  survive service restarts, and failed scheduled releases are not retried in a loop.
- Consistent dropdowns, stable hover feedback, device-neutral labels, and a
  styled automatic-update checkbox. Unsupported HTTP-only sharing/copy actions
  are hidden while downloads remain available.

RootHide is not qualified. The native iOS controller remains in development;
it is not distributed in the device packages. Sustained intermittent Listen
noise testing remains open.

## 0.4.3

Host-update qualification prerelease B; not a stable release or APT promotion.

- Versioned successor to `0.4.2` for testing signed relay upgrades, retained
  identity, supervisor restart and recovery. No additional device-runtime
  changes are introduced by this qualification version.

## 0.4.2

Host-update qualification prerelease A; not a stable release or APT promotion.

- Added signed server-release discovery and a managed update supervisor, with
  admin-page installation, persistent job results, and opt-in scheduled relay
  updates. Device installation remains separately confirmed.
- Reject device update downgrades using Debian version ordering, including
  rootless qualification versions and package revisions.
- Preserve updater connectivity across service restarts, recheck release
  signatures on startup, and recover interrupted jobs before accepting updates.
- Fixed a terminal rendering race when cancelling domain selection with
  Ctrl+C or Ctrl+D, including while searching.
- Require separate managed-host update acceptance before stable publication.

## 0.4.1

Supersedes the unpublished `0.4.0` candidate and includes its changes below.
The earlier draft and tag are retained unchanged.

- Reduced screen and camera RTP fragment sizes to reserve space for IPv6,
  SRTP, and TURN overhead instead of relying on IP fragmentation.
- Always rebuild the device control client during packaging, so version or
  configuration changes cannot leave stale HTML in either package variant.
  A failed web build stops packaging rather than reusing an older client.
- Added release-build checks for video packet sizing, authorization ownership,
  and Talk playback recovery. Experimental video pacing was withdrawn and is
  not included in this candidate.

## 0.4.0

Changes since the last published release, `0.3.2`, including the unpublished
`0.3.3` and `0.3.4` work recorded below.

### Device and Web Control

- Added ordinary Dopamine rootless packages alongside rootful builds, with
  separate `iphoneos-arm64` / `iphoneos-arm` artifacts and a shared version.
- Added Game Keyboard for held keys and WASD, plus Capture Mouse for relative
  movement, clicks, and wheel input. Ownership leases release input on session
  loss; mouse movement uses a separate, bounded WebRTC channel.
- Added real device orientation locking and automatic rotation through the
  console and API, independently of the browser's visual rotation setting.
- Added pause/resume during recorded-input playback and JSON script export.
  Invalid or unsupported script actions are rejected instead of silently skipped.
- Added screenshot preview with a separate save action, device volume display,
  and custom alerts without a forced title. Renamed Photos to Media.
- Added Bonjour LAN discovery and an explicit `LAN + Relay` / `Relay only`
  access policy. Installing relay configuration alone does not disable LAN.
- Added signed APT repository publishing for Cydia, Sileo, Zebra, and Installer,
  with architecture-specific admission and release qualification gates.

### Relay and Updates

- Extended the setup wizard to provision both public package variants through
  install, upgrade, backup, restore, and recovery. Relay admin can now generate
  personalized rootless packages as well as rootful ones.
- Added architecture-bound rootless device updates with verified rollback,
  preserving relay identities and LAN policy. Rootless packages cannot be
  replaced by a rootful update catalog.
- Added visible wizard stages and timing, bounded TLS failure diagnostics, and
  preservation of recovery state when rollback cannot safely stop services.
- Added controller permissions, presence, device profiles, connection history,
  and attributed audit events. Large admin lists are virtualized, with view
  switches kept reachable outside scrolling content.
- Bound controller pairing to the relay identity and HTTPS origin. Permission
  edits invalidate stale sessions; authorization leases and transport-loss
  cleanup prevent disconnected controllers from retaining an unchecked session.

### Fixes

- Corrected sideways capture and touch geometry on the 12.9-inch rootless iPad
  Pro by normalizing the native panel before encoding.
- Fixed duplicate passcode digits and stuck keyboard modifiers after browser
  focus loss, and corrected inverted trackpad scrolling during mouse capture.
- Fixed rootless video posters, microphone recording startup, and repeated Talk
  speaker playback. Browser Talk sessions now report microphone failures and
  ignore stale callbacks from an earlier session.
- Hardened Listen capture against invalid PCM layouts, short buffers, and stale
  samples in silent renders; sustained intermittent-noise testing remains open.
- Fixed literal shell prompt escapes in the rootless terminal and duplicate
  tweak entries caused by scanning symlinked injection directories twice.
- Replaced shifting hover styles with scoped feedback, used the shared
  orientation dropdown, added copied-state icons, and removed the doubled
  battery percent sign.
- Hid image-copy and file-sharing actions when browser security requirements
  are unmet; Download remains available on local HTTP.
- Fixed TURN relay-address selection and valid zero-valued ICE role attributes
  being rejected, which blocked browser TURN/TCP connections to the device.
- Fixed stale relay-admin assets in builds and updated vulnerable dependencies.

### Native iOS Controller (In Development)

- Added a native controller with multiple relay profiles, QR pairing, LAN
  discovery, access-path indicators, multitouch, keyboard input, and media tools.
- Added orientation-aware video/input, session recovery with fresh-video input
  gating, bounded responses, and camera leases that stop capture on viewer loss.

RootHide is outside this rootless target. Native device TURN remains UDP-only;
browser Talk, image copy, and sharing still require a supported secure context.
See [release readiness](docs/ROOTLESS-RELEASE.md) for the remaining acceptance
checks; these changes do not imply that final release qualification is complete.

## 0.3.4

- Added the native mobile-controller protocol, QR pairing flow, proof-of-possession
  identities, least-privilege media scopes, and recoverable controller sessions.
- Added the iOS MediaProbe qualification app with native device discovery,
  WebRTC signaling, H.264 rendering, and bounded control DataChannels.
- Formalized versioned JSON wire contracts shared by relay, browser, and native
  clients, including forward-compatible capability validation.

## 0.3.3

- Added an administrator-controlled `LAN + Relay` / `Relay only` network policy.
  Relay-only mode binds the device API to loopback, requires an approved relay
  identity, uses confirmation-token mutations, and includes an SSH recovery path.
- Replaced opaque setup pauses with numbered, color-aware lifecycle progress,
  per-stage timing, terminal spinners, plain CI logs, and signal-aware
  cancellation that preserves rollback behavior.
- Reworked the project README around the verified one-command VPS setup and the
  public LAN-only package flow.

## 0.3.2

- Fixed interactive `curl | sudo sh` setup by reconnecting the verified wizard
  to the controlling terminal and added visible lifecycle progress.
- Added a release-gated, P-256 signed stable device-update catalog with exact
  target and rollback package verification.
- Added update target awareness so already-current devices are not offered a
  redundant transaction.
- Documented the intentional unauthenticated trusted-LAN/USB local-control
  contract and added contributor navigation across runtime components.
- Made release-signing key permission validation portable across GNU/Linux and
  BSD/macOS `stat` implementations.

## 0.3.0

- First qualified public package and self-hosted relay release.
