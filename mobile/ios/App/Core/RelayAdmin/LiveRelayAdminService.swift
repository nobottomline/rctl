import Foundation
import RctlClient

/// Relay administration against the selected relay. Every call goes through
/// `ControllerAppModel.withRelayAdmin`, which owns access tokens, the single
/// 401 retry, the profile-revision guard and the `insufficient_scope` resync.
@MainActor
final class LiveRelayAdminService: RelayAdminService {
    private unowned let appModel: ControllerAppModel

    init(appModel: ControllerAppModel) {
        self.appModel = appModel
    }

    var currentControllerID: String? { appModel.profile?.controller.id }

    private func call<Value: Sendable>(_ operation: @escaping @Sendable (RelayAdminClient) async throws -> Value) async throws -> Value {
        try await appModel.withRelayAdmin(expectedRelay: RelayAdminActionScope.confirmedRelay.get(), operation)
    }

    // MARK: Relay

    func status() async throws -> RelayAdminStatus { try await call { try await $0.status() } }
    func hostUpdates() async throws -> RelayAdminHostUpdates { try await call { try await $0.hostUpdates() } }
    func checkHostUpdates() async throws -> RelayAdminHostUpdates { try await call { try await $0.checkHostUpdates() } }

    func installHostUpdate(version: String) async throws -> RelayAdminHostUpdates {
        try await call { try await $0.installHostUpdate(version: version) }
    }

    func setHostUpdatePolicy(_ policy: RelayAdminHostUpdates.Policy) async throws -> RelayAdminHostUpdates {
        try await call { try await $0.setHostUpdatePolicy(policy) }
    }

    // MARK: Browser sessions

    func browserSessions() async throws -> [RelayAdminBrowserSession] { try await call { try await $0.browserSessions() } }
    func revokeBrowserSession(id: String) async throws { try await call { try await $0.revokeBrowserSession(id: id) } }
    func revokeAllBrowserSessions() async throws -> RelayAdminRevokeResult { try await call { try await $0.revokeAllBrowserSessions() } }

    // MARK: Activity

    func audit(limit: Int, beforeID: Int64?) async throws -> [RelayAdminAuditEntry] {
        try await call { try await $0.audit(limit: limit, beforeID: beforeID) }
    }

    // MARK: Devices

    func devices() async throws -> [RelayAdminDevice] { try await call { try await $0.devices() } }
    func approveDevice(id: String) async throws { try await call { try await $0.approveDevice(id: id) } }
    func revokeDevice(id: String) async throws { try await call { try await $0.revokeDevice(id: id) } }
    func deleteDevice(id: String) async throws { try await call { try await $0.deleteDevice(id: id) } }
    func updateDevice(id: String) async throws -> RelayAdminDeviceUpdateJob { try await call { try await $0.updateDevice(id: id) } }
    func deviceInfo(id: String) async throws -> RelayAdminDeviceInfo { try await call { try await $0.deviceInfo(id: id) } }
    func deviceDiagnostics(id: String) async throws -> RelayAdminDiagnostics { try await call { try await $0.deviceDiagnostics(id: id) } }
    func deviceUpdateStatus(id: String) async throws -> RelayAdminDeviceUpdateStatus { try await call { try await $0.deviceUpdateStatus(id: id) } }
    func deviceLocalAccess(id: String) async throws -> RelayAdminLocalAccess { try await call { try await $0.deviceLocalAccess(id: id) } }

    func setDeviceLocalAccess(id: String, enabled: Bool) async throws -> RelayAdminLocalAccess {
        try await call { try await $0.setDeviceLocalAccess(id: id, enabled: enabled) }
    }

    func respringDevice(id: String) async throws { try await call { try await $0.respringDevice(id: id) } }

    // MARK: Enrollment

    func enrollments() async throws -> [RelayAdminEnrollment] { try await call { try await $0.enrollments() } }

    func createEnrollment(_ request: RelayAdminEnrollmentRequest) async throws -> RelayAdminCreatedEnrollment {
        try await call { try await $0.createEnrollment(label: request.label, ttlSeconds: request.ttlSeconds) }
    }

    func downloadDevicePackage(_ request: RelayAdminPackageRequest, to destination: URL) async throws -> RelayAdminDevicePackage {
        try await call {
            try await $0.downloadDevicePackage(deviceName: request.deviceName, architecture: request.architecture,
                                               label: request.deviceName, ttlSeconds: request.ttlSeconds, to: destination)
        }
    }

    func revokeEnrollment(id: String) async throws { try await call { try await $0.revokeEnrollment(id: id) } }
    func deleteEnrollment(id: String) async throws { try await call { try await $0.deleteEnrollment(id: id) } }
    func clearEnrollmentHistory() async throws -> Int { try await call { try await $0.clearEnrollmentHistory().deleted } }

    // MARK: Controllers

    func controllers() async throws -> [RelayAdminController] { try await call { try await $0.controllers() } }

    func createControllerPairing(_ request: RelayAdminPairingRequest) async throws -> ControllerPairingPayload {
        try await call { try await $0.createControllerPairing(name: request.name, scopes: request.scopes, ttlSeconds: request.ttlSeconds) }
    }

    func revokeControllerPairing(id: String) async throws { try await call { try await $0.revokeControllerPairing(id: id) } }

    func renameController(id: String, name: String) async throws -> String {
        try await call { try await $0.renameController(id: id, name: name).name }
    }

    func updateControllerPermissions(id: String, scopes: [String], expectedRevision: Int64) async throws -> RelayAdminControllerPermissions {
        try await call { try await $0.updateControllerPermissions(id: id, scopes: scopes, expectedRevision: expectedRevision) }
    }

    @discardableResult
    func revokeController(id: String) async throws -> RelayAdminControllerRevocation {
        try await call { try await $0.revokeController(id: id) }
    }
    func deleteController(id: String) async throws { try await call { try await $0.deleteController(id: id) } }
    func clearControllerHistory() async throws -> Int { try await call { try await $0.clearControllerHistory().deleted } }

    // MARK: Guest access

    func guestGrants() async throws -> [RelayAdminGuestGrant] { try await call { try await $0.guestGrants() } }

    func createGuestGrant(_ request: RelayAdminGuestRequest) async throws -> RelayAdminGuestInvitation {
        try await call {
            try await $0.createGuestGrant(deviceID: request.deviceID, label: request.label, permissions: request.permissions,
                                          ttlSeconds: request.ttlSeconds, allowDirect: request.allowDirect)
        }
    }

    func updateGuestPermissions(id: String, permissions: [String], expectedRevision: Int64) async throws -> RelayAdminGuestDisconnect {
        try await call { try await $0.updateGuestPermissions(id: id, permissions: permissions, expectedRevision: expectedRevision) }
    }

    func revokeGuestGrant(id: String) async throws -> RelayAdminGuestDisconnect { try await call { try await $0.revokeGuestGrant(id: id) } }
    func revokeAllGuestGrants() async throws -> RelayAdminGuestDisconnect { try await call { try await $0.revokeAllGuestGrants() } }
    func deleteGuestGrant(id: String) async throws { try await call { try await $0.deleteGuestGrant(id: id) } }
}
