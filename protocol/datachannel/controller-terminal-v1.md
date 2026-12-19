# Controller Terminal DataChannel v1

Label: `controller-terminal`. Device feature: `controller.terminal_v1`.
Transport: reliable, ordered SCTP DataChannel on the screen PeerConnection of a
scoped native controller session that holds the `terminal` scope. Golden frames
are in [`fixtures/controller-terminal-v1.json`](../fixtures/controller-terminal-v1.json).

The channel exists before any shell does. No PTY exists until
`terminal.open {cols, rows, token}` over
[controller operations](../controller-operations-v1.md) succeeds with a
confirmation token bound to those dimensions. The iOS app requires
LocalAuthentication (Face ID, Touch ID or passcode) before it requests that
token. The shell is the same root `/bin/sh -i` as the LAN terminal described in
[TERMINAL.md](../../docs/TERMINAL.md); it is full device authority, not a
sandbox.

## Frames

The binary framing is exactly the LAN `/ws/term` framing.

Controller to device, binary:

```text
[1][input bytes]               written to the PTY as-is
[2][cols u16 BE][rows u16 BE]  resize; cols 20–500, rows 5–200
```

An input frame carries at most `controller_terminal_frame_bytes` (16,384)
bytes after the type byte; an empty input is a no-op. A resize frame is exactly
five bytes. An empty frame, an unknown type, a short or long resize, dimensions
out of range or an oversized input is `invalid_frame` and is dropped. Text
messages from the controller are ignored. Frames before `terminal.open`
succeeds are dropped.

Device to controller:

- binary: raw PTY output, at most 16,384 bytes per frame;
- text: `{"v":1,"exit":<status or null>}` once, when the shell has exited and
  been reaped, also after `terminal.close`; `null` means it ended by a signal.
  `terminal.status` reports the same.

`terminal.resize {cols, rows}` is equivalent to a resize frame.

## Ownership and teardown

One PTY per session; once its shell has exited, a new `terminal.open` may
start another. LAN `/ws/term` and guest terminals count toward a device-wide
cap of root shells, but only controller opens are refused by it, with
`terminal_limit`, so the LAN terminal keeps its behavior.
`terminal_already_open` refuses a second open in the same session. `terminal.close`, session end, lease expiry,
revocation and a terminal PeerConnection state send `SIGHUP` to the exact
process group of that shell, then reap it. Processes are never signalled by
name or by a reused PID. Commands and terminal bytes are not logged.

When the controller closes this channel, the device hangs up and reaps the
session's shell in the same way at once, instead of when the PeerConnection
ends. The channel is not reopened within the session (the device creates it
as the offerer and never renegotiates): from then on the session's terminal
operations, and a confirmation for `terminal.open`, answer
`operation_unavailable`. A new session has its own channel.

## Flow control

The device reads the PTY only while nothing is queued on the channel above the
transport's own SCTP send buffer, so its memory stays bounded and output is
paced to what the network delivers; while the channel is congested or closed
the kernel buffer fills and the shell blocks. The channel has no
application-level flow control: a controller's WebRTC stack accepts output as
fast as it arrives, whether or not the app consumes it, so the device does not
slow down for a controller that stopped draining. A controller bounds what it
holds and ends the terminal when the bound is exceeded instead of growing
memory; the iOS app holds up to 8 MiB of output not yet shown. Lossless
pacing to the app would need a credit message in a later channel version.
