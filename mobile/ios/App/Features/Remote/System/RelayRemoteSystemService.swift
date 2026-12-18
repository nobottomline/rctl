import Foundation
import RctlRealtime

/// Read-only System inventory over the relay (`system.inventory`,
/// `system.pkg_meta`, `system.pkg_files`, `system.owner`; `device.control`).
/// Tweak toggles, package removal and respring are confirmed operations of
/// the transfer stage and stay unavailable here.
@MainActor
final class RelayRemoteSystemService: RemoteSystemServicing {
    private let services: RemoteDeviceServices
    private let operations: ControllerOperationsClient

    init(services: RemoteDeviceServices, operations: ControllerOperationsClient) {
        self.services = services
        self.operations = operations
    }

    private func client(for capability: RemoteCapability) throws -> ControllerOperationsClient {
        if case let .unavailable(block) = services.availability(of: capability) {
            throw RemoteSystemError.unavailable(block)
        }
        return operations
    }

    func packages() async throws -> [DevicePackage] {
        try await client(for: .system).packages()
    }

    func packageMeta(id: String) async throws -> DevicePackageMeta {
        try await client(for: .system).packageMeta(id: id)
    }

    func packageFiles(id: String) async throws -> [String] {
        try await client(for: .system).packageFiles(id: id)
    }

    func packageOwner(path: String) async throws -> String? {
        try await client(for: .system).packageOwner(path: path)
    }

    func tweaks() async throws -> [DeviceTweak] {
        try await client(for: .system).tweaks()
    }

    func dylibs() async throws -> DeviceDylibList {
        try await client(for: .system).dylibs()
    }

    func toggleTweak(path: String, enabled: Bool) async throws -> DeviceTweakToggleResult {
        _ = try client(for: .systemDestructive)
        throw RemoteSystemError.unavailable(.localNetworkOnly)
    }

    func removePackage(id: String) async throws -> DevicePackageRemoveResult {
        _ = try client(for: .systemDestructive)
        throw RemoteSystemError.unavailable(.localNetworkOnly)
    }

    func respring() async throws {
        _ = try client(for: .respring)
        throw RemoteSystemError.unavailable(.localNetworkOnly)
    }
}
