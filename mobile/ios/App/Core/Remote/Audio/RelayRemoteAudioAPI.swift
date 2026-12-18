import Foundation
import RctlRealtime

/// The Audio tool's device calls over the relay's controller operations.
///
/// Listening is shared on the device: this session joins or leaves, and the
/// capture stops only when the last listener leaves. Packets keep arriving
/// on the `audio` and `room-mic` channels. The device releases everything
/// this session holds when its peer closes, so a stop that cannot be sent
/// any more (channel already closed) is not a leak.
@MainActor
final class RelayRemoteAudioAPI: RemoteAudioAPI {
    private let operations: ControllerOperationsClient

    init(operations: ControllerOperationsClient) {
        self.operations = operations
    }

    func setListen(_ on: Bool) async throws {
        _ = try await operations.setListening(.playback, on)
    }

    func setRoomMicrophone(_ on: Bool) async throws {
        _ = try await operations.setListening(.roomMicrophone, on)
    }

    func talkRoute() async throws -> RemoteTalkRoute {
        try Self.route(try await operations.talkRoute())
    }

    func setTalkRoute(_ route: RemoteTalkRoute) async throws -> RemoteTalkRoute {
        let confirmed = try Self.route(try await operations.setTalkRoute(route.rawValue))
        guard confirmed == route else { throw RemoteAudioAPIError.unconfirmed }
        return confirmed
    }

    private static func route(_ reply: ControllerTalkRoute) throws -> RemoteTalkRoute {
        guard let route = RemoteTalkRoute(rawValue: reply.mode) else { throw ControllerOperationError.invalidReply }
        return route
    }

    func deviceSpeaker() async throws -> Bool {
        guard let device = try await operations.audioOutput().deviceEnabled else { throw ControllerOperationError.invalidReply }
        return device
    }

    func setDeviceSpeaker(_ on: Bool) async throws -> Bool {
        guard let device = try await operations.setAudioOutput(enabled: on).deviceEnabled else {
            throw ControllerOperationError.invalidReply
        }
        guard device == on else { throw RemoteAudioAPIError.unconfirmed }
        return device
    }

    func recordingStatus() async throws -> RemoteMicRecordingStatus {
        RemoteMicRecordingStatus(try await operations.microphoneRecordingStatus())
    }

    func setRecording(_ on: Bool) async throws {
        _ = try await operations.setMicrophoneRecording(on)
    }

    func discardRecording() async throws {
        try await operations.discardMicrophoneRecording()
    }

    /// `capture.download` needs the transfer channel, which this build does
    /// not use yet. The capability gate keeps the control disabled.
    func downloadRecording(path: String, to destination: URL,
                           progress: (@Sendable (Int64, Int64?) -> Void)?) async throws -> Int64 {
        throw RemoteAudioAPIError.invalidRecording
    }

    func releaseCapture(listen: Bool, roomMicrophone: Bool) {
        guard listen || roomMicrophone else { return }
        let operations = operations
        RemoteAudioBackgroundWork.run(named: "Stop device audio") {
            if listen { _ = try? await operations.setListening(.playback, false) }
            if roomMicrophone { _ = try? await operations.setListening(.roomMicrophone, false) }
        }
    }
}

extension RemoteMicRecordingStatus {
    /// A relay status names no device path: the file is downloaded by
    /// handle over the transfer channel, never by path.
    init(_ status: ControllerRecordingStatus) {
        self.init(recording: status.recording, seconds: status.seconds, bytes: status.bytes, path: nil)
    }
}
