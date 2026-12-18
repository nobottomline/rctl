# rctl

Self-hosted remote control for jailbroken iPhones and iPads. Connect directly
over your local network, or from anywhere through a relay on your own VPS,
with no setup UI or secret entry on the controlled device.

[![Release](https://img.shields.io/github/v/release/nobottomline/rctl?style=flat-square&color=1f6feb)](https://github.com/nobottomline/rctl/releases/latest)
[![CI](https://img.shields.io/github/actions/workflow/status/nobottomline/rctl/ci.yml?branch=main&style=flat-square&label=CI)](https://github.com/nobottomline/rctl/actions/workflows/ci.yml)
[![License](https://img.shields.io/badge/license-Apache--2.0-555555?style=flat-square)](LICENSE)

[APT Repository](https://nobottomline.github.io/rctl-repo/) ·
[Documentation](docs/README.md) ·
[Security](docs/SECURITY.md) ·
[Changelog](CHANGELOG.md)

> [!WARNING]
> rctl provides root-level control of the device. Local port `8080` is
> unauthenticated by design: keep it on a trusted LAN or USB tunnel, and use
> the HTTPS relay for internet access. See the [security model](docs/SECURITY.md).

## Capabilities

| Area | Included |
| --- | --- |
| **Screen & input** | WebRTC H.264 screen streaming, multitouch, text and Game keyboard (held keys/WASD), captured mouse, hardware buttons, orientation lock, clipboard, app launch, and input macros |
| **Media** | System playback audio, room microphone, Talk intercom, foreground-app virtual microphone, front/rear live camera, still capture, and on-device recording |
| **Device access** | Root PTY terminal, bounded file transfer, Photos and video library with preview/download and confirmed deletion, and package/tweak inspection |
| **Access & updates** | Multi-device and multi-relay enrollment, revocable sessions, temporary scoped guest invitations *(in `0.4.5` pre-release)*, signed transactional device updates with watchdog rollback, and managed relay updates with backup and rollback |

## Requirements

| Component | Requirement |
| --- | --- |
| **Tested devices** | Rootful iPadOS 14.4 (`unc0ver` / Substitute, `iPad11,3`) and ordinary Dopamine rootless on iPadOS 15.5 (ElleKit, iPad Pro). Other hardware, iOS 16+, and RootHide are not qualified; see [PORTABILITY.md](docs/PORTABILITY.md). |
| **Device package** | `iphoneos-arm` (rootful) or `iphoneos-arm64` (Dopamine rootless). Separate packages, not interchangeable. |
| **Relay host** *(optional)* | Clean Debian/Ubuntu VPS, a domain or subdomain pointing to it, and open ports `80`/`443` (HTTPS), `3478` TCP/UDP (TURN), and `49160`–`49260` UDP (TURN relay range). |
| **Controller** | Modern browser (camera, microphone, and clipboard require HTTPS via the relay). A native UIKit iOS controller lives in [`mobile/ios/`](mobile/ios/README.md) *(in development, not yet distributed)*. |

## Quick Start

### Local network

Open the **[rctl APT repository](https://nobottomline.github.io/rctl-repo/)** on
your jailbroken device (Cydia, Sileo, Installer, or Zebra) and install `rctl`.
The package manager selects the matching architecture automatically. Direct
`.deb` downloads are also available in the
[latest GitHub release](https://github.com/nobottomline/rctl/releases/latest);
for Dopamine prerequisites, see [docs/ROOTLESS.md](docs/ROOTLESS.md).

After installation, open:

```text
http://<device-ip>:8080/
```

Public packages contain no relay address or credentials. Back up and retain
independent recovery access (such as SSH) before upgrading. Repository signing
and isolation are described in [docs/APT-REPOSITORY.md](docs/APT-REPOSITORY.md).

### Self-hosted relay

For access outside your local network, SSH to a clean Debian/Ubuntu VPS and run
the verified release bootstrap:

```sh
(
  set -e
  installer="$(mktemp)"
  trap 'rm -f "$installer"' 0
  curl --proto '=https' --tlsv1.2 -fsSL \
    https://github.com/nobottomline/rctl/releases/latest/download/install.sh -o "$installer"
  if [ "$(id -u)" -eq 0 ]; then sh "$installer"; else sudo sh "$installer"; fi
)
```

The Go wizard checks host prerequisites and DNS, deploys the digest-pinned
relay/Caddy/coturn stack, obtains TLS, and verifies persistence without a repo
clone or compiler.

1. Open the HTTPS admin URL printed by the wizard and sign in with the generated secret.
2. Select **Pair device** and download the private personalized `.deb`.
3. Install that `.deb` on the jailbroken device and delete the temporary file afterward.
4. Approve the pending device in the admin page (the device stores its long-lived relay credential automatically).
5. Open the device from the admin page.

For non-interactive installs, relay/device updates, backups, and recovery, see
[docs/SETUP.md](docs/SETUP.md).

## Project Status

| Channel | Current | Distribution | Scope |
| --- | --- | --- | --- |
| **Stable** | [`0.4.4`](https://github.com/nobottomline/rctl/releases/tag/v0.4.4) | [GitHub latest](https://github.com/nobottomline/rctl/releases/latest) · [APT](https://nobottomline.github.io/rctl-repo/) | Rootful (`iphoneos-arm`) and Dopamine rootless (`iphoneos-arm64`); release notes list open qualification checks |
| **Pre-release** | [`0.4.5`](https://github.com/nobottomline/rctl/releases/tag/v0.4.5) | [GitHub pre-release](https://github.com/nobottomline/rctl/releases/tag/v0.4.5) | Opt-in preview adding scoped guest invitations; physical guest, rootless, and clean-VPS checks remain open, and it does not advance `latest` or APT |
| **Source** | `main` | Build from source | Includes unreleased changes and the native iOS controller (`mobile/ios/`); not a published release |

Version-scoped evidence and publication gates live in
[docs/ROOTLESS-RELEASE.md](docs/ROOTLESS-RELEASE.md),
[docs/SETUP-QUALIFICATION.md](docs/SETUP-QUALIFICATION.md), and
[docs/QUALIFICATION.md](docs/QUALIFICATION.md).

## Network Modes

Relay-enrolled devices default to **LAN + Relay**, keeping local access working
even if the relay is unreachable. Because relay auth does not protect the
independent LAN port, an administrator can switch an approved online device to
**Relay only** in the admin menu before joining untrusted Wi-Fi. `rctld` then
binds `:8080` to `127.0.0.1`, preserves the policy across upgrades, and never
falls back to LAN silently. Establish independent recovery access (such as SSH)
first; see [docs/SECURITY.md#local-network-policy](docs/SECURITY.md#local-network-policy).

## Architecture

```text
  Browser / Native iOS App
     │                 │
     │ direct LAN      │ HTTPS / WSS + TURN (optional)
     │                 ▼
     │        Self-hosted Relay (Go + Admin UI)
     │                 │
     └────────┬────────┘
              ▼
            rctld  (root daemon: HTTP/WS, WebRTC, relay tunnels)
         ┌────┼─────────────────┬───────────────┐
         ▼    ▼                 ▼               ▼
   SpringBoard   Foreground App   mediaserverd   rctl-updater
   screen/input   camera / vmic   playback PCM   signed updates
```

`rctld` coordinates networking and transport while each iOS capability stays in
the process that owns it. Local and relay sessions use the same device APIs so
behavior does not drift between modes. See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## Documentation

| Goal | Guide |
| --- | --- |
| Install, upgrade, back up, or recover a VPS relay | [docs/SETUP.md](docs/SETUP.md) |
| Install or recover on Dopamine rootless | [docs/ROOTLESS.md](docs/ROOTLESS.md) |
| Review trust boundaries, LAN policy, and recovery | [docs/SECURITY.md](docs/SECURITY.md) |
| Understand process ownership and wire protocols | [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) · [protocol/README.md](protocol/README.md) |
| Build, test, or work on the native iOS controller | [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md) · [mobile/ios/README.md](mobile/ios/README.md) |
| Cut a release, preview, or relay candidate | [docs/RELEASING.md](docs/RELEASING.md) · [docs/QUALIFICATION.md](docs/QUALIFICATION.md) |
| Full documentation index | [docs/README.md](docs/README.md) |

## Build From Source

See [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md) for prerequisites, component
checks, and audited rootful/rootless package builds. Web, protocol, and relay
changes do not require a jailbroken device; native device packages require
macOS, Theos, pinned iOS SDKs, and `make deps`.

Deployment is separate from building: use `scripts/deploy.sh` for an authorized
rootful test device (never `make package install`), and follow
[docs/ROOTLESS.md](docs/ROOTLESS.md) for rootless devices.

## Security

Never publish a personalized `.deb`, relay database, signing key, or private
config. Report suspected vulnerabilities privately through
[GitHub private vulnerability reporting](https://github.com/nobottomline/rctl/security/advisories/new).
Supported versions and disclosure rules are in [SECURITY.md](SECURITY.md); the
product security model is in [docs/SECURITY.md](docs/SECURITY.md).

## Contributing

Read [CONTRIBUTING.md](CONTRIBUTING.md) for repository layout, PR rules, and
AI-assistance disclosure guidelines. Sanitize bug reports of device identifiers,
relay URLs, tokens, terminal logs, and personal media.

## License

Licensed under the [Apache License 2.0](LICENSE). Third-party components retain
their respective licenses and notices.
