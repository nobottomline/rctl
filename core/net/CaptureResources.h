#pragma once
// Ownership of process-global capture resources among owner-class principals:
// the local LAN owner (one shared principal, it has no identity) and native
// controllers. A controller listens per session (its packets ride that
// session's channels); its exclusive resources belong to its controller
// principal, which the screen and camera sessions of one relay-attested
// controller share, or to the session alone when the relay attests no
// identity. Guest reservations stay exclusive in the
// guest adapter and are checked by the daemon before it consults this
// registry. The registry only decides; the caller starts and stops the native
// capture it reports and must hold the daemon's capture reservation mutex for
// the decision and the side effect together.
//
// Listening (playback capture, room microphone) is shared: capture runs while
// at least one principal listens, and one principal leaving never stops it for
// another. Camera control and recordings are exclusive: one principal switches
// the camera or owns the single recording artifact until it releases it.

#include <cstdint>
#include <set>
#include <string>

namespace rctl {

enum class SharedCapture : uint8_t { Playback, RoomMic };
enum class ExclusiveCapture : uint8_t { CameraControl, MicRecord, CameraRecord };
enum class RecordStart : uint8_t { Refused, AlreadyRecording, Start };

class CaptureRegistry {
public:
    static constexpr const char *lanPrincipal = "lan";

    // Adds a listener. True when the caller must start the capture because it
    // is not running, also for a principal that was already listening (an
    // idle stop may have ended the capture underneath it).
    bool listen(SharedCapture resource, const std::string &principal, bool running) {
        listeners(resource).insert(principal);
        return !running;
    }
    // Removes a listener. True when the caller must stop a running capture
    // because nobody listens any more.
    bool unlisten(SharedCapture resource, const std::string &principal, bool running) {
        auto &set = listeners(resource);
        set.erase(principal);
        return set.empty() && running;
    }
    bool listening(SharedCapture resource, const std::string &principal) const {
        return listeners(resource).count(principal) != 0;
    }
    size_t listenerCount(SharedCapture resource) const { return listeners(resource).size(); }
    // Removes every listener (tests and full resets).
    void clear(SharedCapture resource) { listeners(resource).clear(); }
    // No screen or camera viewer is left. The LAN owner listens through its
    // viewer, so its listen ends; a controller session keeps listening until
    // it stops or ends (its track may open later or recover from a transient
    // disconnect). True when the caller must stop a running capture because
    // nobody listens any more.
    bool releaseIdle(SharedCapture resource, bool running) { return unlisten(resource, lanPrincipal, running); }

    // False when another principal holds the reservation. Idempotent for the holder.
    bool reserve(ExclusiveCapture resource, const std::string &principal) {
        auto &holder = holders_[index(resource)];
        if (!holder.empty() && holder != principal) return false;
        holder = principal;
        return true;
    }
    // True when the principal held it and has released it.
    bool release(ExclusiveCapture resource, const std::string &principal) {
        auto &holder = holders_[index(resource)];
        if (holder.empty() || holder != principal) return false;
        holder.clear();
        return true;
    }
    bool holds(ExclusiveCapture resource, const std::string &principal) const {
        const auto &holder = holders_[index(resource)];
        return !holder.empty() && holder == principal;
    }
    bool reserved(ExclusiveCapture resource) const { return !holders_[index(resource)].empty(); }

    // A principal starts the single recording of `resource`. `recording`: a
    // recording runs now; `artifact`: its file exists. Another principal's
    // reservation, recording or unexported artifact refuses it. The holder
    // starting again while it records keeps that recording (the caller must
    // not reopen or unlink the file under the writer); otherwise the caller
    // starts a fresh one, and the principal holds the reservation.
    RecordStart startRecording(ExclusiveCapture resource, const std::string &principal, bool recording, bool artifact) {
        if (holds(resource, principal)) return recording ? RecordStart::AlreadyRecording : RecordStart::Start;
        if (reserved(resource) || recording || artifact) return RecordStart::Refused;
        reserve(resource, principal);
        return RecordStart::Start;
    }

    struct Retirement {
        bool stopPlayback = false;
        bool stopRoomMic = false;
        bool micRecord = false;      // delete the unexported microphone recording
        bool cameraRecord = false;   // delete the unexported camera recording
        bool cameraControl = false;
    };
    // Ends one session: removes the listens of `listener` and, unless `owner`
    // is empty, every reservation of the principal `owner`, and reports which
    // captures the caller must stop and which artifacts it must delete. A
    // controller session whose principal still has another live session
    // passes an empty owner, so that session keeps the camera control and
    // recordings.
    Retirement retire(const std::string &listener, const std::string &owner, bool playbackRunning, bool roomMicRunning) {
        Retirement result;
        const bool playback = listening(SharedCapture::Playback, listener);
        const bool roomMic = listening(SharedCapture::RoomMic, listener);
        if (playback) result.stopPlayback = unlisten(SharedCapture::Playback, listener, playbackRunning);
        if (roomMic) result.stopRoomMic = unlisten(SharedCapture::RoomMic, listener, roomMicRunning);
        if (owner.empty()) return result;
        result.micRecord = release(ExclusiveCapture::MicRecord, owner);
        result.cameraRecord = release(ExclusiveCapture::CameraRecord, owner);
        result.cameraControl = release(ExclusiveCapture::CameraControl, owner);
        return result;
    }
    // A principal that listens and owns as itself.
    Retirement retire(const std::string &principal, bool playbackRunning, bool roomMicRunning) {
        return retire(principal, principal, playbackRunning, roomMicRunning);
    }

private:
    static size_t index(ExclusiveCapture resource) { return static_cast<size_t>(resource); }
    std::set<std::string> &listeners(SharedCapture resource) { return listeners_[static_cast<size_t>(resource)]; }
    const std::set<std::string> &listeners(SharedCapture resource) const { return listeners_[static_cast<size_t>(resource)]; }

    std::set<std::string> listeners_[2];
    std::string holders_[3];
};

} // namespace rctl
