import Foundation
import RctlRealtime

/// Device orientation as `/v1/orientation` numbers it: 0 follows the device's
/// sensor, 1…4 lock the interface to one orientation.
enum RemoteOrientationChoice: Int, CaseIterable, Sendable {
    case automatic = 0
    case portrait = 1
    case portraitUpsideDown = 2
    case landscapeLeft = 3
    case landscapeRight = 4

    var title: String {
        switch self {
        case .automatic: "Automatic"
        case .portrait: "Portrait"
        case .portraitUpsideDown: "Portrait upside down"
        case .landscapeLeft: "Landscape left"
        case .landscapeRight: "Landscape right"
        }
    }
}

struct RemoteOrientationStatus: Equatable, Sendable {
    var supported: Bool
    var choice: RemoteOrientationChoice

    /// Validates a `/v1/orientation` reply: `{supported, locked, orientation}`.
    static func parse(_ data: Data) throws -> RemoteOrientationStatus {
        guard data.count <= 4096,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LocalDeviceAPIError.invalidResponse
        }
        if object["error"] != nil { throw LocalDeviceAPIError.invalidResponse }
        let supported = (object["supported"] as? NSNumber).map(\.boolValue) ?? false
        let locked = (object["locked"] as? NSNumber).map(\.boolValue) ?? false
        let raw = (object["orientation"] as? NSNumber)?.intValue ?? 0
        guard (0...4).contains(raw) else { throw LocalDeviceAPIError.invalidResponse }
        let choice = locked ? (RemoteOrientationChoice(rawValue: raw == 0 ? 1 : raw) ?? .portrait) : .automatic
        return RemoteOrientationStatus(supported: supported, choice: choice)
    }
}

/// LAN-only device calls the input tools need. Relay controllers have no
/// generic device tunnel, so these exist only with a `LocalDeviceHTTP`.
protocol RemoteInputDeviceAPI: Sendable {
    func orientation() async throws -> RemoteOrientationStatus
    func setOrientation(_ choice: RemoteOrientationChoice) async throws
    /// Replaces the device pasteboard with `text` (UTF-8).
    func setClipboard(_ text: String) async throws
}

struct LiveRemoteInputDeviceAPI: RemoteInputDeviceAPI {
    let http: LocalDeviceHTTP

    func orientation() async throws -> RemoteOrientationStatus {
        try RemoteOrientationStatus.parse(try await http.data(LocalDeviceRequest(.get, "/v1/orientation", responseLimit: 4096, timeout: 6)))
    }

    func setOrientation(_ choice: RemoteOrientationChoice) async throws {
        struct Body: Encodable { let orientation: Int }
        var request = try LocalDeviceRequest.json("/v1/orientation", body: Body(orientation: choice.rawValue), responseLimit: 4096)
        request.timeout = 6
        _ = try await http.data(request)
    }

    func setClipboard(_ text: String) async throws {
        let request = LocalDeviceRequest(.post, "/v1/clipboard", body: Data(text.utf8), contentType: "text/plain; charset=utf-8",
                                         responseLimit: 4096, timeout: 6)
        try await http.perform(request)
    }
}

/// In-memory stand-in for the Debug demo: no network.
actor DemoRemoteInputDeviceAPI: RemoteInputDeviceAPI {
    private var current: RemoteOrientationChoice = .automatic
    private(set) var clipboard = ""

    func orientation() async throws -> RemoteOrientationStatus {
        try await Task.sleep(nanoseconds: 150_000_000)
        return RemoteOrientationStatus(supported: true, choice: current)
    }

    func setOrientation(_ choice: RemoteOrientationChoice) async throws {
        try await Task.sleep(nanoseconds: 200_000_000)
        current = choice
    }

    func setClipboard(_ text: String) async throws {
        clipboard = text
    }
}

/// Non-ASCII text goes to the device through its pasteboard and a Command-V
/// keystroke; `/v1/type` and the HID path are ASCII only.
enum RemotePasteText {
    static let maximumCharacters = 256
    static let maximumBytes = 2048

    enum Rejection: Equatable { case empty, tooLong }

    static func validate(_ text: String) -> Rejection? {
        if text.isEmpty { return .empty }
        if text.count > maximumCharacters || text.utf8.count > maximumBytes || text.contains("\u{0}") { return .tooLong }
        return nil
    }
}
