# Platform Portability

## Platform Status

The published stable baseline is rootful iPadOS 14.4 on iPad11,3 with unc0ver
and Substitute. Rootless is no longer build-only: physical testing on an iPad
Pro with iPadOS 15.5, ordinary Dopamine, and ElleKit includes LAN/relay control,
input, media, enrollment preservation, and signed updates. Exact versions and
limits are recorded in [Rootless Release Readiness](ROOTLESS-RELEASE.md).

Published versions and APT availability are tracked in the
[project status](../README.md#project-status); version-scoped evidence and open
gates are in [Rootless Release Readiness](ROOTLESS-RELEASE.md). Publication does
not qualify iOS 16, other hardware, or RootHide. See
[Rootless Installation and Testing](ROOTLESS.md) for build, installation, and
recovery. The rootful lane retains its existing deployment target and
installation paths.

## Build lanes

Keep one package identifier and produce separate artifacts:

| Lane | Package scheme | Minimum iOS | Package architecture | Tested injector |
|---|---|---:|---|---|
| Rootful | default | 14.0 | `iphoneos-arm` | Substitute |
| Rootless | `THEOS_PACKAGE_SCHEME=rootless` | 15.0 | `iphoneos-arm64` | ElleKit |

`mk/native-target.mk` selects the target for every native subproject. Rootless
uses separate `.theos/obj/rootless*` objects, `.theos/_rootless` staging, and
`packages/rootless/` output. The rootful default output is unchanged. Never
override these directories to share objects between schemes.

Runtime package paths use Theos/libroot via `core/platform/Paths.h`. The Dopamine
package and maintainer scripts use the standard `/var/jb` installation alias;
runtime library resolution also supports libroot's relocated prefix. This does
not qualify other bootstrap variants such as RootHide.

### Cross-queue C++ ownership in SpringBoard

The current toolchain's arm64e `std::shared_ptr` control block is incompatible
with the tested iOS 14 libc++ runtime: final weak-count destruction fails pointer
authentication. A standalone nested-block retirement fixture reproduced the
same failure without input injection; switching libc++ headers alone did not
resolve it. This surfaced during guest-session retirement in SpringBoard.

Private guest state and its registry use `RetainedState`, a non-polymorphic,
atomic strong-reference handle whose final destruction stays in the payload.
There is no weak-reference, aliasing or external-deleter API. This preserves
queued-work ownership without disabling pointer authentication or changing the
process/IPC boundary. `tests/RetainedStateTest.mm` exercises 10,000 nested queue
handoffs, registry retirement and exact-once destruction; run it on the affected
arm64e device as well as the host sanitizer lane. A host pass cannot detect the
old system runtime's authentication failure.

## Path ownership

Paths fall into three groups and must not be prefixed indiscriminately:

| Ownership | Examples | Rootless rule |
|---|---|---|
| Package/injector | tweak dylibs, inactive audio payload, `rctld`, LaunchDaemon | resolve below the jailbreak root |
| Persistent user data | relay preferences, recordings, media cache | keep under `/var/mobile` |
| Ephemeral/system | `/tmp`, `/var/run`, `/var/mobile/Media`, Apple frameworks | keep in the root filesystem namespace |

The rootless lane prefixes the loader's media library, playback-audio
payload and injection paths, package database access, package tools, shell, and
diagnostics. The daemon supplies the bootstrap's executable search path to its
children. File deletion protects the resolved jailbreak root and its ancestors.

`scripts/stage_package.py` finalizes rootless dependencies, launchd arguments,
and maintainer scripts before Theos prefixes the payload. Rootless executables
are signed at build time; installation and audio activation preserve those
signatures instead of applying the rootful on-device re-signing workaround.

The web client is a package asset: rootless installs it at
`/var/jb/usr/local/share/rctl/web/index.html`; rootful retains
`/var/mobile/rctl/index.html`. Relay identity, recordings, media caches, loopback
ports, and Unix sockets retain their existing locations.

Qualification and tooling boundaries:

- The complete runtime matrix on untested iOS/hardware/bootstrap combinations.
  Selected iPadOS 15.5/ElleKit results, including relay enrollment and control,
  are recorded in `ROOTLESS.md`; they must not be generalized to iOS 16 or RootHide.
- Wizard and update qualification belongs to the exact artifact set.
  Both package variants are supported by personalization and wizard staging;
  [SETUP-QUALIFICATION.md](SETUP-QUALIFICATION.md) records the candidate's
  fresh-host, upgrade, and recovery evidence and remaining gates.
- Transactional updates have physical update, runtime-failure rollback and
  watchdog recovery evidence for the tested rootless device; see
  `ROOTLESS-RELEASE.md`. The ordinary rootful SSH deployment helper remains
  inappropriate for rootless recovery.
- `scripts/audio.sh` is a rootful operator helper, not the rootless test entry
  point. Exercise audio through the web control client.
- APT distribution follows the stable GitHub release for both architectures;
  see [APT publication](APT-REPOSITORY.md). Distribution does not complete the
  open package-manager recovery checks.

## Private API policy

Every optional private UI hook must resolve its class and selector at runtime and
fail open. A missing hook may remove a cosmetic capability, but must not stop the
daemon, crash SpringBoard or break capture. Core paths such as screen capture,
touch injection, camera ownership, TCC behavior and audio session setup need an
explicit version adapter or a startup capability result; silently assuming the
iOS 14 ABI is not acceptable.

Camera and microphone privacy indicators are not hooked. They remain visible on
every supported iOS version whenever the corresponding sensor is active.

## Qualification matrix

For each supported iOS/jailbreak pair, validate on a physical device:

1. Install, upgrade, remove, userspace reboot and jailbreak re-enable.
2. SpringBoard and foreground-app injection with no safe-mode or crash loop.
3. LAN control while relay configuration is absent, invalid and active.
4. Screen H.264, input sender ID, orientation and lock/unlock recovery.
5. Front/rear still and live camera, app roaming, recording and lease cleanup.
6. Playback Listen, room-microphone Listen/Record, Talk and audio-session recovery.
7. Native privacy indicators for live/still camera and room-microphone capture.
8. Terminal, files, Photos, package/tweak inspection and path containment.
9. Public-package secret audit and personalized relay upgrade continuity.
10. Idle, memory, thermal and 30-minute media soak tests.

The tested rootless lane is ordinary Dopamine on iPadOS 15.5. CI already builds
separate rootful and rootless artifacts. Stable publication and APT admission
are separate gates tied to the exact package bytes, not to build success; see
[QUALIFICATION.md](QUALIFICATION.md) and [APT-REPOSITORY.md](APT-REPOSITORY.md).

## References

- Theos rootless package scheme: <https://theos.dev/docs/rootless>
- Theos package architecture rules: <https://theos.dev/docs/packaging>
- libroot relocated-jailbreak path API: <https://github.com/opa334/libroot>
- Dopamine supported iOS/device families: <https://github.com/opa334/Dopamine>
- ElleKit Substrate-compatible hook API: <https://github.com/tealbathingsuit/ellekit>
