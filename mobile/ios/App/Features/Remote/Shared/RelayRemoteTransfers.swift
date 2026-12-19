import Foundation
import RctlRealtime

/// The user data tree relay writes are confined to without `terminal`:
/// entries strictly below `/var/mobile` (or `/private/var/mobile`). This is
/// the lexical check the device also runs first; the device additionally
/// resolves links, so a path inside can still answer `outside_user_area`.
enum RemoteUserArea {
    static func contains(_ path: String) -> Bool {
        guard let normalized = DeviceFilePath.normalize(path) else { return false }
        return normalized.hasPrefix("/var/mobile/") || normalized.hasPrefix("/private/var/mobile/")
    }
}

enum RelayRemoteTransfers {
    /// Downloads a bounded object (a thumbnail, preview, still or screenshot)
    /// through an owner-only scratch file and returns its bytes. The file is
    /// deleted on every path.
    static func data(_ source: ControllerTransferSource, transfers: ControllerTransferClient,
                     maximumBytes: UInt64, store: RemoteTransferFileStore = RemoteTransferFileStore()) async throws -> Data {
        let file = try store.makeFile(forRemoteName: "transfer", fallback: "transfer")
        defer { store.remove(file) }
        let result = try await transfers.download(source, to: file.url, maximumBytes: maximumBytes)
        let data = try Data(contentsOf: file.url, options: .mappedIfSafe)
        guard UInt64(data.count) == result.size else { throw ControllerTransferError.integrityMismatch }
        return Data(data)
    }

    /// Adapts a tool's progress callback to the transfer client's.
    static func progress(_ progress: (@Sendable (Int64, Int64?) -> Void)?) -> (@Sendable (UInt64, UInt64) -> Void)? {
        guard let progress else { return nil }
        return { done, total in progress(Int64(clamping: done), Int64(clamping: total)) }
    }
}

/// Biometrics or passcode before a relay controller with `terminal` asks
/// the device for a token that can authorize a root-equivalent write
/// (protocol/controller-operations-v1.md, "Confirmation"). A phone without a
/// passcode is refused, like the relay terminal. Without `terminal` the
/// device never performs such a write, so no prompt is shown.
@MainActor
struct RemoteRelayWriteGate {
    let services: RemoteDeviceServices
    let authentication: DeviceOwnerAuthenticating

    var holdsTerminal: Bool {
        services.featureContext.scopes?.contains("terminal") == true
    }

    /// Throws `CancellationError` when the person cancels and a
    /// `RemoteFilesError.authentication` when the phone cannot confirm.
    func confirmOwner(changing path: String) async throws {
        let name = DeviceFilePath.lastComponent(of: DeviceFilePath.normalize(path) ?? path)
        switch await authentication.authenticate(reason: "change “\(name)” on \(services.deviceName)",
                                                 requiringPasscode: true) {
        case .authorized: return
        case .cancelled: throw CancellationError()
        case let .failed(message): throw RemoteFilesError.authentication(message)
        }
    }
}
