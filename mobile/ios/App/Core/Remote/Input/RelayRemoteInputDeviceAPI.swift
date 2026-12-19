import Foundation
import RctlRealtime

/// Orientation lock and the paste path over the relay
/// (`device.orientation.*`, `clipboard.write`; both `device.control`).
struct RelayRemoteInputDeviceAPI: RemoteInputDeviceAPI {
    let operations: ControllerOperationsClient

    func orientation() async throws -> RemoteOrientationStatus {
        RemoteOrientationStatus(try await operations.orientation())
    }

    func setOrientation(_ choice: RemoteOrientationChoice) async throws {
        _ = try await operations.setOrientation(choice.rawValue)
    }

    func setClipboard(_ text: String) async throws {
        try await operations.setClipboard(text)
    }
}

extension RemoteOrientationStatus {
    /// Same reading as the LAN reply: unlocked means automatic.
    init(_ state: ControllerOrientationState) {
        let choice = state.locked
            ? (RemoteOrientationChoice(rawValue: state.orientation == 0 ? 1 : state.orientation) ?? .portrait)
            : .automatic
        self.init(supported: state.supported, choice: choice)
    }
}
