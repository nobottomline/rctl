import Foundation
import RctlRealtime

/// Camera control over the relay (`camera.live.*`, `camera.record.*`,
/// `camera` scope). The camera PeerConnection's track is the live lease, so
/// this service never starts or stops the camera: watching is a session
/// media switch. Switching and recording take camera control for this
/// session; another controller can still watch. Stills and recording
/// downloads use the transfer channel and stay gated off.
final class RelayRemoteCameraService: RemoteCameraServicing {
    private let operations: ControllerOperationsClient

    init(operations: ControllerOperationsClient) {
        self.operations = operations
    }

    var startsLiveCapture: Bool { false }

    func status(renewLease: Bool) async throws -> DeviceCameraStatus {
        try await operations.cameraStatus().camera
    }

    /// Only switches a running camera; `camera_not_live` otherwise.
    func setLive(enabled: Bool, position: DeviceCameraPosition, fps: Int, bitrate: Int) async throws -> DeviceCameraStatus {
        guard enabled else { throw RemoteCameraServiceError.relayLiveIsMediaSwitch }
        return try await operations.setCameraPosition(position).camera
    }

    func setRecording(_ enabled: Bool) async throws -> DeviceCameraStatus {
        try await operations.setCameraRecording(enabled).camera
    }

    func discardRecording() async throws -> DeviceCameraStatus {
        try await operations.discardCameraRecording()
        return try await operations.cameraStatus().camera
    }

    func captureStill(position: DeviceCameraPosition) async throws -> Data {
        throw RemoteCameraServiceError.unavailableOverRelay
    }

    func downloadRecording(remotePath: String, to destination: URL,
                           progress: (@Sendable (Int64, Int64?) -> Void)?) async throws -> Int64 {
        throw RemoteCameraServiceError.unavailableOverRelay
    }
}

enum RemoteCameraServiceError: LocalizedError, Equatable {
    case relayLiveIsMediaSwitch
    case unavailableOverRelay

    var errorDescription: String? {
        switch self {
        case .relayLiveIsMediaSwitch: "Over the relay, the camera runs while the session shows it."
        case .unavailableOverRelay: RemoteFeatureBlock.relayLater.message
        }
    }
}
