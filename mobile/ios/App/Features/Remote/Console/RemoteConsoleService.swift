import Foundation
import RctlRealtime

enum RemoteConsoleError: LocalizedError, Equatable {
    case unavailable(RemoteFeatureBlock)
    case controlInterrupted

    var errorDescription: String? {
        switch self {
        case let .unavailable(block): block.message
        case .controlInterrupted: "Script stopped because the control connection became unavailable."
        }
    }
}

@MainActor
protocol RemoteConsoleServicing: AnyObject {
    func deviceInfo() async throws -> DeviceInfo
    func audioOutputInfo() async throws -> DeviceAudioOutputInfo
    func setBrightness(_ value: Double) async throws
    func diagnostics() async throws -> DeviceDiagnostics
    func apps() async throws -> [DeviceApp]
    func launchApp(bundleID: String) async throws
    func validateOpenURL(_ raw: String) throws -> String
    func openURL(_ urlString: String) async throws
    func typeText(_ text: String) async throws
    func showAlert(title: String, message: String) async throws
    func showToast(_ text: String) async throws
    func showBanner(_ text: String, seconds: Double) async throws
    func speak(_ text: String, pitch: Double?, rate: Double?) async throws
    func playSound(id: UInt32) async throws
    func flashScreen(times: Int, hexColor: String) async throws
    func spook(_ text: String) async throws
    func runScript(_ jsonString: String) async throws
    func respring() async throws
}

extension RemoteConsoleServicing {
    func validateOpenURL(_ raw: String) throws -> String {
        try DeviceConsoleValidation.validateOpenURL(raw)
    }
}

@MainActor
final class LiveRemoteConsoleService: RemoteConsoleServicing {
    private let services: RemoteDeviceServices

    init(services: RemoteDeviceServices) {
        self.services = services
    }

    private func client(for capability: RemoteCapability) throws -> LocalDeviceHTTP {
        if case let .unavailable(block) = services.availability(of: capability) {
            throw RemoteConsoleError.unavailable(block)
        }
        guard let http = services.http(for: capability) else {
            throw RemoteConsoleError.unavailable(.localNetworkOnly)
        }
        return http
    }

    func deviceInfo() async throws -> DeviceInfo {
        try await client(for: .console).deviceInfo()
    }

    func audioOutputInfo() async throws -> DeviceAudioOutputInfo {
        try await client(for: .console).audioOutputInfo()
    }

    func setBrightness(_ value: Double) async throws {
        try await client(for: .brightness).setBrightness(value)
    }

    func diagnostics() async throws -> DeviceDiagnostics {
        try await client(for: .console).diagnostics()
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
        try await client(for: .console).showBanner(text, seconds: seconds)
    }

    func speak(_ text: String, pitch: Double?, rate: Double?) async throws {
        try await client(for: .console).speak(text, pitch: pitch, rate: rate)
    }

    func playSound(id: UInt32) async throws {
        try await client(for: .console).playSound(id: id)
    }

    func flashScreen(times: Int, hexColor: String) async throws {
        try await client(for: .console).flashScreen(times: times, hexColor: hexColor)
    }

    func spook(_ text: String) async throws {
        try await client(for: .console).spook(text)
    }

    func runScript(_ jsonString: String) async throws {
        try await client(for: .automation).runScript(jsonString)
    }

    func respring() async throws {
        try await client(for: .respring).respring()
    }
}

/// In-memory synthetic Console service for Debug demo and UI tests.
@MainActor
final class DemoRemoteConsoleService: RemoteConsoleServicing {
    private var brightness: Double = 0.72
    private(set) var lastActionDescription: String?

    func deviceInfo() async throws -> DeviceInfo {
        DeviceInfo(
            name: "Studio iPad",
            model: "iPad",
            modelID: "iPad13,1",
            ios: "14.8",
            build: "18H17",
            battery: "84%",
            batteryState: "charging",
            brightness: brightness,
            cpu: "arm64e · 8 cores",
            memory: "8 GB",
            storage: "184 GB free of 256 GB",
            uptime: "4d 11h",
            udid: "00008101-0000000000000000",
            serial: "DEMO00000001"
        )
    }

    func audioOutputInfo() async throws -> DeviceAudioOutputInfo {
        DeviceAudioOutputInfo(deviceEnabled: true, volume: 0.60)
    }

    func setBrightness(_ value: Double) async throws {
        brightness = min(max(value, 0), 1)
        lastActionDescription = "Brightness \(Int((brightness * 100).rounded()))%"
    }

    func diagnostics() async throws -> DeviceDiagnostics {
        DeviceDiagnostics(categories: [
            .init(title: "Jailbreak", fields: [
                .init(label: "Type", value: "rootful"),
                .init(label: "Manager", value: "Sileo"),
                .init(label: "Injection", value: "libhooker"),
                .init(label: "Packages", value: "142"),
                .init(label: "Tweaks", value: "8"),
                .init(label: "SSH", value: "running"),
            ]),
            .init(title: "Performance", fields: [
                .init(label: "Load avg", value: "0.74 · 0.62 · 0.58"),
                .init(label: "Memory", value: "3.2 GB used of 8.0 GB"),
                .init(label: "Wired", value: "1.1 GB"),
                .init(label: "Compressed", value: "0.4 GB"),
                .init(label: "Top process", value: "SpringBoard"),
            ]),
            .init(title: "Storage", fields: [
                .init(label: "Data", value: "184.2 GB free of 256.0 GB"),
                .init(label: "System volume", value: "8.4 GB"),
            ]),
            .init(title: "Network", fields: [
                .init(label: "en0", value: "192.0.2.20"),
            ]),
        ])
    }

    func apps() async throws -> [DeviceApp] {
        [
            DeviceApp(id: "com.apple.mobilecal", name: "Calendar"),
            DeviceApp(id: "com.apple.camera", name: "Camera"),
            DeviceApp(id: "com.apple.mobiletimer", name: "Clock"),
            DeviceApp(id: "com.apple.DocumentsApp", name: "Files"),
            DeviceApp(id: "com.apple.mobilemail", name: "Mail"),
            DeviceApp(id: "com.apple.MobileSMS", name: "Messages"),
            DeviceApp(id: "com.apple.Music", name: "Music"),
            DeviceApp(id: "com.apple.mobilenotes", name: "Notes"),
            DeviceApp(id: "com.apple.mobileslideshow", name: "Photos"),
            DeviceApp(id: "com.apple.mobilesafari", name: "Safari"),
            DeviceApp(id: "com.apple.Preferences", name: "Settings"),
            DeviceApp(id: "org.coolstar.SileoStore", name: "Sileo"),
            DeviceApp(id: "com.apple.weather", name: "Weather"),
        ]
    }

    func launchApp(bundleID: String) async throws {
        _ = try DeviceConsoleValidation.validateBundleID(bundleID)
        lastActionDescription = "Launched \(bundleID)"
    }

    func openURL(_ urlString: String) async throws {
        let valid = try DeviceConsoleValidation.validateOpenURL(urlString)
        lastActionDescription = "Opened \(valid)"
    }

    func typeText(_ text: String) async throws {
        guard !text.isEmpty else { throw DeviceConsoleInputError.emptyInput("Text") }
        lastActionDescription = "Typed text"
    }

    func showAlert(title: String, message: String) async throws {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DeviceConsoleInputError.emptyInput("Title or message")
        }
        lastActionDescription = "Shown alert"
    }

    func showToast(_ text: String) async throws {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DeviceConsoleInputError.emptyInput("Toast message")
        }
        lastActionDescription = "Shown toast"
    }

    func showBanner(_ text: String, seconds: Double) async throws {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DeviceConsoleInputError.emptyInput("Banner text")
        }
        lastActionDescription = "Shown banner"
    }

    func speak(_ text: String, pitch: Double?, rate: Double?) async throws {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DeviceConsoleInputError.emptyInput("Speech text")
        }
        lastActionDescription = "Spoke text"
    }

    func playSound(id: UInt32) async throws {
        lastActionDescription = "Played sound \(id)"
    }

    func flashScreen(times: Int, hexColor: String) async throws {
        _ = try DeviceConsoleValidation.validateHexColor(hexColor)
        lastActionDescription = "Flashed screen"
    }

    func spook(_ text: String) async throws {
        lastActionDescription = "Ran spook"
    }

    func runScript(_ jsonString: String) async throws {
        _ = try DeviceConsoleValidation.validateScriptJSON(jsonString)
        lastActionDescription = "Ran script"
    }

    func respring() async throws {
        lastActionDescription = "Respring requested"
    }
}
