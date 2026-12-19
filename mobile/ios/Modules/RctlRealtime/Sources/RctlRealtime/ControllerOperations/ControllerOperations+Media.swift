import Foundation

// Typed Stage 1 operations for the `audio.listen`, `microphone.talk` and
// `camera` scopes. Audio packets keep arriving on the existing `audio` and
// `room-mic` channels; these operations only start, stop and inspect device
// capture. The camera PeerConnection's track remains the live lease.

/// The two shared listening captures.
public enum ControllerListenSource: String, Sendable {
    /// iPad playback captured in `mediaserverd`.
    case playback
    /// The iPad's own microphone.
    case roomMicrophone = "microphone"
}

/// Shared listening state (`audio.playback.*` / `audio.microphone.*`).
public struct ControllerListenStatus: Equatable, Sendable, Decodable {
    /// This session is one of the listeners.
    public let listening: Bool
    /// The device capture runs (for any listener).
    public let capturing: Bool
    public let listeners: Int
    /// False while a guest holds the capture exclusively. Status only.
    public let available: Bool?

    public init(listening: Bool, capturing: Bool, listeners: Int, available: Bool? = nil) {
        self.listening = listening
        self.capturing = capturing
        self.listeners = listeners
        self.available = available
    }

    private enum CodingKeys: String, CodingKey { case listening, capturing, listeners, available }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        listening = try container.decode(Bool.self, forKey: .listening)
        capturing = try container.decode(Bool.self, forKey: .capturing)
        listeners = try container.decodeIfPresent(Int.self, forKey: .listeners) ?? 0
        available = try container.decodeIfPresent(Bool.self, forKey: .available)
        guard (0...10_000).contains(listeners) else {
            throw DecodingError.dataCorruptedError(forKey: .listeners, in: container, debugDescription: "Out of range.")
        }
    }
}

/// The single device microphone recording, as this session sees it.
public struct ControllerRecordingStatus: Equatable, Sendable, Decodable {
    /// This session owns the recording artifact.
    public let owned: Bool
    public let recording: Bool
    public let seconds: Int
    public let bytes: Int64
    /// Whether a new recording could start (only when not owned).
    public let available: Bool?

    public init(owned: Bool, recording: Bool, seconds: Int, bytes: Int64, available: Bool? = nil) {
        self.owned = owned
        self.recording = recording
        self.seconds = seconds
        self.bytes = bytes
        self.available = available
    }

    static let maximumBytes: Int64 = 1 << 30

    private enum CodingKeys: String, CodingKey { case owned, recording, seconds, bytes, available }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        owned = try container.decode(Bool.self, forKey: .owned)
        let recording = try container.decodeIfPresent(Bool.self, forKey: .recording) ?? false
        let seconds = try container.decodeIfPresent(Int.self, forKey: .seconds) ?? 0
        let bytes = try container.decodeIfPresent(Int64.self, forKey: .bytes) ?? 0
        available = try container.decodeIfPresent(Bool.self, forKey: .available)
        guard (0...(7 * 24 * 3_600)).contains(seconds), (0...Self.maximumBytes).contains(bytes) else {
            throw DecodingError.dataCorruptedError(forKey: .bytes, in: container, debugDescription: "Out of range.")
        }
        // Another principal's recording is not this session's to show.
        self.recording = owned && recording
        self.seconds = owned ? seconds : 0
        self.bytes = owned ? bytes : 0
    }
}

/// This session's Talk route (`talk.route.*`).
public struct ControllerTalkRoute: Equatable, Sendable, Decodable {
    /// `speaker`, `mic` or `both`.
    public let mode: String
    /// False: the device-wide route applies because this session chose none.
    public let session: Bool

    public init(mode: String, session: Bool) {
        self.mode = mode
        self.session = session
    }

    static let modes: Set<String> = ["speaker", "mic", "both"]

    private enum CodingKeys: String, CodingKey { case mode, session }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        mode = try container.decode(String.self, forKey: .mode)
        session = try container.decodeIfPresent(Bool.self, forKey: .session) ?? false
        guard Self.modes.contains(mode) else {
            throw DecodingError.dataCorruptedError(forKey: .mode, in: container, debugDescription: "Unknown mode.")
        }
    }
}

/// Camera state plus this session's rights over it (`camera.live.*`).
public struct ControllerCameraStatus: Equatable, Sendable, Decodable {
    /// The device camera state. It carries no recording path: downloads use
    /// the transfer channel, not a device path.
    public let camera: DeviceCameraStatus
    /// This session holds camera control (switch and record).
    public let controlled: Bool
    /// Control could be taken now.
    public let available: Bool
    /// This session owns the camera recording.
    public let recordingOwned: Bool

    public init(camera: DeviceCameraStatus, controlled: Bool, available: Bool, recordingOwned: Bool) {
        self.camera = camera
        self.controlled = controlled
        self.available = available
        self.recordingOwned = recordingOwned
    }

    private enum CodingKeys: String, CodingKey {
        case controlled, available, recordingOwned = "recording_owned"
    }

    public init(from decoder: Decoder) throws {
        let wire = try WireCameraStatus(from: decoder)
        let base = try wire.validated()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        controlled = try container.decodeIfPresent(Bool.self, forKey: .controlled) ?? false
        available = try container.decodeIfPresent(Bool.self, forKey: .available) ?? false
        recordingOwned = try container.decodeIfPresent(Bool.self, forKey: .recordingOwned) ?? false
        camera = DeviceCameraStatus(
            enabled: base.enabled, state: base.state, position: base.position, generation: base.generation,
            fps: base.fps, bitrate: base.bitrate, owner: base.owner, frames: base.frames, bytes: base.bytes,
            lastFrameMilliseconds: base.lastFrameMilliseconds,
            recording: recordingOwned && base.recording,
            recordBytes: recordingOwned ? base.recordBytes : 0,
            recordMilliseconds: recordingOwned ? base.recordMilliseconds : 0,
            recordPath: nil
        )
    }
}

public extension ControllerOperationsClient {
    // MARK: audio.listen

    /// Joins or leaves shared listening. Starting the playback capture
    /// restarts `mediaserverd` on the device, which takes a moment.
    func setListening(_ source: ControllerListenSource, _ on: Bool) async throws -> ControllerListenStatus {
        let operation = "audio.\(source.rawValue).\(on ? "start" : "stop")"
        let status = try await perform(operation, as: ControllerListenStatus.self, timeout: on ? 20 : 10)
        guard status.listening == on else { throw ControllerOperationError.invalidReply }
        return status
    }

    func listenStatus(_ source: ControllerListenSource) async throws -> ControllerListenStatus {
        try await perform("audio.\(source.rawValue).status", as: ControllerListenStatus.self, retryingBusy: true)
    }

    func microphoneRecordingStatus() async throws -> ControllerRecordingStatus {
        try await perform("audio.record.status", as: ControllerRecordingStatus.self, retryingBusy: true)
    }

    /// Starts (`true`) or stops (`false`) this session's recording. Stopping
    /// keeps the artifact on the device until it is discarded.
    func setMicrophoneRecording(_ on: Bool) async throws -> ControllerRecordingStatus {
        try await perform(on ? "audio.record.start" : "audio.record.stop", as: ControllerRecordingStatus.self)
    }

    /// Deletes this session's recording artifact.
    func discardMicrophoneRecording() async throws {
        try await expectOK("audio.record.discard")
    }

    // MARK: microphone.talk

    func talkRoute() async throws -> ControllerTalkRoute {
        try await perform("talk.route.get", as: ControllerTalkRoute.self, retryingBusy: true)
    }

    /// Sets this session's route; other sessions keep theirs.
    func setTalkRoute(_ mode: String) async throws -> ControllerTalkRoute {
        guard ControllerTalkRoute.modes.contains(mode) else {
            throw DeviceConsoleInputError.invalidValue("Unknown Talk route.")
        }
        return try await perform("talk.route.set", ["mode": .string(mode)], as: ControllerTalkRoute.self)
    }

    // MARK: camera

    func cameraStatus() async throws -> ControllerCameraStatus {
        try await perform("camera.live.status", as: ControllerCameraStatus.self, retryingBusy: true)
    }

    /// Switches the running camera. Takes camera control for this session;
    /// `camera_not_live` when no camera runs.
    func setCameraPosition(_ position: DeviceCameraPosition) async throws -> ControllerCameraStatus {
        try await perform("camera.live.position", ["position": .string(position.rawValue)],
                          as: ControllerCameraStatus.self)
    }

    func setCameraRecording(_ on: Bool) async throws -> ControllerCameraStatus {
        try await perform(on ? "camera.record.start" : "camera.record.stop", as: ControllerCameraStatus.self)
    }

    func discardCameraRecording() async throws {
        try await expectOK("camera.record.discard")
    }
}
