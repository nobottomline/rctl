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
- The terminal is root-equivalent. The unauthenticated `/ws/term` endpoint
  stays on the trusted LAN (and behind the browser-only admin relay tunnel).
  Over the relay, a native controller reaches a shell only through
  `controller-terminal` (see below): it needs the `terminal` scope and a
  single-use confirmation token per open, which the iOS app requests only
  after Face ID or the passcode.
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

## Native iOS client

The iOS controller's Terminal tool speaks the same `/ws/term` protocol over a
direct LAN session. The relay has no route to `/ws/term` for app controllers;
over the relay the tool will use the `controller-terminal` channel described
above once the app implements it, and until then it is shown as local network
only instead of being tunnelled. Leaving the screen, the app moving to
the background, or the session ending closes the socket and so hangs up the
shell; reconnecting is an explicit tap.

### VT engine: libghostty-vt

Escape-sequence handling, the screen and scrollback, selection, key encoding
and paste framing come from libghostty-vt, the terminal core of
[Ghostty](https://github.com/ghostty-org/ghostty) exposed through a C ABI that
is stable from vt-1.0. `mobile/ios/Modules/RctlTerminal` wraps it: one engine
type owns every handle on the main actor and frees them deterministically; the
app draws its render state (only rows marked dirty, at most once per display
frame) with Core Text.

Why this engine:

- It is MIT licensed, maintained as the core of a widely used terminal, and
  fuzzed upstream; malformed and hostile input is its normal diet.
- Its iOS build targets iOS 13.0, the controller's baseline.
- The C API covers everything a native view needs: dirty-row render state
  with resolved colors and cursor, selection gestures and text, key encoding
  that follows the terminal's modes (application cursor keys, Kitty keyboard
  flags), bracketed paste with an unsafe-paste check, resize with reflow,
  bounded scrollback and callbacks for device replies.

Alternatives rejected:

- SwiftTerm requires iOS 14 and brings its own view and package graph.
- A hand-written emulator would be more code to own and far less proven
  against real programs and malformed input.
- xterm.js in a web view would wrap the browser UI, which the controller does
  not do ([MOBILE.md](MOBILE.md#why-uikit)).

Pinned inputs: tag `vt-1.1.0`, commit
`58deb5fb92503433c9da25047f9e7932b0ef1a2c`, Zig 0.17.1 (official tarball
SHA-256 pinned per Mac architecture), and Zig package hashes from that commit.
`scripts/build-libghostty-vt.sh` (`make deps-mobile`) fetches exactly that
commit, builds the `ios-arm64` (iOS 13.0), `ios-arm64_x86_64-simulator` and
macOS slices into the git-ignored
`mobile/ios/.derivedData/libghostty-vt/GhosttyVt.xcframework`, and prints its
SHA-256. It returns at once when the artifact for the pinned commit, Zig
version and flags exists, so the mobile build and test commands call it every
time. Without it, the RctlTerminal manifest stops with the instruction to run
`make deps-mobile`.

Trade-offs to keep in mind:

- Contributors need nothing beyond Xcode: a matching Zig is downloaded into
  `.derivedData/tools` when it is not on `PATH`. The first build takes a few
  minutes. Publishing a checksum-pinned prebuilt XCFramework would remove the
  local build; that is an owner decision and nothing is published today.
- The library uses libSystem's private `__ulock_wait`/`__ulock_wake` for
  futexes (as Zig's standard library does on Apple platforms). Check App Store
  review policy before distributing through the store.
- Ghostty's arm64 simulator slice is built for the A17 CPU model. Simulators
  on older Apple Silicon Macs are not qualified.
- OSC 52 clipboard writes and reads from the shell are ignored, images (Kitty
  graphics) are not drawn, and the cursor does not blink, so an idle terminal
  does no work.
