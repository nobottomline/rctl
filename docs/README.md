# Documentation

## Start Here

- Installing or choosing a connection mode: [project README](../README.md).
- Changing the project: [development guide](DEVELOPMENT.md) and
  [contribution guide](../CONTRIBUTING.md).
- Reporting a vulnerability: [security policy](../SECURITY.md).
- Platform support and package selection: [portability](PORTABILITY.md) and
  [rootless installation](ROOTLESS.md).
- Release status: [device candidate evidence](ROOTLESS-RELEASE.md) and
  [VPS lifecycle evidence](SETUP-QUALIFICATION.md). These distinguish tested
  artifacts from stable publication and APT availability.

## Architecture and Feature Contracts

Start with [ARCHITECTURE.md](ARCHITECTURE.md) for process ownership and data
flow, then read the feature document for the code being changed.

- [SECURITY.md](SECURITY.md): trust boundaries, LAN/relay-only policy, and recovery.
- [SETUP.md](SETUP.md): VPS wizard, lifecycle operations, and recovery.
- [RELAY.md](RELAY.md): relay protocol, deployment profiles, and transport.
- [UPDATES.md](UPDATES.md): signed transactional device updates.
- [APT-REPOSITORY.md](APT-REPOSITORY.md): public Cydia/Installer/Sileo/Zebra feed,
  signing, release synchronization, and relay-package isolation.
- [TRANSPORT.md](TRANSPORT.md): WebRTC/DataChannel architecture.
- [TAILSCALE.md](TAILSCALE.md): optional private-network integration, user choices,
  embedded prototype boundaries and qualification gates (not yet shipped).
- [MOBILE.md](MOBILE.md): native iOS/Android controller architecture, authentication,
  media ownership, and delivery gates.
- [MOBILE-PLAN.md](MOBILE-PLAN.md): monorepo layout, implementation sequence,
  qualification gates, and mobile release boundaries.
- [MOBILE-DESIGN.md](MOBILE-DESIGN.md): native information architecture,
  interaction model, visual system, states, and accessibility gates.
- [CONTROLLER-AUTH.md](CONTROLLER-AUTH.md): native pairing, P-256 proof of
  possession, scoped tokens, recoverable refresh, replay protection, and
  revocation.
- [GUEST-ACCESS.md](GUEST-ACCESS.md): temporary browser invitations, fine-grained
  device permissions, owned operations, immediate revocation and qualification
  boundaries.
- [MOBILE-LAN.md](MOBILE-LAN.md): implemented direct-IP/Bonjour connection,
  LAN/Relay indicator, and qualification; [MOBILE-LAN-PLAN.md](MOBILE-LAN-PLAN.md):
  delivery gates and the separate authenticated local-pairing work.
- [MEDIA.md](MEDIA.md), [CAM.md](CAM.md), [AUDIO.md](AUDIO.md), and
  [VIRTUAL_MIC.md](VIRTUAL_MIC.md): media ownership and lifecycle.
- [TERMINAL.md](TERMINAL.md): terminal protocol and relay tunneling.
- [WEB-DESIGN.md](WEB-DESIGN.md): the shared design language, layout decisions
  and constraints of the relay admin and the device control client.
- [KEYBOARD.md](KEYBOARD.md) and [POINTER.md](POINTER.md): Game keyboard,
  captured mouse, input leases, and physical-device evidence.
- [QUALIFICATION.md](QUALIFICATION.md): immutable release qualification.

Historical qualification records describe evidence for a specific release;
they are not substitutes for the current architecture and feature contracts.
Keep decisions and hard-to-discover constraints here, not a duplicate of the
source. Follow the [documentation rules](../AGENTS.md#documentation) when adding
or revising a page.
