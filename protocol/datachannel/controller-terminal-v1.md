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
name or by a reused PID. Output is bounded and nonblocking; when the controller
stops reading, the device stops reading the PTY instead of buffering without
bound. Commands and terminal bytes are not logged.
