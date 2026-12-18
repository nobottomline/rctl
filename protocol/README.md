# Wire Protocol Contracts

`protocol/` is the source of truth for contracts shared by the device runtime,
relay, browser, and native controllers. It contains data, schemas, fixtures, and
deterministic code generation; it is not a shared networking runtime.

`version.json` owns the protocol major/minor. Run:

```sh
node protocol/generate.mjs
node protocol/generate.mjs --check
cd protocol && npm ci && npm test
```

Generated files are committed so each owning toolchain can build independently.
CI rejects drift. A major mismatch is incompatible; a minor mismatch is a
feature-level warning and must remain usable through capability negotiation.

Fixtures contain no production hostnames, identifiers, credentials, or media.
`limits.json` records cross-implementation receive limits. JSON messages are
defined under `schemas/`; binary DataChannel framing and state machines are
defined in `datachannel/` and `signaling-v1.md`.

`discovery-v1.md` defines untrusted Bonjour hints, raw TXT limits and resolution
policy. `fixtures/discovery-v1.json` is a byte-exact fixture corpus exercised by
the native controller tests. `local-auth-v1.md` is a gated transport proposal,
not a shipped authentication protocol.

`controller-lifecycle-v1.md` defines signed controller self-revocation and
foreground presence, independently of device enrollment and authorization status.
`controller-admin-v1.md` defines relay administration by a controller with the
`relay.admin` scope.

`guest-permissions.json` owns the currently implemented browser guest vocabulary.
The generator emits identifiers for Go, C++ and both browser clients. These are
generated source contracts, not a shared authorization runtime. Unknown entries
fail closed; adding an entry requires device message validation, UI, lifecycle
and negative tests. Guest permissions are independent of native controller v1
scopes. See [temporary browser access](../docs/GUEST-ACCESS.md) for the target
vocabulary, staged rollout and qualification gates.

Within one protocol major, receivers ignore unknown object fields so a newer
minor can add metadata. Unknown message kinds and operations remain invalid and
must fail locally without invoking device behavior.

[Guest operations v1](guest-operations-v1.md) defines the protected guest
DataChannel, owned transfer handles and cancellation contract.

[Controller operations v1](controller-operations-v1.md) defines the scoped
native controller channels: `controller-operations` (typed RPC),
[`controller-transfer` v2](datachannel/controller-transfer-v2.md) (bulk bytes)
and [`controller-terminal` v1](datachannel/controller-terminal-v1.md) (root PTY).
`controller-operations.json` owns the scope→operation table, error codes and
confirmation rules; the generator emits it for the device (C++) and the iOS
client (Swift). The relay forwards scopes and never interprets operations, so it
receives no generated table. `check.mjs` replays the frame corpora through a
reference receiver and checks that every golden operation case agrees with the
table; the device dispatcher test executes the same operation cases.
