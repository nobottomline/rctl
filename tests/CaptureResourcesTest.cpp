// Owner-class capture ownership: shared listening is reference counted across
// the LAN owner and controller sessions; camera control and recordings are
// exclusive per principal; retirement releases only what a principal owns.
#undef NDEBUG   // assertions carry the checks
#include "net/CaptureResources.h"
#include <cassert>
#include <iostream>

using rctl::CaptureRegistry;
using rctl::ExclusiveCapture;
using rctl::SharedCapture;

int main() {
    CaptureRegistry registry;
    const std::string lan = CaptureRegistry::lanPrincipal, a = "controller:a", b = "controller:b";

    // First listener starts; later listeners join a running capture.
    assert(registry.listen(SharedCapture::Playback, lan, false));
    assert(!registry.listen(SharedCapture::Playback, a, true));
    assert(registry.listenerCount(SharedCapture::Playback) == 2);
    // The LAN owner leaving does not stop a controller's capture (the bug the
    // registry fixes: /v1/audio_capture?on=0 used to stop every listener).
    assert(!registry.unlisten(SharedCapture::Playback, lan, true));
    assert(registry.listening(SharedCapture::Playback, a) && !registry.listening(SharedCapture::Playback, lan));
    // A principal that never listened cannot stop someone else's capture.
    assert(!registry.unlisten(SharedCapture::Playback, b, true));
    assert(registry.unlisten(SharedCapture::Playback, a, true));          // last listener stops it
    // With nobody registered, stopping a running capture keeps legacy LAN off.
    assert(registry.unlisten(SharedCapture::Playback, lan, true));
    assert(!registry.unlisten(SharedCapture::Playback, lan, false));      // nothing to stop
    // Repeated listen is idempotent but restarts a capture an idle stop ended.
    assert(registry.listen(SharedCapture::RoomMic, a, false));
    assert(!registry.listen(SharedCapture::RoomMic, a, true));
    assert(registry.listenerCount(SharedCapture::RoomMic) == 1);
    registry.clear(SharedCapture::RoomMic);
    assert(registry.listen(SharedCapture::RoomMic, a, false));
    // Playback and room microphone are independent.
    assert(!registry.listening(SharedCapture::Playback, a));

    // Exclusive reservations.
    assert(registry.reserve(ExclusiveCapture::CameraControl, a));
    assert(registry.reserve(ExclusiveCapture::CameraControl, a));          // idempotent for the holder
    assert(!registry.reserve(ExclusiveCapture::CameraControl, b));         // a second controller can only watch
    assert(!registry.release(ExclusiveCapture::CameraControl, b));
    assert(registry.holds(ExclusiveCapture::CameraControl, a) && !registry.holds(ExclusiveCapture::CameraControl, b));
    assert(registry.reserve(ExclusiveCapture::MicRecord, b));
    assert(!registry.reserve(ExclusiveCapture::MicRecord, lan));
    assert(registry.reserve(ExclusiveCapture::CameraRecord, a));

    // Retirement releases exactly the principal's holdings.
    registry.listen(SharedCapture::Playback, b, false);
    registry.listen(SharedCapture::Playback, a, true);
    auto retiredA = registry.retire(a, true, true);
    assert(!retiredA.stopPlayback);                                        // b still listens
    assert(retiredA.stopRoomMic);                                          // a was the only room listener
    assert(retiredA.cameraControl && retiredA.cameraRecord && !retiredA.micRecord);
    assert(!registry.reserved(ExclusiveCapture::CameraControl) && registry.holds(ExclusiveCapture::MicRecord, b));
    auto again = registry.retire(a, true, false);
    assert(!again.stopPlayback && !again.stopRoomMic && !again.cameraControl && !again.cameraRecord && !again.micRecord);
    auto retiredB = registry.retire(b, true, false);
    assert(retiredB.stopPlayback && retiredB.micRecord && !retiredB.stopRoomMic);
    assert(registry.listenerCount(SharedCapture::Playback) == 0 && !registry.reserved(ExclusiveCapture::MicRecord));
    assert(registry.reserve(ExclusiveCapture::CameraControl, b));          // free again after retirement

    // Idle release (no viewer left) ends only the LAN owner's listen: a
    // controller that still listens keeps the capture running.
    CaptureRegistry idle;
    idle.listen(SharedCapture::Playback, lan, false);
    idle.listen(SharedCapture::Playback, a, true);
    assert(!idle.releaseIdle(SharedCapture::Playback, true));             // a still listens
    assert(!idle.listening(SharedCapture::Playback, lan) && idle.listening(SharedCapture::Playback, a));
    assert(idle.unlisten(SharedCapture::Playback, a, true));               // the last listener stops it
    idle.listen(SharedCapture::Playback, lan, false);
    assert(idle.releaseIdle(SharedCapture::Playback, true));              // LAN only: stop
    assert(idle.releaseIdle(SharedCapture::Playback, true));              // nobody listens, still running: stop
    assert(!idle.releaseIdle(SharedCapture::Playback, false));            // nothing running
    idle.listen(SharedCapture::Playback, b, true);
    assert(!idle.releaseIdle(SharedCapture::Playback, true) && idle.listenerCount(SharedCapture::Playback) == 1);

    // A controller principal shared by two sessions (screen and camera of one
    // relay-attested controller): each session listens on its own; the
    // principal's reservations outlive the first session that ends and are
    // released with the last one.
    CaptureRegistry shared;
    const std::string screen = "controller:screen", camera = "controller:camera", owner = "controller-id:ctl_x/3";
    shared.listen(SharedCapture::Playback, screen, false);
    assert(shared.startRecording(ExclusiveCapture::CameraRecord, owner, false, false) == rctl::RecordStart::Start);
    assert(shared.reserve(ExclusiveCapture::CameraControl, owner) && shared.reserve(ExclusiveCapture::MicRecord, owner));
    assert(!shared.reserve(ExclusiveCapture::CameraControl, b));                     // another controller only watches
    auto cameraEnded = shared.retire(camera, std::string(), true, false);           // the screen session lives on
    assert(!cameraEnded.stopPlayback && !cameraEnded.cameraRecord && !cameraEnded.cameraControl && !cameraEnded.micRecord);
    assert(shared.holds(ExclusiveCapture::CameraRecord, owner) && shared.listening(SharedCapture::Playback, screen));
    auto screenEnded = shared.retire(screen, owner, true, false);                   // the last session of the principal
    assert(screenEnded.stopPlayback && screenEnded.cameraRecord && screenEnded.cameraControl && screenEnded.micRecord);
    assert(!shared.reserved(ExclusiveCapture::CameraRecord) && !shared.reserved(ExclusiveCapture::CameraControl));

    // Starting a recording: a second start by the holder while it records
    // keeps that recording; others are refused while it runs or its artifact
    // is unexported; the holder may record again after stopping.
    CaptureRegistry recorder;
    using rctl::RecordStart;
    assert(recorder.startRecording(ExclusiveCapture::MicRecord, a, false, true) == RecordStart::Refused);    // someone's artifact
    assert(recorder.startRecording(ExclusiveCapture::MicRecord, a, true, false) == RecordStart::Refused);    // someone records
    assert(!recorder.reserved(ExclusiveCapture::MicRecord));
    assert(recorder.startRecording(ExclusiveCapture::MicRecord, a, false, false) == RecordStart::Start);
    assert(recorder.holds(ExclusiveCapture::MicRecord, a));
    assert(recorder.startRecording(ExclusiveCapture::MicRecord, a, true, true) == RecordStart::AlreadyRecording);
    assert(recorder.startRecording(ExclusiveCapture::MicRecord, b, true, true) == RecordStart::Refused);
    assert(recorder.startRecording(ExclusiveCapture::MicRecord, a, false, true) == RecordStart::Start);     // after stop: a new take
    assert(recorder.startRecording(ExclusiveCapture::CameraRecord, b, false, false) == RecordStart::Start);
    assert(recorder.startRecording(ExclusiveCapture::CameraRecord, b, true, true) == RecordStart::AlreadyRecording);
    assert(recorder.startRecording(ExclusiveCapture::CameraRecord, a, false, true) == RecordStart::Refused);

    std::cout << "capture registry reference counting, exclusivity, retirement, shared controller principals, idle release and idempotent recording start passed\n";
    return 0;
}
