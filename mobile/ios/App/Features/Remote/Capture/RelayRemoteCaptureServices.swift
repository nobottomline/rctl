import Foundation
import RctlRealtime

/// Device pasteboard over the relay (`clipboard.read` / `clipboard.write`,
/// `device.control`). Replies carry at most 32 KiB of text.
final class RelayRemoteClipboardService: RemoteClipboardServicing {
    private let operations: ControllerOperationsClient

    init(operations: ControllerOperationsClient) {
        self.operations = operations
    }

    var maximumSendBytes: Int { ControllerOperationValidation.clipboardBytes }

    func fetchClipboard() async throws -> String {
        try await fetchClipboardContent().text
    }

    func fetchClipboardContent() async throws -> RemoteClipboardContent {
        let reply = try await operations.clipboard()
        return RemoteClipboardContent(text: reply.text, truncated: reply.truncated)
    }

    func sendClipboard(_ text: String) async throws {
        let payload = try LocalDeviceHTTP.validateClipboardText(text)
        guard payload.count <= maximumSendBytes else {
            throw DeviceClipboardError.tooLarge(limitBytes: maximumSendBytes)
        }
        try await operations.setClipboard(text)
    }
}

/// The shared screen encoder over the relay (`screen.quality.*`,
/// `screen.view`). A local `/stream` viewer configures the encoder itself;
/// the device then refuses changes with `stream_viewer_active`.
final class RelayRemoteQualityService: RemoteQualityServicing {
    private let operations: ControllerOperationsClient

    init(operations: ControllerOperationsClient) {
        self.operations = operations
    }

    func currentQuality() async throws -> RemoteQualityReading? {
        let quality = try await operations.screenQuality()
        return RemoteQualityReading(
            config: DeviceQualityConfig(scale: quality.scale, fps: quality.fps, bitrate: quality.bitrate),
            localViewerActive: quality.streamViewerActive
        )
    }

    func applyQuality(_ config: DeviceQualityConfig) async throws {
        _ = try await operations.setScreenQuality(config)
    }
}
