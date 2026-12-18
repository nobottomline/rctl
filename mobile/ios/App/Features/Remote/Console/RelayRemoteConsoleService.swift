import Foundation
import RctlRealtime

/// Console over the relay's controller operations. Device information and
/// diagnostics need `screen.view`; actions need `device.control`. Scripts
/// (`/v1/script`) are never exposed to relay controllers, and respring needs
/// the confirmed transfer-stage operation, so both stay unavailable here.
@MainActor
final class RelayRemoteConsoleService: RemoteConsoleServicing {
    private let services: RemoteDeviceServices
    private let operations: ControllerOperationsClient

    init(services: RemoteDeviceServices, operations: ControllerOperationsClient) {
        self.services = services
        self.operations = operations
    }

    private func client(for capability: RemoteCapability) throws -> ControllerOperationsClient {
        if case let .unavailable(block) = services.availability(of: capability) {
            throw RemoteConsoleError.unavailable(block)
        }
        return operations
    }

    func deviceInfo() async throws -> DeviceInfo {
        try await client(for: .deviceInfo).deviceInfo()
    }

    func audioOutputInfo() async throws -> DeviceAudioOutputInfo {
        try await client(for: .deviceSpeaker).audioOutput()
    }

    func setBrightness(_ value: Double) async throws {
        try await client(for: .brightness).setBrightness(value)
    }

    func diagnostics() async throws -> DeviceDiagnostics {
        try await client(for: .deviceInfo).diagnostics()
    }

    func apps() async throws -> [DeviceApp] {
        try await client(for: .console).apps()
    }

    func launchApp(bundleID: String) async throws {
        try await client(for: .console).launchApp(bundleID: bundleID)
    }

    func openURL(_ urlString: String) async throws {
        try await client(for: .console).openURL(urlString)
    }

    func typeText(_ text: String) async throws {
        try await client(for: .console).typeText(text)
    }

    func showAlert(title: String, message: String) async throws {
        try await client(for: .console).showAlert(title: title, message: message)
    }

    func showToast(_ text: String) async throws {
        try await client(for: .console).showToast(text)
    }

    func showBanner(_ text: String, seconds: Double) async throws {
        try await client(for: .console).playEffect(.banner(text: text, seconds: seconds))
    }

    func speak(_ text: String, pitch: Double?, rate: Double?) async throws {
        try await client(for: .console).playEffect(.say(text: text, pitch: pitch, rate: rate))
    }

    func playSound(id: UInt32) async throws {
        try await client(for: .console).playEffect(.sound(id: id))
    }

    func flashScreen(times: Int, hexColor: String) async throws {
        try await client(for: .console).playEffect(.flash(times: times, hexColor: hexColor))
    }

    func spook(_ text: String) async throws {
        try await client(for: .console).playEffect(.spook(text: text))
    }

    func runScript(_ jsonString: String) async throws {
        _ = try client(for: .automation)
        throw RemoteConsoleError.unavailable(.localNetworkOnly)
    }

    func respring() async throws {
        _ = try client(for: .respring)
        throw RemoteConsoleError.unavailable(.localNetworkOnly)
    }
}
