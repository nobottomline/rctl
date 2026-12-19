# Documentation

## Start Here

- Installing or choosing a connection mode: [project README](../README.md).
- Changing the project: [development guide](DEVELOPMENT.md) and
  [contribution guide](../CONTRIBUTING.md).
- Reporting a vulnerability: [security policy](../SECURITY.md).
- Platform support and package selection: [portability](PORTABILITY.md) and
  [rootless installation](ROOTLESS.md).
- Cutting releases and deploying relay candidates: [releasing runbook](RELEASING.md)
  and [qualification gates](QUALIFICATION.md).

## Guides & Operations

- [SECURITY.md](SECURITY.md): trust boundaries, principals, LAN/relay-only policy, and recovery.
- [SETUP.md](SETUP.md): VPS wizard, managed server updates, lifecycle operations, and recovery.
- [RELAY.md](RELAY.md): relay protocol, manual unmanaged deployment, and transport routing.
- [UPDATES.md](UPDATES.md): signed transactional device updates and catalog format.
- [APT-REPOSITORY.md](APT-REPOSITORY.md): public Cydia/Installer/Sileo/Zebra feed,
  signing, release synchronization, and relay-package isolation.
- [RELEASING.md](RELEASING.md): step-by-step release, preview, and unmanaged VPS relay deployment runbook.
- [QUALIFICATION.md](QUALIFICATION.md): immutable release qualification gates and report schema.

## Architecture & Feature Contracts

Start with [ARCHITECTURE.md](ARCHITECTURE.md) for process ownership and data
flow, then read the feature document for the code being changed.

- [TRANSPORT.md](TRANSPORT.md): WebRTC and DataChannel architecture.
- [TAILSCALE.md](TAILSCALE.md): optional private-network integration, user choices,
  embedded prototype boundaries, and qualification gates (not yet shipped).
- [WEB-DESIGN.md](WEB-DESIGN.md): shared design language, layout decisions, and
  constraints of the relay admin and device control web clients.
- [MOBILE.md](MOBILE.md): native iOS/Android controller architecture, authentication,
  media ownership, and delivery gates.
- [MOBILE-PLAN.md](MOBILE-PLAN.md): monorepo layout, implementation sequence,
  qualification gates, and mobile release boundaries.
- [MOBILE-DESIGN.md](MOBILE-DESIGN.md): native information architecture,
  interaction model, visual system, states, and accessibility gates.
- [CONTROLLER-AUTH.md](CONTROLLER-AUTH.md): native pairing, P-256 proof of
  possession, scoped tokens, `relay.admin`, recoverable refresh, replay protection,
  and revocation.
- [GUEST-ACCESS.md](GUEST-ACCESS.md): temporary browser invitations, fine-grained
  device permissions, owned operations, immediate revocation, and qualification
  boundaries.
- [MOBILE-LAN.md](MOBILE-LAN.md): implemented direct-IP/Bonjour connection,
  LAN/Relay indicator, and qualification; [MOBILE-LAN-PLAN.md](MOBILE-LAN-PLAN.md):
  delivery gates and the separate authenticated local-pairing work.
- [MEDIA.md](MEDIA.md), [CAM.md](CAM.md), [AUDIO.md](AUDIO.md), and
  [VIRTUAL_MIC.md](VIRTUAL_MIC.md): media ownership and lifecycle.
- [TERMINAL.md](TERMINAL.md): terminal protocol and relay tunneling.
- [KEYBOARD.md](KEYBOARD.md) and [POINTER.md](POINTER.md): Game keyboard,
  captured mouse, input leases, and physical-device evidence.

## Wire Protocols

Versioned schemas, fixtures, and generated constants live in
[protocol/README.md](../protocol/README.md):

- [signaling-v1.md](../protocol/signaling-v1.md): WebRTC signaling messages and state machine.
- [discovery-v1.md](../protocol/discovery-v1.md) and [local-auth-v1.md](../protocol/local-auth-v1.md): Bonjour discovery and gated local-auth proposal.
- [controller-lifecycle-v1.md](../protocol/controller-lifecycle-v1.md) and [controller-admin-v1.md](../protocol/controller-admin-v1.md): native controller presence, self-revocation, and `relay.admin` wire contract.
- [guest-operations-v1.md](../protocol/guest-operations-v1.md): protected guest DataChannel operations and cancellation.
- [controller-operations-v1.md](../protocol/controller-operations-v1.md): native controller operations over the relay, with the [transfer](../protocol/datachannel/controller-transfer-v2.md) and [terminal](../protocol/datachannel/controller-terminal-v1.md) channels.

## Records (Version-Scoped, Historical)

Historical qualification records and design reviews describe evidence for a
specific release or milestone; they are not substitutes for the current
architecture and feature contracts.

- [ROOTLESS-RELEASE.md](ROOTLESS-RELEASE.md): version-scoped rootful/rootless device candidate and release evidence.
- [SETUP-QUALIFICATION.md](SETUP-QUALIFICATION.md): version-scoped VPS wizard lifecycle evidence.
- [CONTROL-QUALIFICATION.md](CONTROL-QUALIFICATION.md): orientation, macro playback, and control-surface evidence.
- [MOBILE-LAN-REVIEW.md](MOBILE-LAN-REVIEW.md), [MOBILE-LAN-PLAN-CLAUDE.md](MOBILE-LAN-PLAN-CLAUDE.md), and [MOBILE-LAN-PLAN-CODEX.md](MOBILE-LAN-PLAN-CODEX.md): archived LAN planning and cross-review notes.
- [room-mic-respring.md](room-mic-respring.md): open investigation note for room-mic / mediaserverd restart behavior.

## Reference Data

- [mediaserverd-capture-classes.txt](mediaserverd-capture-classes.txt): Objective-C runtime class dump collected during iOS 14 camera/audio boundary investigation.

Keep decisions and hard-to-discover constraints here, not a duplicate of the
source. Follow the [documentation rules](../AGENTS.md#documentation) when adding
or revising a page.
