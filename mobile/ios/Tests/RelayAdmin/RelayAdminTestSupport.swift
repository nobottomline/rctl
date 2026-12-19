import Combine
import Foundation
import RctlClient
import XCTest
@testable import Rctl

/// The demo relay with failure injection, call recording and gates that hold
/// a call until the test releases it. Behaves like the demo relay otherwise.
@MainActor
final class ScriptedRelayAdminService: RelayAdminService {
    let relay = DemoRelayAdminService(latency: 0)
    private(set) var calls: [String] = []
    /// One-shot failures by operation name (`devices`, `approveDevice`, ...).
    var failures: [String: [Error]] = [:]
    private var gates: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var heldNames: Set<String> = []

    var currentControllerID: String? { relay.currentControllerID }

    func count(_ name: String) -> Int { calls.filter { $0 == name }.count }

    func fail(_ name: String, with error: Error, times: Int = 1) {
        failures[name, default: []].append(contentsOf: Array(repeating: error, count: times))
    }

    /// Calls to `name` wait until `release(name)`.
    func hold(_ name: String) { heldNames.insert(name) }

    func release(_ name: String) {
        heldNames.remove(name)
        gates.removeValue(forKey: name)?.forEach { $0.resume() }
    }

    func isWaiting(_ name: String) -> Bool { !(gates[name] ?? []).isEmpty }

    private func enter(_ name: String) async throws {
        calls.append(name)
        if heldNames.contains(name) {
            await withCheckedContinuation { gates[name, default: []].append($0) }
        }
        try Task.checkCancellation()
        if var queue = failures[name], !queue.isEmpty {
            let error = queue.removeFirst()
            failures[name] = queue
            throw error
        }
    }

    func status() async throws -> RelayAdminStatus { try await enter("status"); return try await relay.status() }
    func hostUpdates() async throws -> RelayAdminHostUpdates { try await enter("hostUpdates"); return try await relay.hostUpdates() }
    func checkHostUpdates() async throws -> RelayAdminHostUpdates { try await enter("checkHostUpdates"); return try await relay.checkHostUpdates() }
    func installHostUpdate(version: String) async throws -> RelayAdminHostUpdates { try await enter("installHostUpdate"); return try await relay.installHostUpdate(version: version) }
    func setHostUpdatePolicy(_ policy: RelayAdminHostUpdates.Policy) async throws -> RelayAdminHostUpdates { try await enter("setHostUpdatePolicy"); return try await relay.setHostUpdatePolicy(policy) }
    func browserSessions() async throws -> [RelayAdminBrowserSession] { try await enter("browserSessions"); return try await relay.browserSessions() }
    func revokeBrowserSession(id: String) async throws { try await enter("revokeBrowserSession"); try await relay.revokeBrowserSession(id: id) }
    func revokeAllBrowserSessions() async throws -> RelayAdminRevokeResult { try await enter("revokeAllBrowserSessions"); return try await relay.revokeAllBrowserSessions() }
    func audit(limit: Int, beforeID: Int64?) async throws -> [RelayAdminAuditEntry] { try await enter("audit"); return try await relay.audit(limit: limit, beforeID: beforeID) }
    func devices() async throws -> [RelayAdminDevice] { try await enter("devices"); return try await relay.devices() }
    func approveDevice(id: String) async throws { try await enter("approveDevice"); try await relay.approveDevice(id: id) }
    func revokeDevice(id: String) async throws { try await enter("revokeDevice"); try await relay.revokeDevice(id: id) }
    func deleteDevice(id: String) async throws { try await enter("deleteDevice"); try await relay.deleteDevice(id: id) }
    func updateDevice(id: String) async throws -> RelayAdminDeviceUpdateJob { try await enter("updateDevice"); return try await relay.updateDevice(id: id) }
    func deviceInfo(id: String) async throws -> RelayAdminDeviceInfo { try await enter("deviceInfo"); return try await relay.deviceInfo(id: id) }
    func deviceDiagnostics(id: String) async throws -> RelayAdminDiagnostics { try await enter("deviceDiagnostics"); return try await relay.deviceDiagnostics(id: id) }
    func deviceUpdateStatus(id: String) async throws -> RelayAdminDeviceUpdateStatus { try await enter("deviceUpdateStatus"); return try await relay.deviceUpdateStatus(id: id) }
    func deviceLocalAccess(id: String) async throws -> RelayAdminLocalAccess { try await enter("deviceLocalAccess"); return try await relay.deviceLocalAccess(id: id) }
    func setDeviceLocalAccess(id: String, enabled: Bool) async throws -> RelayAdminLocalAccess { try await enter("setDeviceLocalAccess"); return try await relay.setDeviceLocalAccess(id: id, enabled: enabled) }
    func respringDevice(id: String) async throws { try await enter("respringDevice"); try await relay.respringDevice(id: id) }
    func enrollments() async throws -> [RelayAdminEnrollment] { try await enter("enrollments"); return try await relay.enrollments() }
    func createEnrollment(_ request: RelayAdminEnrollmentRequest) async throws -> RelayAdminCreatedEnrollment { try await enter("createEnrollment"); return try await relay.createEnrollment(request) }
    func downloadDevicePackage(_ request: RelayAdminPackageRequest, to destination: URL) async throws -> RelayAdminDevicePackage { try await enter("downloadDevicePackage"); return try await relay.downloadDevicePackage(request, to: destination) }
    func revokeEnrollment(id: String) async throws { try await enter("revokeEnrollment"); try await relay.revokeEnrollment(id: id) }
    func deleteEnrollment(id: String) async throws { try await enter("deleteEnrollment"); try await relay.deleteEnrollment(id: id) }
    func clearEnrollmentHistory() async throws -> Int { try await enter("clearEnrollmentHistory"); return try await relay.clearEnrollmentHistory() }
    func controllers() async throws -> [RelayAdminController] { try await enter("controllers"); return try await relay.controllers() }
    func createControllerPairing(_ request: RelayAdminPairingRequest) async throws -> ControllerPairingPayload { try await enter("createControllerPairing"); return try await relay.createControllerPairing(request) }
    func revokeControllerPairing(id: String) async throws { try await enter("revokeControllerPairing"); try await relay.revokeControllerPairing(id: id) }
    func renameController(id: String, name: String) async throws -> String { try await enter("renameController"); return try await relay.renameController(id: id, name: name) }
    func updateControllerPermissions(id: String, scopes: [String], expectedRevision: Int64) async throws -> RelayAdminControllerPermissions {
        try await enter("updateControllerPermissions")
        lastPermissionScopes = scopes
        return try await relay.updateControllerPermissions(id: id, scopes: scopes, expectedRevision: expectedRevision)
    }
    @discardableResult
    func revokeController(id: String) async throws -> RelayAdminControllerRevocation {
        try await enter("revokeController")
        return try await relay.revokeController(id: id)
    }
    func deleteController(id: String) async throws { try await enter("deleteController"); try await relay.deleteController(id: id) }
    func clearControllerHistory() async throws -> Int { try await enter("clearControllerHistory"); return try await relay.clearControllerHistory() }
    func guestGrants() async throws -> [RelayAdminGuestGrant] { try await enter("guestGrants"); return try await relay.guestGrants() }
    func createGuestGrant(_ request: RelayAdminGuestRequest) async throws -> RelayAdminGuestInvitation { try await enter("createGuestGrant"); return try await relay.createGuestGrant(request) }
    func updateGuestPermissions(id: String, permissions: [String], expectedRevision: Int64) async throws -> RelayAdminGuestDisconnect { try await enter("updateGuestPermissions"); return try await relay.updateGuestPermissions(id: id, permissions: permissions, expectedRevision: expectedRevision) }
    func revokeGuestGrant(id: String) async throws -> RelayAdminGuestDisconnect { try await enter("revokeGuestGrant"); return try await relay.revokeGuestGrant(id: id) }
    func revokeAllGuestGrants() async throws -> RelayAdminGuestDisconnect { try await enter("revokeAllGuestGrants"); return try await relay.revokeAllGuestGrants() }
    func deleteGuestGrant(id: String) async throws { try await enter("deleteGuestGrant"); try await relay.deleteGuestGrant(id: id) }

    /// The raw scope set the last permission edit sent.
    private(set) var lastPermissionScopes: [String]?
}

/// A device-owner prompt that stays up until the test answers it, like the
/// system sheet. Cancelling the asking task answers `.cancelled`, as
/// LocalAuthentication does when its context is invalidated.
@MainActor
final class HeldDeviceOwnerAuthentication: DeviceOwnerAuthenticating {
    private(set) var reasons: [String] = []
    private(set) var cancellations = 0
    private var pending: CheckedContinuation<DeviceOwnerAuthenticationResult, Never>?

    var isPrompting: Bool { pending != nil }

    func authenticate(reason: String, requiringPasscode: Bool) async -> DeviceOwnerAuthenticationResult {
        reasons.append(reason)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { pending = $0 }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.pending != nil else { return }
                self.cancellations += 1
                self.answer(.cancelled)
            }
        }
    }

    func answer(_ result: DeviceOwnerAuthenticationResult) {
        pending?.resume(returning: result)
        pending = nil
    }
}

/// A `RelayAdminModel` over the scripted relay with test-controlled context
/// and scene activity.
@MainActor
final class RelayAdminModelHarness {
    let service = ScriptedRelayAdminService()
    let context = CurrentValueSubject<RelayAdminContext?, Never>(DemoRelayAdminService.context)
    let active = CurrentValueSubject<Bool, Never>(true)
    lazy var model = RelayAdminModel(service: service, context: context.eraseToAnyPublisher(), sceneActive: active.eraseToAnyPublisher())

    static let otherRelay = RelayAdminContext(relayID: "relay-demo-other", origin: "https://other.example.net",
                                              controllerID: "ctl_demo_other", controllerName: "Other phone")
}

extension XCTestCase {
    /// Waits for `condition` on the main actor without fixed sleeps.
    @MainActor
    func awaitCondition(_ description: String, timeout: TimeInterval = 3, _ condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = CoreTestDeadline(seconds: timeout)
        while !condition() {
            guard deadline.hasTimeRemaining else {
                XCTFail("Timed out waiting: \(description)")
                throw URLError(.timedOut)
            }
            try await Task.sleep(seconds: 0.005)
        }
    }
}
