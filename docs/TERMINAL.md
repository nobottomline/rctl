# Terminal Architecture Notes

Goal: provide a browser terminal that behaves like an SSH/VPS console while
running locally inside `rctld` as root.

## Current design

The terminal is a real PTY, not a line-based `/v1/exec` wrapper.

```text
Browser xterm.js
    |
    | WebSocket /ws/term
    v
rctld Term bridge
    |
    | forkpty()
    v
/bin/sh as root
```

This gives proper ANSI colors, cursor movement, Ctrl-C/Ctrl-D, interactive
programs, terminal resize, prompts, and streaming output.

## Runtime pieces

- `core/net/Term.mm`: WebSocket handshake, frame parsing, resize and cleanup for
  the LAN terminal.
- `core/net/RootShell.cpp`: the root shell itself (spawn, hangup and reap) and
  the device-wide count of live shells, shared by every terminal transport.
- `core/net/ControllerTerminal.cpp`: the native controller terminal over the
  relay, one shell per controller session (see below).
- `core/net/HttpStreamServer.mm`: routes `/ws/term`.
- `web/`: React/Vite control app; xterm is bundled into the single-file
  `web/dist/index.html` staged onto the device.
- `web/legacy/`: old vanilla client and vendored xterm assets, reference only.

## WebSocket protocol

Browser to daemon uses binary frames:

```text
[1][UTF-8 input bytes]          write to PTY
[2][2B BE cols][2B BE rows]     resize PTY
```

Daemon to browser uses binary frames containing raw PTY bytes. The browser passes
them directly to xterm.js, so ANSI colors and cursor-control sequences are
handled by the terminal renderer.

## Shell environment

The PTY starts the jailbreak-resolved `/bin/sh -i` as a non-login shell with:

```text
TERM=xterm-256color
HOME=/var/root
USER=root
LOGNAME=root
SHELL=/bin/sh
PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin
PS1=${PWD} #
```

Default working directory is `/var/root`.
Rootless prepends its resolved jailbreak binary directories to `PATH` and resolves
`SHELL` below that root. Login profiles are not loaded and `ENV` is unset: Procursus
ships a bash-style prompt in its profile even when `sh` resolves to dash. A POSIX
prompt avoids literal `\h`, `\w`, and `\u` without changing user dotfiles. Utilities
such as `ping` are supplied by the device's packages, not emulated by the terminal.

## Safety rules

- Closing the WebSocket closes the PTY and sends `SIGHUP` to the child shell.
- A handshake carrying an `Origin` for another host or port is refused with
  `403` before the upgrade, so other web pages cannot open the terminal through
  a LAN visitor's browser. Origin-less clients are allowed.
- Output is streamed; commands are not logged by default.
- The terminal is root-equivalent. It must remain LAN/private until auth and
  internet transport are implemented.
- `/v1/exec` can be added later for bounded automation commands, but the primary
  operator interface should remain the PTY terminal.

## Native controller terminal

A paired native controller holding the `terminal` scope reaches the same shell
over the relay through the `controller-terminal` DataChannel
([contract](../protocol/datachannel/controller-terminal-v1.md)), with exactly
the WebSocket framing above. The device creates the channel only for that scope
and starts no shell until `terminal.open` succeeds with a single-use
confirmation token, which the contract lets the iOS app request only after
Face ID or the passcode. One thread per open terminal reads the PTY only while the
channel has nothing queued above the transport's own buffer, writes queued
input, and is the only one to reap the shell. Closing, revocation, lease expiry
and a failed PeerConnection send `SIGHUP` to the shell's process group while
its un-reaped process still holds the group id, then reap it.

Live root shells are counted device-wide. LAN and guest terminals are counted
but never refused, so the LAN terminal stays unlimited; a controller cannot
open one once eight shells are live (`terminal_limit`). Background jobs that
job control moved into their own process group survive the hangup on every
transport, as they always have on LAN.
