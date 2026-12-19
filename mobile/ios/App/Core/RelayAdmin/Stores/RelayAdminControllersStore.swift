import Foundation
import RctlClient

/// Native controllers paired with the relay, including this phone.
@MainActor
final class RelayAdminControllersStore: RelayAdminStore<[RelayAdminController]> {
    init(service: RelayAdminService) {
        super.init(section: .controllers, service: service)
    }

    override func load(using service: RelayAdminService) async throws -> [RelayAdminController] {
        try await service.controllers()
    }

    var authorized: [RelayAdminController] { (value ?? []).filter(\.isActive) }
    var revoked: [RelayAdminController] { (value ?? []).filter { !$0.isActive } }

    func controller(id: String) -> RelayAdminController? {
        value?.first { $0.id == id }
    }

    /// This phone's own row. Revoking it should use the self-revoke flow
    /// (`ControllerAppModel.deleteRelay()`), which also removes the profile.
    func isCurrentController(_ id: String) -> Bool {
        service.currentControllerID == id
    }

    // MARK: Mutations

    /// A one-time pairing code with device scopes. Close it with
    /// `closePairing(id:)` when its screen closes unclaimed.
    func createPairing(name: String, scopes: [ControllerScope], ttlSeconds: Int) async throws -> ControllerPairingPayload {
        let deviceScopes = ControllerScope.deviceScopes.filter(scopes.contains)
        guard !deviceScopes.isEmpty else {
            throw RelayAdminFailure(message: "Select at least one permission.")
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let request = RelayAdminPairingRequest(
            name: RelayAdminChoices.clampedName(trimmed.isEmpty ? RelayAdminChoices.defaultPairingName : trimmed),
            scopes: deviceScopes, ttlSeconds: ttlSeconds)
        return try await mutate("pairing") { try await $0.createControllerPairing(request) }
    }

    /// Revokes an unclaimed pairing code. A code that was already claimed or
    /// expired (404) counts as closed.
    func closePairing(id: String) async throws {
        do {
            try await mutate("close-pairing:\(id)") { try await $0.revokeControllerPairing(id: id) }
        } catch let failure as RelayAdminFailure where failure.status == 404 {
            return
        }
    }

    func rename(id: String, to name: String) async throws -> String {
        let trimmed = RelayAdminChoices.clampedName(name.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !trimmed.isEmpty else { throw RelayAdminFailure(message: "Enter a name for the controller.") }
        return try await mutate("rename:\(id)") { try await $0.renameController(id: id, name: trimmed) }
    }

    /// Replaces the controller's device scopes. The relay expects the complete
    /// set and only the browser may change `relay.admin`, so this keeps the
    /// target's `relay.admin` membership exactly as loaded, whatever `deviceScopes`
    /// contains, and passes back scopes this app does not recognize unchanged.
    /// Fails with a conflict when the controller changed since it was loaded
    /// (`isConflict`), so the screen can offer Reload.
    func updatePermissions(of controller: RelayAdminController, deviceScopes: [ControllerScope]) async throws -> RelayAdminControllerPermissions {
        guard controller.isActive else {
            throw RelayAdminFailure(message: "This controller is no longer authorized.", status: 409, code: "controller_revoked")
        }
        guard let revision = controller.authorizationRevision else {
            throw RelayAdminFailure(message: "This relay cannot edit permissions safely. Update the relay first.")
        }
        let scopes = Self.permissionSet(for: controller, deviceScopes: deviceScopes)
        guard scopes.contains(where: \.isDeviceScope) else {
            throw RelayAdminFailure(message: "Select at least one permission. Use Revoke access to remove all access.")
        }
        let complete = Self.wireScopes(for: controller, deviceScopes: deviceScopes)
        return try await mutate("permissions:\(controller.id)") {
            try await $0.updateControllerPermissions(id: controller.id, scopes: complete, expectedRevision: revision)
        }
    }

    /// Device scopes in display order, plus `relay.admin` when the controller has it.
    static func permissionSet(for controller: RelayAdminController, deviceScopes: [ControllerScope]) -> [ControllerScope] {
        let selected = ControllerScope.deviceScopes.filter(deviceScopes.contains)
        return controller.hasRelayAdmin ? selected + [.relayAdmin] : selected
    }

    /// What goes on the wire: `permissionSet` plus the target's unrecognized
    /// scopes, which a newer relay granted and this app must not strip.
    static func wireScopes(for controller: RelayAdminController, deviceScopes: [ControllerScope]) -> [String] {
        let known = permissionSet(for: controller, deviceScopes: deviceScopes).map(\.rawValue)
        return known + controller.unrecognizedScopes.filter { !known.contains($0) }
    }

    @discardableResult
    func revoke(id: String) async throws -> RelayAdminControllerRevocation {
        try await mutate("revoke:\(id)") { try await $0.revokeController(id: id) }
    }

    func delete(id: String) async throws {
        try await mutate("delete:\(id)") { try await $0.deleteController(id: id) }
    }

    /// Removes revoked controllers from the list. Returns how many.
    func clearHistory() async throws -> Int {
        try await mutate("clear-history") { try await $0.clearControllerHistory() }
    }
}
