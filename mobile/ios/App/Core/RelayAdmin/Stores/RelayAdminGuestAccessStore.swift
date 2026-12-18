import Foundation
import RctlClient
import RctlProtocol

/// Temporary browser access for guests: one-time links to one device.
@MainActor
final class RelayAdminGuestAccessStore: RelayAdminStore<[RelayAdminGuestGrant]> {
    init(service: RelayAdminService) {
        super.init(section: .guests, service: service)
    }

    override func load(using service: RelayAdminService) async throws -> [RelayAdminGuestGrant] {
        try await service.guestGrants().sorted { $0.createdAt > $1.createdAt }
    }

    /// Invited or active grants.
    var live: [RelayAdminGuestGrant] { (value ?? []).filter(\.status.isLive) }
    var ended: [RelayAdminGuestGrant] { (value ?? []).filter { !$0.status.isLive } }
    var connectionCount: Int { live.reduce(0) { $0 + $1.connections } }

    /// Devices a new link can target, from the devices store (load it first).
    var eligibleDevices: [RelayAdminDevice] {
        (coordinator?.devices.value ?? []).filter(RelayAdminDeviceRules.supportsGuests)
    }

    /// Whether `permissions` work on `device`, explained before the relay
    /// would refuse with `device_guest_operations_not_supported`.
    static func supports(_ permissions: [String], on device: RelayAdminDevice) -> Bool {
        !GuestPermissionCatalog.requiresOperations(permissions) || device.supports(RelayAdminDevice.guestOperationsFeature)
    }

    // MARK: Mutations

    /// Returns the invitation once; never store or log its URL.
    func create(_ request: RelayAdminGuestRequest) async throws -> RelayAdminGuestInvitation {
        var request = request
        let label = request.label.trimmingCharacters(in: .whitespacesAndNewlines)
        request.label = String((label.isEmpty ? RelayAdminChoices.defaultGuestLabel : label).prefix(RelayAdminChoices.maximumNameLength))
        guard !request.permissions.isEmpty else { throw RelayAdminFailure(message: "Select at least one permission to continue.") }
        let prepared = request
        return try await mutate("create") { try await $0.createGuestGrant(prepared) }
    }

    /// Closes every connection of the grant; the guest reconnects with the new set.
    func updatePermissions(of grant: RelayAdminGuestGrant, to permissions: [String]) async throws -> RelayAdminGuestDisconnect {
        guard !permissions.isEmpty else { throw RelayAdminFailure(message: "Select at least one permission to continue.") }
        return try await mutate("permissions:\(grant.id)") {
            try await $0.updateGuestPermissions(id: grant.id, permissions: permissions, expectedRevision: grant.authorizationRevision)
        }
    }

    func revoke(id: String) async throws -> RelayAdminGuestDisconnect {
        try await mutate("revoke:\(id)") { try await $0.revokeGuestGrant(id: id) }
    }

    func revokeAll() async throws -> RelayAdminGuestDisconnect {
        try await mutate("revoke-all") { try await $0.revokeAllGuestGrants() }
    }

    func delete(id: String) async throws {
        try await mutate("delete:\(id)") { try await $0.deleteGuestGrant(id: id) }
    }
}
