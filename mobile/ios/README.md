# iOS Controller

The iOS controller is a UIKit application for iOS 13 and later, written in
Swift 6 with strict concurrency. It owns its views, rendering and lifecycle
directly, including WebRTC rendering and media integration. It does not wrap
the browser UI in a WebView. The app lives in `UIKitController/`; see
[its README](UIKitController/README.md) for the product contract, architecture,
design language and tests.

The Devices screen supports opt-in Bonjour discovery and manual private IP/port
connections, independently of relay pairing. Discovery validates DNS-SD results
before connecting; it does not authenticate ownership. LAN/Relay stays visible
throughout a session. A public LAN-only device package works
without a VPS. See [controller usage](UIKitController/README.md#local-network)
and the [LAN security and qualification notes](../../docs/MOBILE-LAN.md).

Multiple relay profiles are supported through the Relay menu, with isolated
credentials and explicit server selection. Existing single-profile installs
migrate without losing pairing. Saved relay count has no fixed product limit;
network work is limited to the selected relay and bounded local discovery.

The checked-in modules are:

- `Modules/RctlProtocol`: bounded native models for the shared wire contracts;
- `Modules/RctlClient`: QR pairing validation, P-256 request proofs,
  Secure Enclave/Keychain identity, refresh credential storage, and relay auth;
- `Modules/RctlRealtime`: vendor-isolated signaling, PeerConnection lifecycle,
  bounded DataChannels, and hardware-accelerated video rendering backed by an exact,
  checksum-verified XCFramework.

`UIKitController/RctlUIKit.xcodeproj` is the checked-in application graph; its
shared `RctlUIKit` scheme builds the app and runs both test targets. Run
package tests with `make mobile-ios-test`, build the app with
`make mobile-ios-build`, run unit, lifecycle and UI tests on an isolated
simulator with `make mobile-ios-app-test`, or run all checks with
`make mobile-test`.

Apple signing is machine-local. Copy `Config/Local.xcconfig.example` to
`Config/Local.xcconfig` and set `DEVELOPMENT_TEAM`, or select a team in Xcode
and move the resulting value into that ignored file. Never commit a personal
team identifier or provisioning material. Product identifiers use the
`com.greatlove.rctl` namespace; `nobottomline` is reserved for GitHub and GHCR
coordinates.

Ordinary contributors need Xcode and the repository only. The project consumes
local Swift packages; the sole generated media dependency is fetched at an
exact revision as a checksum-verified immutable artifact. No relay origin,
pairing payload, controller credential, signing identity, or captured media is
stored in the project.

Build settings live in reviewed `.xcconfig` files under
`UIKitController/Config`, the scheme is shared, and automation calls
`xcodebuild`. Bazel and project generators are not required unless the
measured project graph later crosses the migration criteria in
`docs/MOBILE-PLAN.md`.
