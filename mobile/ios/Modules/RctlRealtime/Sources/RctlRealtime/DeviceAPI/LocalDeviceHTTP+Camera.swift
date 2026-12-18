import Foundation

/// Front or rear hardware camera on the controlled device.
public enum DeviceCameraPosition: String, Codable, CaseIterable, Equatable, Sendable {
    case back
    case front

    public var displayName: String {
        switch self {
        case .back: "Rear"
        case .front: "Front"
        }
    }
}

/// Live camera capture state reported by `rctld` (`/v1/cam_status`).
public enum DeviceCameraState: String, Codable, Equatable, Sendable {
    case off
    case waitingForApp = "waiting_for_app"
    case live
}

/// Validated snapshot of the device's live camera and MPEG-TS recorder state.
public struct DeviceCameraStatus: Equatable, Sendable {
    public let enabled: Bool
    public let state: DeviceCameraState
    public let position: DeviceCameraPosition
    public let generation: UInt64
    public let fps: Int
    public let bitrate: Int
    public let owner: String?
    public let frames: UInt64
    public let bytes: UInt64
    public let lastFrameMilliseconds: UInt64
    public let recording: Bool
    public let recordBytes: UInt64
    public let recordMilliseconds: UInt64
    public let recordPath: String?

    public init(
        enabled: Bool,
        state: DeviceCameraState,
        position: DeviceCameraPosition,
        generation: UInt64 = 0,
        fps: Int = 10,
        bitrate: Int = 1_500_000,
        owner: String? = nil,
        frames: UInt64 = 0,
        bytes: UInt64 = 0,
        lastFrameMilliseconds: UInt64 = 0,
        recording: Bool = false,
        recordBytes: UInt64 = 0,
        recordMilliseconds: UInt64 = 0,
        recordPath: String? = nil
    ) {
        self.enabled = enabled
        self.state = state
        self.position = position
        self.generation = generation
        self.fps = fps
        self.bitrate = bitrate
        self.owner = owner
        self.frames = frames
        self.bytes = bytes
        self.lastFrameMilliseconds = lastFrameMilliseconds
        self.recording = recording
        self.recordBytes = recordBytes
        self.recordMilliseconds = recordMilliseconds
        self.recordPath = recordPath
    }

    /// True when a completed, non-empty recording is available on the device.
    public var hasDownloadableRecording: Bool {
        !recording && recordBytes > 0 && recordPath != nil
    }
}

/// Domain errors mapped from the device's camera endpoints.
public enum DeviceCameraError: LocalizedError, Equatable, Sendable {
    /// HTTP 409 from `/v1/camera` while live camera is enabled.
    case liveCameraActiveForStill
    /// HTTP 409 from `/v1/cam_record?on=1` while live camera is off.
    case liveCameraRequiredForRecording
    /// Still photo capture returned empty or non-JPEG bytes.
    case invalidStillImage
    /// The device reported a recording path outside the accepted remote-path format.
    case invalidRecordingPath

    public var errorDescription: String? {
        switch self {
        case .liveCameraActiveForStill:
            return "Stop live camera before taking a still photo."
        case .liveCameraRequiredForRecording:
            return "Start live camera before recording."
        case .invalidStillImage:
            return "The device did not return a valid JPEG photo."
        case .invalidRecordingPath:
            return "The device returned an invalid recording path."
        }
    }
}

public extension LocalDeviceHTTP {
    static let defaultCameraFPS = 10
    static let defaultCameraBitrate = 1_500_000
    static let maximumStillPhotoBytes = 32 * 1024 * 1024
    static let maximumCameraRecordingBytes = 512 * 1024 * 1024

    /// Reads `/v1/cam_status`, optionally renewing the 30-second daemon lease (`?lease=1`).
    func cameraStatus(renewLease: Bool = false) async throws -> DeviceCameraStatus {
        let query: [(String, String)] = renewLease ? [("lease", "1")] : []
        let request = LocalDeviceRequest(.get, "/v1/cam_status", query: query, responseLimit: 64 * 1024, timeout: 10)
        let wire = try await json(WireCameraStatus.self, request)
        return try wire.validated()
    }

    /// Enables or disables live camera capture (`/v1/cam_live`).
    func setCameraLive(
        enabled: Bool,
        position: DeviceCameraPosition = .back,
        fps: Int = LocalDeviceHTTP.defaultCameraFPS,
        bitrate: Int = LocalDeviceHTTP.defaultCameraBitrate
    ) async throws -> DeviceCameraStatus {
        let query: [(String, String)]
        if enabled {
            let clampedFPS = min(max(fps, 5), 30)
            let clampedBitrate = min(max(bitrate, 300_000), 5_000_000)
            query = [
                ("on", "1"),
                ("pos", position.rawValue),
                ("fps", String(clampedFPS)),
                ("bitrate", String(clampedBitrate)),
            ]
        } else {
            query = [("on", "0")]
        }
        let request = LocalDeviceRequest(.get, "/v1/cam_live", query: query, responseLimit: 64 * 1024, timeout: 10)
        let wire = try await json(WireCameraStatus.self, request)
        return try wire.validated()
    }

    /// Starts or stops on-device MPEG-TS camera recording (`/v1/cam_record?on=1|0`).
    func setCameraRecording(_ enabled: Bool) async throws -> DeviceCameraStatus {
        let request = LocalDeviceRequest(
            .get,
            "/v1/cam_record",
            query: [("on", enabled ? "1" : "0")],
            responseLimit: 64 * 1024,
            timeout: 10
        )
        do {
            let wire = try await json(WireCameraStatus.self, request)
            return try wire.validated()
        } catch let LocalDeviceAPIError.http(status, _) where status == 409 && enabled {
            throw DeviceCameraError.liveCameraRequiredForRecording
        }
    }

    /// Stops any active recording and deletes the on-device recording file (`/v1/cam_record?discard=1`).
    func discardCameraRecording() async throws -> DeviceCameraStatus {
        let request = LocalDeviceRequest(
            .get,
            "/v1/cam_record",
            query: [("discard", "1")],
            responseLimit: 64 * 1024,
            timeout: 10
        )
        let wire = try await json(WireCameraStatus.self, request)
        return try wire.validated()
    }

    /// Captures a full-resolution JPEG still photo over LAN (`/v1/camera?pos=front|back`).
    /// Rejects non-JPEG payloads and translates HTTP 409 into `.liveCameraActiveForStill`.
    func captureCameraStill(position: DeviceCameraPosition) async throws -> Data {
        let request = LocalDeviceRequest(
            .get,
            "/v1/camera",
            query: [("pos", position.rawValue)],
            responseLimit: Self.maximumStillPhotoBytes,
            timeout: 15
        )
        let jpeg: Data
        do {
            jpeg = try await data(request)
        } catch let LocalDeviceAPIError.http(status, _) where status == 409 {
            throw DeviceCameraError.liveCameraActiveForStill
        }
        guard Self.isValidJPEG(jpeg) else {
            throw DeviceCameraError.invalidStillImage
        }
        return jpeg
    }

    /// Streams the finished MPEG-TS recording from `/v1/pull_stream` directly to `destination`.
    /// Validates `remotePath` as bounded remote data before issuing the request.
    func downloadCameraRecording(
        remotePath: String,
        to destination: URL,
        maxBytes: Int = LocalDeviceHTTP.maximumCameraRecordingBytes,
        progress: (@Sendable (Int64, Int64?) -> Void)? = nil
    ) async throws -> Int64 {
        guard Self.isValidRemotePath(remotePath) else {
            throw DeviceCameraError.invalidRecordingPath
        }
        let request = LocalDeviceRequest(
            .get,
            "/v1/pull_stream",
            query: [("path", remotePath)],
            responseLimit: maxBytes,
            timeout: 30
        )
        return try await download(request, to: destination, progress: progress)
    }

    static func isValidJPEG(_ data: Data) -> Bool {
        data.count >= 4 && data[data.startIndex] == 0xFF && data[data.startIndex + 1] == 0xD8
    }

    /// Validates a remote device path string as opaque data: absolute POSIX path,
    /// <= 1024 UTF-8 bytes, no control characters, no `..` traversal components.
    static func isValidRemotePath(_ path: String) -> Bool {
        guard path.hasPrefix("/"), !path.isEmpty, path.utf8.count <= 1024 else { return false }
        for scalar in path.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F { return false }
        }
        let components = path.split(separator: "/")
        return !components.contains("..")
    }
}

private struct WireCameraStatus: Decodable {
    let enabled: Bool
    let state: String
    let position: String
    let generation: UInt64?
    let fps: Int?
    let bitrate: Int?
    let owner: String?
    let frames: UInt64?
    let bytes: UInt64?
    let last_frame_ms: UInt64?
    let recording: Bool?
    let record_bytes: UInt64?
    let record_ms: UInt64?
    let record_path: String?

    func validated() throws -> DeviceCameraStatus {
        guard let parsedState = DeviceCameraState(rawValue: state),
              let parsedPosition = DeviceCameraPosition(rawValue: position) else {
            throw LocalDeviceAPIError.invalidResponse
        }
        let cleanOwner: String? = owner.flatMap { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return String(trimmed.prefix(128))
        }
        let validRecordPath: String? = record_path.flatMap { path in
            LocalDeviceHTTP.isValidRemotePath(path) ? path : nil
        }
        return DeviceCameraStatus(
            enabled: enabled,
            state: parsedState,
            position: parsedPosition,
            generation: generation ?? 0,
            fps: max(0, min(fps ?? 10, 120)),
            bitrate: max(0, min(bitrate ?? 1_500_000, 50_000_000)),
            owner: cleanOwner,
            frames: frames ?? 0,
            bytes: bytes ?? 0,
            lastFrameMilliseconds: last_frame_ms ?? 0,
            recording: recording ?? false,
            recordBytes: record_bytes ?? 0,
            recordMilliseconds: record_ms ?? 0,
            recordPath: validRecordPath
        )
    }
}
