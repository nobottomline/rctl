import Foundation
import RctlRealtime

/// System over the relay. The inventory (`system.inventory`,
/// `system.pkg_meta`, `system.pkg_files`, `system.owner`) needs
/// `device.control`. Tweak toggles, package removal and respring need
/// `system.destructive` and a device that serves them
/// (`controller.transfer_v2`); each issues a single-use token for its exact
/// target after the screen confirmed it. The device refuses rctl's own
/// tweaks and packages it protects.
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
        let operations = try client(for: .systemDestructive)
        let valid = try DeviceSystemValidation.validateTweakPath(path)
        guard let name = Self.tweakName(fromPath: valid) else {
            throw RemoteSystemError.unsupportedTweakName(DeviceFilePath.lastComponent(of: valid))
        }
        try await operations.setTweak(named: name, enabled: enabled)
        return DeviceTweakToggleResult(ok: true, enabled: enabled)
    }

    func removePackage(id: String) async throws -> DevicePackageRemoveResult {
        let operations = try client(for: .systemDestructive)
        let valid = try DeviceSystemValidation.validatePackageID(id)
        let removal = try await operations.removePackage(id: valid)
        let output = removal.truncated ? removal.output + "\n…" : removal.output
        return DevicePackageRemoveResult(ok: removal.ok, output: output)
    }

    func respring() async throws {
        try await client(for: .respring).respring()
    }

    /// The device toggles `<name>.dylib` and `<name>.plist` together and
    /// accepts names of letters, digits, `.`, `-` and `_`
    /// (core/net/ControllerDispatcher.cpp).
    static func tweakName(fromPath path: String) -> String? {
        var name = DeviceFilePath.lastComponent(of: path)
        if name.hasSuffix(".disabled") { name.removeLast(".disabled".count) }
        guard name.hasSuffix(".dylib") else { return nil }
        name.removeLast(".dylib".count)
        let allowed = name.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || ".-_".unicodeScalars.contains(scalar))
        }
        guard !name.isEmpty, name.utf8.count <= 160, allowed, !name.contains("..") else { return nil }
        return name
    }
}
