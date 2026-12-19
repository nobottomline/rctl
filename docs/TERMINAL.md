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

The iOS controller's Terminal tool speaks the same framing on both paths:
`/ws/term` over a direct LAN session, and the `controller-terminal` channel
over the relay, never a tunnel to `/ws/term`. `TerminalSocket` owns the
framing, bounded queues and one-frame-at-a-time sends; only its transport
differs. On the relay the channel cannot be paused from the phone, so
undrained output beyond a bounded queue ends the session with a message
instead of growing memory; the device already stops reading the PTY while
its own send buffer is full.

A relay open asks for Face ID, Touch ID or the passcode first. Unlike the
relay administration actions, a phone without a passcode is refused: a root
shell must not open on a phone anyone can pick up. Then the app requests the token for exactly `{cols, rows}` and opens the
shell with it. The app attaches to the channel before `terminal.open`, so
output the shell prints before the reply is kept, and waits for its previous
`terminal.close` reply first: the device sends the earlier shell's exit
message before that reply, so it does not end the new session. `terminal_already_open` means this session's earlier
shell is still alive: the app hangs it up and asks the person to try again.

Leaving the screen, the app moving to the background, or the session ending
closes the connection and so hangs up the shell (on the relay with
`terminal.close`); reconnecting is an explicit tap, and on the relay a new
confirmation and token.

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
SHA-256 pinned per Mac architecture), Zig package hashes from that commit, the
build flags, and one local patch pinned by its SHA-256 (see "Private futex
symbols" and "iOS 13 imports" below). `scripts/build-libghostty-vt.sh` (`make
deps-mobile`) produces the `ios-arm64` (iOS 13.0), `ios-arm64_x86_64-simulator`
and macOS slices in the git-ignored
`mobile/ios/.derivedData/libghostty-vt/GhosttyVt.xcframework` and prints its
SHA-256. It returns at once while the stamp matches every pinned input, so the
mobile build and test commands call it every time. Without the artifact, the
RctlTerminal manifest stops with the instruction to run `make deps-mobile`.
Every artifact, built or downloaded, must pass the same checks: all three
slices with the `GhosttyVt` module, iOS 13.0 on the device and x86_64 simulator
slices, no `__ulock_*` reference, and no imported libSystem function newer than
the slice's minimum iOS. Downloads of Zig, its packages, the prebuilt archive
and the Ghostty source retry every failure, including a transfer cut short, and
each result is still checked against its pin.

#### Prebuilt archive

A source build takes a few minutes and a Zig toolchain, so the script first
tries a prebuilt `GhosttyVt.xcframework.zip`, published as a release asset on
this repository. The release tag carries a digest of all pinned inputs
(`libghostty-vt-1.1.0-<digest>`; `--release-info` prints it), so changing the
commit, Zig, flags or patch looks up a different release and never installs a
stale archive. The script installs the archive only when its SHA-256 equals
`prebuilt_sha256` in the script, its entries are only the XCFramework, its
stamp and Ghostty's license (regular files, no links), the embedded stamp names
the same inputs, and the slices pass the checks above. A missing asset, network
error or any mismatch prints the reason and falls back to the source build;
nothing is trusted on the strength of the URL alone. `RCTL_GHOSTTY_PREBUILT=0`
forces a source build. `RCTL_GHOSTTY_PREBUILT_URL` and
`RCTL_GHOSTTY_PREBUILT_SHA256` point at another `https://` or `file://` copy,
for a mirror or for checking an archive before it is published.

Publishing is a maintainer step. `scripts/publish-libghostty-vt.sh` builds from
source with the download disabled and the official Zig tarball even when Zig is
on `PATH`: other builds of the same Zig version, such as Homebrew's, embed
their own compiler identification and include paths, so their objects differ
byte for byte. The build script also sorts the libraries in the XCFramework's
`Info.plist`, which `xcodebuild` writes in a different order on each run. The
publish script then packs the XCFramework, its stamp and Ghostty's MIT license
into a deterministic zip (sorted entries, fixed timestamps and permissions, no
extra attributes), installs it back through the download path, and prints its
SHA-256 and the `gh release` commands. Packing is deterministic, but the build
is not bit-for-bit reproducible: two Zig 0.17.1 builds of the pinned inputs
have identical code and data sections and differ only in the names of local
anonymous symbols, which the parallel compiler numbers per thread, and in one
cache path string. The pinned SHA-256 therefore identifies the uploaded bytes,
and a rebuild can be compared with it section by section rather than by
checksum. It publishes nothing itself. After the upload, the maintainer sets
`prebuilt_sha256` to the printed value in the same commit that relies on it.
Until then `prebuilt_sha256` is the placeholder `UNPUBLISHED`, which skips the
download, and everyone builds from source as before.

#### Private futex symbols

Upstream libghostty-vt references libSystem's `__ulock_wait` and `__ulock_wake`
in every Apple slice. They are private and undocumented: they are exported by
`libSystem.B.tbd` but declared in no SDK header, which is what App Review's
automated non-public API check (guideline 2.5.1) flags. Projects that link
LLVM's libc++ statically avoid its `__ulock_wait` path for the same reason
(llvm/llvm-project#60466). Linking the upstream archive put both imports into
the controller's binary. With the patch, the Release device binary imports
neither. Its one other libSystem import without an SDK declaration,
`_availability_version_check`, comes from compiler-rt's
`__isPlatformVersionAtLeast`; Xcode's own `libclang_rt.ios.a` references it the
same way for every app that uses `@available`.

The references come from Ghostty's own `TinyIo` (`src/lib/tinyio/posix.zig`),
not from Zig's `std.Io.Threaded`, which libghostty-vt release builds refuse to
link. `TinyIo`'s `std.Io` vtable always holds `futexWait` and `futexWake`, so
the linker keeps them even though no C API path contends a futex on 64-bit
Apple targets: the kitty graphics generation counter is a lock-free atomic
there, the search thread and blocking queue are not part of `lib`, and the
other `std.Io.Mutex` users belong to the full app. A futex wait would only run
under contention that the C API does not create.

`third_party/libghostty-vt/patches/tinyio-apple-ios13.patch` removes the Apple
arms from `futexWaitInner` and `futexWake`, so Apple targets use the portable
fallback upstream already ships for other systems: a wait sleeps at most 1 ms
with `nanosleep` and returns, and a wake does nothing. Futex waits may wake
spuriously by contract, so `std.Io.Mutex` stays correct; contention, if a later
version introduced it, would cost polling, not correctness. Upstream's TinyIo
tests, including the real thread-contention test, pass with the patch on macOS
in Debug and ReleaseFast. The patch applies to all Apple slices so the host
tests exercise the code the app ships.

Rejected options: a single-threaded build changes the semantics of every
atomic and thread-local in the library; resolving the symbols with `dlsym`
still calls private API and only hides it from review; and
`os_sync_wait_on_address` needs iOS 17.4. Should contention become reachable
in a later version, the next step is a futex built on a hashed table of
`pthread_mutex_t`/`pthread_cond_t` pairs, which is public and efficient on
iOS 13. Ghostty offers no precedent: at this commit its Xcode project builds
only the macOS app, and its build refuses iOS for anything but libghostty-vt.
Removing the symbols lowers the risk; only an App Store submission can confirm
that review accepts the binary.

#### iOS 13 imports

The app imports every libSystem function the library calls strongly, so one
that is newer than the deployment target stops the app from loading on an older
iOS. Upstream `TinyIo` reads files positionally with `preadv`, which the SDK
marks iOS 14 (macOS 11), and the iOS slices imported it although they target
iOS 13. `mobile/ios/Config/Base.xcconfig` raises the target to iOS 15 only for
the iOS 27 SDKs, which refuse iOS 13; with Xcode 16.4 the app is built for iOS
13, where dyld cannot bind the missing symbol and the app would not launch. No
iOS 13 device has run it.

The same patch makes Apple targets scatter a positional read with one `pread`
per buffer, stopping at the first short read and reporting an error only when
nothing was read, which is what `preadv` returns. Upstream already falls back
to `pread` on systems without `preadv`, but reads only the first buffer there;
the loop keeps the scatter behaviour that upstream's "vectored reads scatter
across buffers" test expects. The patch adds a test for a read that ends
inside a buffer, and all 24 TinyIo tests pass on macOS, where the new path is
the one under test. The path is cold in this app: positional reads serve Kitty
graphics file transmission, which libghostty-vt allows only for the `direct`
medium unless the embedder enables files.

Weak-importing `preadv` with a runtime fallback was rejected: it needs the
same fallback code plus an availability check, and leaves two paths to test.
To keep the baseline from regressing on a pin bump, the build script lists
each iOS slice's imports, references them from a C file through the SDK
headers, and compiles it for `arm64-apple-ios13.0`,
`x86_64-apple-ios13.0-simulator` and `arm64-apple-ios14.0-simulator` with
availability errors on. An import newer than the target, or one no listed
header declares, rejects the artifact. `_availability_version_check`, which
compiler-rt's `@available` support calls, is the one exception: it has no
header and exists from iOS 13.

Trade-offs to keep in mind:

- Ghostty's arm64 simulator slice is built for the A17 CPU model. Simulators
  on older Apple Silicon Macs are not qualified.
- OSC 52 clipboard writes and reads from the shell are ignored, images (Kitty
  graphics) are not drawn, and the cursor does not blink, so an idle terminal
  does no work.
