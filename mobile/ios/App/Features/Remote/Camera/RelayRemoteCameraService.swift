import Foundation
import RctlRealtime

/// Camera control over the relay (`camera.live.*`, `camera.record.*`,
/// `camera` scope). The camera PeerConnection's track is the live lease, so
/// this service never starts or stops the camera: watching is a session
/// media switch. Switching and recording take camera control for this
/// session; another controller can still watch. Stills (`camera.snapshot`)
/// and the recording export (`capture.download`) stream on the screen
/// peer's transfer channel; the recording is found by this session's
/// ownership, never by a device path.
final class RelayRemoteCameraService: RemoteCameraServicing {
    private let operations: ControllerOperationsClient
    private let transfers: ControllerTransferClient?

    init(operations: ControllerOperationsClient, transfers: ControllerTransferClient? = nil) {
        self.operations = operations
        self.transfers = transfers
    }

    var startsLiveCapture: Bool { false }
    var exportsRecordingByOwnership: Bool { transfers != nil }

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
        guard let transfers else { throw RemoteCameraServiceError.unavailableOverRelay }
        return try await RelayRemoteTransfers.data(.cameraSnapshot(position), transfers: transfers,
                                                   maximumBytes: ControllerTransferBounds.cameraStillBytes)
    }

    /// `remotePath` is ignored: the device exports the recording this
    /// session owns.
    func downloadRecording(remotePath: String, to destination: URL,
                           progress: (@Sendable (Int64, Int64?) -> Void)?) async throws -> Int64 {
        guard let transfers else { throw RemoteCameraServiceError.unavailableOverRelay }
        let result = try await transfers.download(.capture(.camera), to: destination,
                                                  maximumBytes: ControllerTransferBounds.cameraRecordingBytes,
                                                  progress: RelayRemoteTransfers.progress(progress))
        return Int64(clamping: result.size)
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
