# Controller Operations v1

Typed device operations for a scoped native controller over the relay. The
operation table, scopes, error codes and limits are data in
[`controller-operations.json`](controller-operations.json) and
[`limits.json`](limits.json); `generate.mjs` emits them for the device (C++) and
the iOS client (Swift). Golden cases live in
[`fixtures/controller-operations-v1.json`](fixtures/controller-operations-v1.json).
Bulk bytes use [controller-transfer v2](datachannel/controller-transfer-v2.md);
the root terminal uses [controller-terminal v1](datachannel/controller-terminal-v1.md).

## Channels and negotiation

The device creates the channels, as offerer, on the lease-authorized
PeerConnections of a scoped native controller. They never exist for guests,
for admin-browser or LAN sessions, or for a scoped open without
`authorization_revision` (a relay without leases).

| Label | Device feature | Created on |
| --- | --- | --- |
| `controller-operations` | `controller.operations_v1` | the screen and the camera PeerConnection |
| `controller-transfer` | `controller.transfer_v2` | the screen PeerConnection |
| `controller-terminal` | `controller.terminal_v1` | the screen PeerConnection, when the session holds `terminal` |

The screen and camera PeerConnections are separate sessions, each with its
own lease, limits and confirmation slot; the same scopes authorize the same
operations on both. The camera PeerConnection has no transfer, terminal,
`audio`, `room-mic` or `mic-in` channel. There the operations of the transfer
and terminal features answer `operation_unavailable`, and so do
`audio.playback.start` and `audio.microphone.start` (no channel would carry
the packets) and `talk.route.set`. Stopping and status reads of listening,
camera status and `camera.live.position` work on both. A client recognizes a
device that serves operations on the camera PeerConnection by the channel
opening there; no separate feature is advertised.

Recordings (`audio.record.*`, `camera.record.*`) work on the camera
PeerConnection only when the relay attested the controller's identity
([controller identity v1](signaling-v1.md#controller-identity-v1)): the
recording then belongs to the controller principal that the controller's
screen and camera sessions share, and `capture.download` on the screen
PeerConnection exports it. Without an identity they answer
`operation_unavailable` there, because the recording could never be exported
and would be discarded with that session. A client offers recording on the
camera PeerConnection only when the relay and the device both advertise
`controller.identity_v1`.

A device advertises a feature only when it serves that channel. A client offers
a relay capability only when the feature is advertised in the relay device
list, the channel is open and the scope is held; when the device does not
advertise the required controller channel feature, the client reports that a
device update is required rather than falling back to an HTTP tunnel. Older
controllers close unknown channel labels, so offering them does not disturb
older clients.

Scopes come only from the relay's protected open envelope. The relay needs no
route change: scopes, not client claims, authorize. `relay.admin` and
`device.update` grant nothing on these channels; `/v1/script` and arbitrary
HTTP paths are never reachable.

## Envelope

`controller-operations` is reliable, ordered, UTF-8 JSON text. Binary messages
are rejected with an uncorrelated `invalid_request`.

```json
{"id":1,"op":"clipboard.read","args":{}}
{"id":1,"result":{"text":"…","truncated":false,"bytes":12}}
{"id":1,"error":"permission_denied"}
```

- `id` is a positive integer no larger than 2^53−1, chosen by the client and
  unique among its outstanding requests. Replies may arrive out of order.
- `op` is a string of at most 64 bytes; `args` is a JSON object.
- A reply carries `result` (an object) or `error` (a code from
  `controller-operations.json`), never both.
- An error detected before a valid `id` (malformed JSON, oversize, nesting
  deeper than the limit, bad id) is sent without `id`. The device scans the
  nesting before it parses a request. Clients enforce the limits below, so
  this indicates a client defect, not a recoverable condition.
- Receivers ignore unknown object fields in requests and replies. Unknown
  operations are errors.
- The client never supplies authority. Arguments named `owner`,
  `authorization_revision`, `revision`, `scopes`, `deadline` or `device_id` are
  rejected with `invalid_argument`.

## Limits

| Limit | Value | Source |
| --- | --- | --- |
| Request | 49,152 bytes | `controller_request_bytes` |
| Request nesting (objects and arrays, the envelope included) | 16 levels | `controller_request_depth` |
| Reply | 65,536 bytes | `controller_reply_bytes` |
| Outstanding requests per session | 6 | `controller_in_flight` |
| Requests per second per session | 120 | `controller_requests_per_second` |
| Confirmation lifetime | 30 s | `controller_confirmation_seconds` |
| `input.text` | 512 bytes | `controller_text_bytes` |
| `clipboard.write` / `clipboard.read` text | 32,768 bytes | `controller_clipboard_bytes` |

Requests beyond the in-flight bound are answered `busy` immediately, not
queued; the admitted set is the queue. Every parsed request counts toward the
rate window, including refused ones. The device additionally bounds executing
controller work across all sessions and answers `busy` when it is full. Replies
are dropped, not queued, when the peer stops reading.

## Order of checks

1. Envelope: `invalid_request` (also for nesting beyond the limit), or
   `request_too_large` above the request limit.
2. Session: `access_ended` when the lease is retired or expired, `rate_limited`,
   then `busy`.
3. `unknown_operation` for a name outside the table. Nothing touches the device.
4. Reserved arguments: `invalid_argument`.
5. Scope: `permission_denied`.
6. Feature: `operation_unavailable` when the device does not serve the
   operation's feature (for example a files operation without
   `controller.transfer_v2`).
7. Arguments: `invalid_argument` (or `unsupported_text`). For
   `files.upload.begin` and `files.delete`, the write area follows:
   `protected_path`, then `outside_user_area` for a session without
   `terminal` (see [Files](#filesread-fileswrite-systemdestructive-terminal)).
8. Confirmation, for destructive operations and writes outside the user area:
   `confirmation_required`, then `invalid_or_expired_confirmation`.
9. Execution; the lease is checked again immediately before and after the
   device effect. A reply for retired work is never sent.

## Confirmation

Operations marked `confirm` in the table are destructive. The client first
calls `confirmation.issue` with `{"operation": "<name>", "args": {…}}` and
receives `{"token": "<opaque>", "expires_in": 30}`. It then sends the operation
with exactly the same arguments plus `"token"`.

- Issuing requires the target operation's scope and a device that serves it, and
  validates the target arguments, so a token is never spent on a refusal.
- The token is single-use, belongs to the session that issued it, expires after
  30 s, and binds the exact operation and its canonical arguments: the
  validated arguments the operation takes, with defaults applied. Unknown
  fields are not part of them, so a newer client's metadata does not change
  what a token authorizes. A write outside the user area is bound as such: a
  token issued for a user file does not authorize the same path once a link
  makes it a system path. A mismatching attempt does not consume it; a later
  exact use still works.
- A session holds one outstanding token; issuing replaces the previous one.
- `files.upload.begin` needs a token when `overwrite` is true or when its
  target is outside the user area; `files.delete` always needs one.
- `terminal.open` binds `{cols, rows}`; the iOS app requires LocalAuthentication
  before it asks for that token.

Confirmation cannot widen access and is not delegated from browser or LAN
confirmation state.

## Operations

Arguments not listed are ignored. Every result is an object.

### `screen.view`

| Operation | Arguments | Result |
| --- | --- | --- |
| `device.info` | — | SpringBoard device information, as the LAN owner sees it |
| `device.diagnostics` | — | `{categories:[{title, fields:[{label, value}]}]}`; contains no credentials |
| `screen.quality.get` | — | `{scale, fps, bitrate, stream_viewer_active}` |
| `screen.quality.set` | `scale` 0.25–1, `fps` 5–60, `bitrate` 300,000–20,000,000 | as `get` |
| `screen.snapshot` | — | transfer (PNG) — transfer v2 |

The screen encoder is shared. The last explicit writer (LAN `/config`, the
remote default applied when the first WebRTC viewer arrives, or a controller)
wins. `screen.quality.set` answers `stream_viewer_active` while a local
`/stream` viewer is connected: that viewer configures the encoder itself and a
remote controller must not downgrade it. The `state` channel gains an additive
`quality: {scale, fps, bitrate}` field once a profile has been applied; values
reported before the first one are the encoder defaults.

### `device.control`

| Operation | Arguments | Result |
| --- | --- | --- |
| `input.text` | `text` 1–512 bytes | `{typed}` |
| `device.brightness` | `value` 0–1 | `{ok}` |
| `device.orientation.get` | — | SpringBoard orientation state |
| `device.orientation.set` | `orientation` 0 (automatic) or 1–4 | as `get` |
| `apps.list` | `cursor` ≥ 0 | `{apps, total, next}` |
| `apps.launch` | `bundle` `[A-Za-z0-9._-]{1,256}` | `{ok}` |
| `apps.open_url` | `url` ≤ 2048 bytes | `{ok}` |
| `device.alert` | `title` ≤ 256 (no line break), `message` ≤ 1024, at least one | `{ok}` |
| `device.toast` | `text` 1–1024 | `{ok}` |
| `device.fx` | `effect` and its fields, below | `{ok}` |
| `clipboard.read` | — | `{text, truncated, bytes}` |
| `clipboard.write` | `text` 0–32,768 bytes (empty clears) | `{ok}` |
| `audio.output.get` | — | `{device, volume, saved}` |
| `audio.output.set` | `enabled` boolean | as `get` |
| `system.inventory` | `kind` `packages`, `tweaks` or `dylibs`; `cursor` | `{items, total, next}` |
| `system.pkg_meta` | `id` package identifier | repository metadata |
| `system.pkg_files` | `id`, `cursor` | `{files, total, next}` |
| `system.owner` | `path` absolute | owning package |

`input.text` types through the US keyboard layout: printable ASCII, tab and
line breaks. Any other character fails the whole request with
`unsupported_text`; nothing is typed. Each key is pressed and released before
the next one, so a lease loss mid-text leaves no key held. The device has no
Unicode insertion path; the LAN `/v1/type` silently skips such characters.

`apps.open_url` accepts any RFC 3986 scheme except `file`, and rejects
whitespace, control characters and credentials in the authority.

`device.fx` effects: `say` (`text`, `pitch` 0–2, `rate` 0–1; 0 is the voice
default), `sound` (`id` 1–65535, default 1007), `flash` (`times` 1–20, `color`
six hex digits), `banner` (`text`, `secs` 0.5–30) and `spook` (`text`).

Paged results contain as many entries as fit a 48 KiB budget (at most 500);
`next` is the cursor for the following page or `null`.

Muting the speaker with `audio.output.set` is restored when the session ends,
unless the LAN owner or another controller changed it since. A guest holding
the output reservation causes `resource_in_use`.

### `audio.listen`

| Operation | Arguments | Result |
| --- | --- | --- |
| `audio.playback.start` / `.stop` / `.status` | — | `{listening, capturing, listeners}` (+`available` for status) |
| `audio.microphone.start` / `.stop` / `.status` | — | same, for the room microphone |
| `audio.record.start` / `.stop` / `.discard` / `.status` | — | `{owned, recording, seconds, bytes}` |
| `capture.download` | `kind` `microphone` | transfer (M4A) — transfer v2 |

Listening is shared among owner-class principals (the LAN owner and each
controller session): capture starts with the first listener and stops only when
the last one leaves. Audio arrives on the existing `audio` and `room-mic`
channels; a listener whose lease is expired or retired receives no packet, and
a session without those channels cannot start listening. When no screen or
camera viewer is left, the LAN owner's listen ends with it; a controller that
still listens keeps the capture running.
Recording is exclusive: one owner holds the single recording artifact until it
discards it or its last session ends. The owner is the controller principal
when the relay attested the controller's identity (its screen and camera
sessions share the recording), otherwise the session. Starting fails with
`resource_in_use` while a guest, another controller or the LAN owner has a
recording armed or an unexported artifact. Starting again while this owner
records keeps that recording and returns its status; after `stop`, a start
replaces the artifact with a new recording. `stop` keeps the artifact for
export; `discard` deletes it. A guest's exclusive reservation causes
`resource_in_use` for every listen operation.

### `microphone.talk`

| Operation | Arguments | Result |
| --- | --- | --- |
| `talk.route.get` | — | `{mode, session}` |
| `talk.route.set` | `mode` `speaker`, `mic` or `both` | as `get` |

The route belongs to this session's `mic-in` channel; the device-wide route of
other sessions is unchanged. `session: false` means the device-wide route
applies because the session has not chosen one. Changing it discards PCM
queued for the previous destination.

### `camera`

| Operation | Arguments | Result |
| --- | --- | --- |
| `camera.live.status` | — | camera state plus `controlled`, `available`, `recording_owned` |
| `camera.live.position` | `position` `front` or `back` | as status |
| `camera.snapshot` | `position` | transfer (JPEG) — transfer v2 |
| `camera.record.start` / `.stop` / `.discard` / `.status` | — | camera state / `{owned, recording, record_ms, record_bytes}` |
| `capture.download` | `kind` `camera` | transfer (MPEG-TS) — transfer v2 |

The camera PeerConnection's track remains the live lease; these operations do
not start the camera. Switching and recording are exclusive per owner: the
first owner to switch or record takes camera control, and another controller
can watch but receives `resource_in_use` for both until that owner lets go.
The owner is the controller principal when the relay attested the controller's
identity, so the controller's screen and camera sessions share camera control
and the recording; camera control then ends with the principal's last camera
session (switching back to the screen frees it for others), the recording with
its last session. Otherwise the owner is the session, and control
taken on the camera PeerConnection makes the same controller's screen
PeerConnection receive `resource_in_use` until the camera session ends.
`camera_not_live` means no camera is running; a switch never restarts a camera
whose last viewer has left. `camera.record.start` while this owner records
keeps the recording. A recording is exported over controller-transfer, which
only the screen PeerConnection has: with an identity it may be made on either
PeerConnection and is downloaded on the screen one; without, `camera.record.*`
on the camera PeerConnection answers `operation_unavailable`. A camera that
stops (its last viewer left) finalizes the recording; the artifact stays with
its owner until it is discarded or the owner's last session ends. A guest's
camera reservation refuses control.

### `files.read`, `files.write`, `system.destructive`, `terminal`

A device that does not advertise their feature answers `operation_unavailable`,
and so does the camera PeerConnection for the transfer and terminal operations,
as well as a session whose controller-transfer or controller-terminal channel
the controller has closed (see their channel contracts).

| Operation | Scope | Arguments | Result |
| --- | --- | --- | --- |
| `files.list` | `files.read` | `path`, `cursor` | `{items:[{name, directory, size, mtime}], next}` |
| `files.stat` | `files.read` | `path` | `{name, directory, size, mtime, etag}` |
| `files.open` | `files.read` | `path`, `offset`, `etag` | transfer |
| `media.browse` | `files.read` | `type`, `cursor`, optional `q` (≤256 bytes), optional `refresh` (bool) | `{items, total, next, filtered?}` |
| `media.preview` | `files.read` | `id`, `rendition` | transfer (JPEG) |
| `media.original` | `files.read` | `id`, `offset`, `etag` | transfer |
| `files.upload.begin` | `files.write` | `path`, `size`, `overwrite`, `token`† | transfer (write) |
| `files.upload.commit` | `files.write` | `transfer`, `sha256` | `{ok, path}` |
| `files.upload.cancel` | `files.write` | `transfer` | `{ok}` |
| `files.delete` | `files.write` | `path`, `token` | `{ok}` |
| `media.delete` | `files.write` | `id`, `token` | `{ok}` |
| `transfer.status` | handle's | `transfer` | `{offset, size, state}` |
| `transfer.finish` | handle's | `transfer` | `{size, sha256}` |
| `transfer.cancel` | handle's | `transfer` | `{ok}` |
| `system.tweak_toggle` | `system.destructive` | `name`, `enabled`, `token` | `{ok}` |
| `system.package_remove` | `system.destructive` | `id`, `token` | `{ok, output, truncated}` |
| `system.respring` | `system.destructive` | `token` | `{ok}` |
| `terminal.open` | `terminal` | `cols` 20–500, `rows` 5–200, `token` | `{ok}` |
| `terminal.resize` | `terminal` | `cols`, `rows` | `{ok}` |
| `terminal.close` | `terminal` | — | `{ok}` |
| `terminal.status` | `terminal` | — | `{open, exit}` |

† when `overwrite` is true or the target is outside the user area (`/var/mobile`).

A transfer-opening result is `{transfer, transfer_num, size, name, etag}`. The
handle's scope is the scope of the operation that opened it; a handle from
another session is `unknown_transfer`. `files.list` pages like other lists and
adds `truncated: true` for a directory beyond 20,000 entries.

Reads (`files.list`, `files.stat`, `files.open`) see the whole filesystem like
the LAN browser, except protected paths, which answer `protected_path`.

Writes (`files.upload.begin`, `files.delete`) are confined to the user data
tree: entries strictly below `/var/mobile` (or `/private/var/mobile`). A target
outside it is `outside_user_area` unless the session also holds `terminal`,
which is root-equivalent already; then the write needs a confirmation token
like `terminal.open`, and the iOS app requires LocalAuthentication before it
asks for one. The area is checked on the lexical path, again after the parent
directory and a final link (also a dangling one, through a chain of links) are
resolved, and on the opened parent descriptor, so a link inside the user area
cannot carry a write out of it; deleting such a link counts as a write outside.
Protected paths are refused for every session, before a token can be spent on
them. `media.delete` works through PhotoKit and is unaffected. Reads refuse the relay
credential and device secret (with their atomic-write and upgrade copies),
in-progress upload temporaries, and every path at or below an entry of the
device's destructive-action protected lists (system, package-manager and rctl
trees). The check runs on the lexical path, again after every symlink is
resolved (also a dangling one), and on the opened descriptor, so a link, a hard
link or a swapped path cannot reach a protected file. The filesystem root and
the ancestors of protected paths stay listable; listings omit the credential
files. Writes additionally refuse the filesystem root and, on rootless, the
bootstrap and its ancestors, like the LAN delete. `files.delete` removes the
named entry itself (a symlink, not its target, or an empty directory) and
refuses a link into a protected path.

A file name that is not valid UTF-8 or contains ASCII control characters cannot
be carried in a reply; listings omit such entries.

`system.tweak_toggle` refuses rctl's own tweaks, and `system.package_remove`
refuses rctl, the package manager, firmware, the tweak loaders, OpenSSH and
essential or required packages, both with `protected_package`. A package removal
that has started finishes instead of being interrupted by revocation; a dpkg
failure is a result with `ok: false` and dpkg's output.

## Lifecycle

Revocation, a revision change, lease expiry and a terminal PeerConnection state
retire the session's lease first. The device then stops accepting requests and
frames, tells work that waits on the device (a camera still) to stop, drains
admitted work, closes descriptors, deletes temporary uploads, stops this
session's listening, restores a speaker it muted, closes the PTY and releases
this session's held input only. Unexported recordings and camera control are
deleted and released with their owner: at once for a session that owns them
alone; for a controller principal, camera control when its last live camera
session ends and recordings when its last live session ends, so a camera
session that closes leaves the recording to the same controller's live screen
session but frees camera control.
The device answers the relay's `close` with `closed` only after that cleanup is
confirmed and the PeerConnection is closed; an unconfirmed step keeps
retirement pending and is retried, and `close` is answered with `close` until
then. A `close` that arrives while another teardown of the session is still
running (an expiry, for example) is answered with `close` as well. In both cases
the device sends `closed` once the teardown has finished, over the session's
signaling route, which it keeps until then even after the relay asked to
remove it; a relay disconnect drops the route at once. Already delivered bytes and
completed actions cannot be recalled.

## Versioning

The operation table belongs to protocol minor 2. A later minor may add
operations, arguments and result fields; it must not change the meaning, scope
or confirmation rule of an existing operation. Removing or repurposing one
requires a new operations channel version.
