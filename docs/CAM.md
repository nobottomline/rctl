# Live Camera Architecture

`rctl` streams the front or rear camera from the active foreground app, sends
H.264 to `rctld` over a bounded loopback ingest, and publishes it as a dedicated
WebRTC RTP session. The daemon can record the same encoded stream directly to an
MPEG-TS file without a second encoder.

The capture, relay and recording paths have been validated on the target iOS
14.4 arm64e device, including sustained front/rear capture and browser recovery;
see the validation matrix below.

## Media ownership

| Track | Capture process | Transport | Notes |
|---|---|---|---|
| `screen` | SpringBoard (`rctlsbcap`) | H.264 RTP | display and remote input session |
| `camera` | foreground app (`rctlappmedia`) | separate H.264 RTP PeerConnection | front or rear camera |
| `sys_audio` | mediaserverd (`rctlaudio`) | Opus DataChannel | device playback mix |
| `room-mic` | `rctld` RemoteIO | Opus DataChannel | experimental; currently unsafe |

iOS/mediaserverd validates camera access against the foreground application.
Camera capture from `rctld` or SpringBoard is rejected even with authorization,
so the small `rctlapp` loader is injected into UIKit applications and only loads
`rctlappmedia` in non-SpringBoard processes. The heavy camera/virtual-mic payload
never enters SpringBoard.

## Data flow

```text
browser
  |  /v1/cam_live desired state + 30s lease
  |  camera signaling WebSocket (?media=camera)
  v
rctld
  |  desired state, generation, owner and status
  |  127.0.0.1:8081 framed H.264 ingest
  |  optional MPEG-TS writer
  v
foreground rctlapp
  -> dlopen rctlappmedia (ordinary UIKit apps only)
  AVCaptureVideoDataOutput (640x480, default 10fps)
  -> VideoToolbox H.264 (bounded three-frame network queue)
  -> Annex-B access units over loopback TCP
```

The camera uses a separate PeerConnection, not a second track on the screen
PeerConnection. The current iOS libdatachannel/libsrtp build has previously
dropped all media after adding a second SRTP SSRC. One H.264 media SSRC per
PeerConnection preserves native RTP fragmentation, NACK, PLI and browser decode
without reintroducing that failure.

### Foreground payload boundary

`rctlapp.dylib` remains a small MobileSubstrate-filtered loader because the UIKit
bundle filter also matches SpringBoard on this device. Live camera and virtual
microphone code is linked into `rctlappmedia.dylib`, which has no substrate filter
plist and is opened explicitly only after the loader rejects SpringBoard. This
prevents C++/VideoToolbox initialization from destabilizing SpringBoard or
blocking later Substitute payloads.

On iOS 14 arm64e, late `dlopen` of a dylib containing static Objective-C class
metadata triggered pointer-authentication failure in dyld. The camera frame
delegate is therefore registered at runtime with `objc_allocateClassPair` after
the payload is loaded. Both payloads are fat arm64/arm64e binaries.

## Roaming foreground session

`rctld` owns desired state and increments a generation whenever enabled state,
position or encoding settings change. Every injected app observes the Darwin
sync notification, but only the active foreground app starts capture.

- App A active: App A owns capture and reports its bundle id in the ingest hello.
- App switch: App A stops on `UIApplicationWillResignActiveNotification`.
- App B active: App B reads daemon state and starts the current generation.
- Home screen: no valid owner; status is `waiting_for_app`.
- Orientation change: the owner rebuilds its capture/encoder so dimensions and
  SPS/PPS match the new orientation.
- Daemon restart/loss: agents poll state every five seconds and fail closed.

The foreground agent also checks the health of the active pipeline every five
seconds. It rebuilds the session when AVCapture stops running, samples stop
arriving, VideoToolbox stops producing access units, or loopback delivery stops.
Desired state and generation remain daemon-owned, so recovery cannot resurrect a
camera whose browser lease has expired.

Only the newest ingest owner epoch is accepted. Late frames from a resigning app
are discarded. Payloads are capped at 2 MiB.

## Screen coexistence

The target A12 device showed camera/mediaserverd work starving the screen
VideoToolbox session. While live camera is enabled, `rctld` pauses the expensive
screen capture/encoder but keeps the screen PeerConnection and DataChannels
alive. It independently keeps the display awake so Auto-Lock cannot suspend the
foreground camera owner: the owner balances its own UIKit idle-timer state, while
SpringBoard maintains the remote media power state. Input, files and terminal
therefore remain connected. Stopping camera restores screen capture and emits a
fresh keyframe through the normal pipeline. When no screen or camera session
remains, the power assertion and the application's previous idle-timer state are
released.

This policy is conservative and should only be relaxed after device thermal,
memory and simultaneous-encoder measurements prove it safe.

## API

```text
GET /v1/cam_live?on=1&pos=back&fps=10&bitrate=1500000
GET /v1/cam_live?on=1&pos=front&fps=10&bitrate=1500000
GET /v1/cam_live?on=0
GET /v1/cam_status?lease=1
GET /v1/cam_record?on=1
GET /v1/cam_record?on=0
GET /v1/cam_record?discard=1
GET /v1/cam_agent_state
```

`cam_agent_state` is the small loopback state document consumed by injected app
agents. `cam_status` reports `off`, `waiting_for_app`, or `live`, plus position,
owner, frame counters and recording metadata.

`cam_record?on=…` and `cam_record?discard=1` answer `409` while a native
controller owns the recording (see
[controller operations](../protocol/controller-operations-v1.md)); status reads
are unaffected. A controller switches position or records only after taking
exclusive camera control; it never starts the camera itself, the camera
PeerConnection does. Those operations travel on `controller-operations`,
which the device offers on the camera PeerConnection too (with its own lease),
so a controller watching only the camera can switch it.

Who owns control and the recording depends on the relay. When the relay and
the device both support controller identity
([signaling](../protocol/signaling-v1.md#controller-identity-v1)), the relay
names the controller in each session's protected open, and the controller's
screen and camera PeerConnections share one owner for its grant. It can record
while it watches the camera and export the file on the screen PeerConnection,
the only one with a controller-transfer channel. Camera control ends with its
last camera session, so after it switches back to the screen another
controller can take the camera; the recording stays until its last session
ends. Without an identity each session owns
them alone, so `camera.record.*` answers `operation_unavailable` on the camera
PeerConnection: a recording made there could never leave the device. Turning
the camera off, which the last camera viewer leaving does, finalizes a running
recording; the file stays with its owner. A switch is decided on the same queue
as viewer changes, so it never restarts a camera whose last viewer has just
left. When the last WebRTC camera viewer leaves, the
camera stays on if a guest's `camera.live` reservation owns it; that guest's
stop or session end turns it off.

The browser renews a 30-second camera lease through `cam_status?lease=1`. If a
tab closes, crashes, loses the relay, or is suspended long enough, the daemon
stops camera and recording and resumes the screen. Capture is always off after a
daemon restart.

Opening the dedicated WebRTC camera track is also a capture lease. This lets
native controllers start camera without issuing a separate REST request. The
first open track enables the last selected camera profile, the daemon renews its
lease while at least one track remains open, and the last closed track disables
capture. REST and native clients therefore share one fail-closed lifecycle and a
temporary camera reconnection preserves the selected front/back position.

The browser separately watches decoded video progress. If camera desired state
is `live` but `HTMLVideoElement.currentTime` stops advancing, it rebuilds only the
camera signaling and PeerConnection; control, terminal and file channels remain
untouched. Initial camera enable is retried after transient tunnel failures.

## Privacy indicator

Live and still camera capture intentionally preserves the native iOS privacy
indicator. It is part of the device's security boundary and must remain visible
whenever camera hardware is active. Camera capture does not depend on the
indicator implementation, so UIKit changes across iOS versions cannot break the
media pipeline.

## Recording

Recording reuses the Annex-B stream received by `rctld`; it does not create
another VideoToolbox session. The daemon writes PAT/PMT, H.264 PES, PTS and PCR
into:

```text
/var/mobile/Library/Caches/com.greatlove.rctl/camera-recording.ts
```

The Console downloads it over the existing `files` DataChannel. MPEG-TS is the
durable on-device format because it tolerates app-owner switches, new SPS/PPS
and an interrupted recording without requiring a final MP4 index. Each H.264
access unit includes an AUD NAL so the browser can losslessly transmux the file
to fragmented MP4. The user receives an `.mp4`; no second encode or quality loss
is introduced.

A new recording ignores delta frames until the first keyframe and requests an
immediate IDR from the foreground encoder. The file therefore starts with the
SPS/PPS/IDR needed by a standalone decoder instead of inheriting the tail of an
already-running GOP.

## Still photos

`/v1/camera?pos=front|back` remains available for full-resolution JPEG stills.
It is rejected with HTTP 409 while live camera is enabled so two foreground
AVCapture sessions cannot race for the device.

## Safety invariants

- Never capture in SpringBoard or `rctld`.
- Never encode or perform socket writes on an app's main thread.
- Bound queued frames and drop under backpressure.
- Stop on app resign, daemon loss, browser lease expiry and explicit disable.
- Restore the foreground application's previous idle-timer state on every stop.
- Keep camera disabled by default.
- Never log or audit frame contents.
- Keep camera RTP independent from screen and audio transports.

## Release validation

Run `make test-camera-recorder` and `make package`, then verify on the target
device:

1. Rear and front video for 2, 10 and 30 minutes.
2. Portrait/landscape rotation and repeated front/rear switching.
3. App A -> App B roaming and Home-screen `waiting_for_app`.
4. Browser close, relay loss and daemon restart fail closed within the lease.
5. Recording across a camera switch; download and inspect with `ffprobe`/VLC.
6. Screen recovery, terminal/files continuity, CPU, memory and thermal state.

Current physical baseline (iPadOS 14.4, arm64e):

| Scenario | Result |
|---|---|
| Local rear and front live H.264 | Pass; frames advance and front image is non-empty |
| Hot rear/front switch | Pass; owner remains the foreground app |
| Relay camera PeerConnection | Pass; dedicated track is unmuted and frames advance |
| Camera close and screen recovery | Pass; screen track resumes without reconnecting control |
| On-device MPEG-TS recording | Pass; starts on IDR and decodes cleanly with FFmpeg |
| Landscape capture and app-owner roaming | Pass; dimensions/orientation and owner transfer remain valid |
| 30-minute rear soak | Pass; 17,486 frames, zero recovery events or 5-second gaps |
| 30-minute front soak after hot switch | Pass; 36,417 cumulative frames, zero recovery events or 5-second gaps |
| Auto-Lock prevention and restoration | Pass; foreground remained live past 180s, then returned to normal sleep after stop |
| Browser camera frame watchdog | Pass; frozen `currentTime` rebuilt only the camera WebSocket/PeerConnection |
| Lease expiry and daemon restart | Pass; lease failed closed by 35s and daemon restart returned camera state to `off` |
