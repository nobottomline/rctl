#if DEBUG
import Foundation
import RctlClient

/// An in-memory relay for `--rctl-demo`, UI tests and screenshots. Reads and
/// mutations behave like the real relay (state transitions, audit events,
/// the documented error codes) after a short artificial latency. Every name,
/// address and identifier is invented; nothing touches the network or storage.
@MainActor
final class DemoRelayAdminService: RelayAdminService {
    static let host = "relay.example.net"
    static let context = RelayAdminContext(relayID: "relay-demo-primary", origin: "https://\(host)",
                                           controllerID: "ctl_demo_this", controllerName: "Demo iPhone")

    /// Seconds each call waits, so loading states are visible. Tests use 0.
    var latency: TimeInterval
    private let now: () -> Date
    private var devices: [RelayAdminDevice] = []
    private var enrollments: [RelayAdminEnrollment] = []
    private var controllerList: [RelayAdminController] = []
    private var grants: [RelayAdminGuestGrant] = []
    private var sessions: [RelayAdminBrowserSession] = []
    private var audit: [RelayAdminAuditEntry] = []
    private var host = RelayAdminHostUpdates(installed: "1.4.0")
    private var hostJob: (target: String, startedAt: Date)?
    private var hostCheckStartedAt: Date?
    private var deviceJobs: [String: (jobID: String, from: String, to: String, startedAt: Date)] = [:]
    private var localAccess: [String: (enabled: Bool, changedAt: Date)] = [:]
    /// Open pairing codes and what they grant, until claimed or closed.
    private var pairings: [String: RelayAdminPairingRequest] = [:]
    private var nextAuditID: Int64 = 0
    private var serial = 0
    private let startedAt: Date

    init(latency: TimeInterval = 0.25, now: @escaping () -> Date = Date.init) {
        self.latency = latency
        self.now = now
        // 3 days 4 hours 17 minutes. A plain literal: older compilers time out
        // inferring a sum of products here.
        let uptime: TimeInterval = 274_620
        startedAt = now().addingTimeInterval(-uptime)
        seed()
    }

    var currentControllerID: String? { Self.context.controllerID }

    // MARK: - Relay

    func status() async throws -> RelayAdminStatus {
        try await pause()
        settle()
        var status = RelayAdminStatus(version: host.installed)
        status.goVersion = "go1.27.4"
        status.startedAt = seconds(startedAt)
        status.uptimeSeconds = Int64(now().timeIntervalSince(startedAt))
        status.devicesTotal = devices.count
        status.devicesOnline = devices.filter(\.online).count
        status.devicesPending = devices.filter { $0.status == .pending }.count
        status.sessions = sessions.count
        status.protocolMajor = 1
        status.protocolMinor = 6
        status.features = ["admin.audit", "controller.native_signaling", "controller.relay_admin_v1", "package.personalization"]
        status.updateConfigured = true
        status.updateTargetVersion = Self.deviceTarget
        status.rootlessUpdateConfigured = true
        status.rootlessUpdateTargetVersion = Self.deviceTarget
        status.devicePackageAvailable = true
        status.devicePackages = [.init(architecture: .rootful, version: Self.deviceTarget), .init(architecture: .rootless, version: Self.deviceTarget)]
        status.devicePackageVersion = Self.deviceTarget
        status.historyRetentionSeconds = 30 * 86_400
        status.memoryAllocatedBytes = 21_600_000
        status.memorySystemBytes = 48_200_000
        status.goroutines = 37
        return status
    }

    func hostUpdates() async throws -> RelayAdminHostUpdates {
        try await pause()
        settle()
        return host
    }

    func checkHostUpdates() async throws -> RelayAdminHostUpdates {
        try await pause()
        settle()
        guard !host.phase.isBusy else { return host }
        hostCheckStartedAt = now()
        host.phase = .checking
        record("admin_host_update_request", detail: ["action": "check"])
        return host
    }

    func installHostUpdate(version: String) async throws -> RelayAdminHostUpdates {
        try await pause()
        settle()
        guard host.available, host.latest == version, !host.phase.isBusy else { throw http(409, "invalid_request") }
        hostJob = (version, now())
        host.phase = .downloading
        host.target = version
        host.job = RelayAdminHostUpdates.Job(target: version, phase: .downloading)
        host.job?.startedAt = seconds(now())
        record("admin_host_update_request", detail: ["action": "install", "version": version])
        return host
    }

    func setHostUpdatePolicy(_ policy: RelayAdminHostUpdates.Policy) async throws -> RelayAdminHostUpdates {
        try await pause()
        host.policy = policy
        record("admin_host_update_request", detail: ["action": "policy", "automatic": policy.automatic ? "true" : "false"])
        return host
    }

    // MARK: - Browser sessions

    func browserSessions() async throws -> [RelayAdminBrowserSession] {
        try await pause()
        return sessions
    }

    func revokeBrowserSession(id: String) async throws {
        try await pause()
        guard let session = sessions.first(where: { $0.id == id }) else { throw http(404, "not_found") }
        guard !isRecent(session) else { throw http(409, "session_recently_authenticated") }
        sessions.removeAll { $0.id == id }
        record("admin_session_revoked", detail: ["session_id": id])
    }

    func revokeAllBrowserSessions() async throws -> RelayAdminRevokeResult {
        try await pause()
        let older = sessions.filter { !isRecent($0) }
        sessions.removeAll { !isRecent($0) }
        record("admin_all_sessions_revoked", detail: ["revoked": String(older.count)])
        return RelayAdminRevokeResult(revoked: older.count)
    }

    private func isRecent(_ session: RelayAdminBrowserSession) -> Bool {
        now().timeIntervalSince1970 - Double(session.createdAt) < RelayAdminSessionsStore.recentSignInWindow
    }

    // MARK: - Activity

    func audit(limit: Int, beforeID: Int64?) async throws -> [RelayAdminAuditEntry] {
        try await pause()
        let rows = beforeID.map { before in audit.filter { $0.id < before } } ?? audit
        return Array(rows.prefix(min(500, max(1, limit))))
    }

    // MARK: - Devices

    func devices() async throws -> [RelayAdminDevice] {
        try await pause()
        settle()
        return devices
    }

    func approveDevice(id: String) async throws {
        try await pause()
        let index = try deviceIndex(id)
        guard devices[index].status == .pending else { throw http(409, "invalid_request") }
        devices[index].status = .approved
        devices[index].approvedAt = seconds(now())
        devices[index].updatedAt = seconds(now())
        record("admin_device_approved", detail: ["device_id": id])
    }

    func revokeDevice(id: String) async throws {
        try await pause()
        let index = try deviceIndex(id)
        devices[index].status = .revoked
        devices[index].online = false
        devices[index].revokedAt = seconds(now())
        devices[index].updatedAt = seconds(now())
        for grant in grants.indices where grants[grant].deviceID == id && grants[grant].status.isLive {
            grants[grant].status = .revoked
            grants[grant].connections = 0
        }
        record("admin_device_revoked", detail: ["device_id": id])
    }

    func deleteDevice(id: String) async throws {
        try await pause()
        _ = try deviceIndex(id)
        devices.removeAll { $0.id == id }
        grants.removeAll { $0.deviceID == id }
        record("admin_device_deleted", detail: ["device_id": id])
    }

    func updateDevice(id: String) async throws -> RelayAdminDeviceUpdateJob {
        try await pause()
        let device = try reachableDevice(id)
        guard device.supports(RelayAdminDevice.transactionalUpdateFeature) else { throw http(409, "device_updater_not_supported") }
        let current = device.packageVersion ?? device.daemonVersion ?? ""
        guard current != Self.deviceTarget else { throw http(409, "device_already_current") }
        let job = "job_demo_\(nextSerial())"
        deviceJobs[id] = (job, current, Self.deviceTarget, now())
        record("admin_device_update_started", detail: ["device_id": id, "target": Self.deviceTarget])
        return RelayAdminDeviceUpdateJob(accepted: true, jobID: job)
    }

    func deviceInfo(id: String) async throws -> RelayAdminDeviceInfo {
        try await pause()
        let device = try reachableDevice(id)
        var info = RelayAdminDeviceInfo()
        info.name = device.name
        info.model = device.name.contains("mini") ? "iPad mini (6th generation)" : device.name.contains("Pro") ? "iPad Pro 11-inch (3rd generation)" : "iPad (9th generation)"
        info.modelID = device.name.contains("mini") ? "iPad14,1" : device.name.contains("Pro") ? "iPad13,4" : "iPad12,1"
        info.iOSVersion = device.supports(RelayAdminDevice.rootlessUpdateFeature) ? "16.5" : "14.4"
        info.build = device.supports(RelayAdminDevice.rootlessUpdateFeature) ? "20F66" : "18D52"
        info.battery = "\(60 + device.id.utf8.reduce(0) { $0 + Int($1) } % 39)%"
        info.batteryState = "unplugged"
        info.brightness = 0.62
        info.cpu = "6 cores"
        info.memory = "4.0 GB"
        info.storage = "41.2 GB free of 64 GB"
        info.uptime = "2d 7h"
        info.udid = "00008101-DEMO\(device.id.count)A1B2C3D4"
        info.serial = "DEMO\(device.id.count)X7Y8Z9"
        return info
    }

    func deviceDiagnostics(id: String) async throws -> RelayAdminDiagnostics {
        try await pause()
        _ = try reachableDevice(id)
        return RelayAdminDiagnostics(categories: [
            .init(title: "Network", fields: [.init(label: "Wi-Fi", value: "Connected"), .init(label: "Relay link", value: "Healthy")]),
            .init(title: "Capture", fields: [.init(label: "Encoder", value: "H.264 hardware"), .init(label: "Frame rate", value: "60 fps")]),
            .init(title: "Daemon", fields: [.init(label: "Uptime", value: "2d 7h"), .init(label: "Restarts", value: "0")]),
        ])
    }

    func deviceUpdateStatus(id: String) async throws -> RelayAdminDeviceUpdateStatus {
        try await pause()
        _ = try reachableDevice(id)
        settle()
        guard let job = deviceJobs[id] else { return RelayAdminDeviceUpdateStatus(phase: "idle") }
        let elapsed = now().timeIntervalSince(job.startedAt)
        var status = RelayAdminDeviceUpdateStatus(phase: elapsed < 3 ? "downloading" : elapsed < 6 ? "installing" : "succeeded")
        status.jobID = job.jobID
        status.fromVersion = job.from
        status.toVersion = job.to
        status.terminal = elapsed >= 6
        status.updatedAt = seconds(now())
        status.message = elapsed >= 6 ? "Updated and verified" : nil
        return status
    }

    func deviceLocalAccess(id: String) async throws -> RelayAdminLocalAccess {
        try await pause()
        _ = try reachableDevice(id)
        return currentLocalAccess(id)
    }

    func setDeviceLocalAccess(id: String, enabled: Bool) async throws -> RelayAdminLocalAccess {
        try await pause()
        let device = try reachableDevice(id)
        guard device.supports(RelayAdminDevice.localAccessPolicyFeature) else { throw http(409, "device_local_access_not_supported") }
        localAccess[id] = (enabled, now())
        record("admin_device_local_access_changed", detail: ["device_id": id, "mode": enabled ? "lan" : "relay-only"])
        return currentLocalAccess(id)
    }

    func respringDevice(id: String) async throws {
        try await pause()
        _ = try reachableDevice(id)
        record("admin_device_respring_requested", detail: ["device_id": id])
    }

    private func currentLocalAccess(_ id: String) -> RelayAdminLocalAccess {
        let state = localAccess[id] ?? (true, .distantPast)
        var access = RelayAdminLocalAccess(enabled: state.enabled)
        access.listen = state.enabled ? "0.0.0.0:8080" : "127.0.0.1:8080"
        access.restarting = now().timeIntervalSince(state.changedAt) < 4
        return access
    }

    // MARK: - Enrollment

    func enrollments() async throws -> [RelayAdminEnrollment] {
        try await pause()
        settle()
        return enrollments
    }

    func createEnrollment(_ request: RelayAdminEnrollmentRequest) async throws -> RelayAdminCreatedEnrollment {
        try await pause()
        let id = "enr_demo\(nextSerial())"
        let expiry = request.ttlSeconds < 0 ? Date(timeIntervalSince1970: 4_102_444_800) : now().addingTimeInterval(TimeInterval(request.ttlSeconds))
        var row = RelayAdminEnrollment(id: id, status: .active)
        row.label = request.label ?? ""
        row.createdAt = seconds(now())
        row.expiresAt = seconds(expiry)
        enrollments.insert(row, at: 0)
        record("admin_enrollment_created", detail: ["enrollment_id": id])
        return RelayAdminCreatedEnrollment(token: "\(id).demo-token-not-a-secret", relayURL: "wss://\(Self.host)/ws", expiresAt: expiry)
    }

    func downloadDevicePackage(_ request: RelayAdminPackageRequest, to destination: URL) async throws -> RelayAdminDevicePackage {
        try await pause()
        try await pause()
        let architecture = request.architecture ?? .rootful
        // An `ar` header and padding: shaped like a package, installs nothing.
        var data = Data("!<arch>\ndebian-binary   0           0     0     100644  4         `\n2.0\n".utf8)
        data.append(Data(repeating: 0x2E, count: 48 * 1024))
        try data.write(to: destination, options: [.atomic])
        let id = "enr_demo\(nextSerial())"
        let expiry = request.ttlSeconds < 0 ? Date(timeIntervalSince1970: 4_102_444_800) : now().addingTimeInterval(TimeInterval(request.ttlSeconds))
        var row = RelayAdminEnrollment(id: id, status: .active)
        row.label = request.deviceName
        row.createdAt = seconds(now())
        row.expiresAt = seconds(expiry)
        enrollments.insert(row, at: 0)
        record("admin_device_package_created", detail: ["architecture": architecture.rawValue, "enrollment_id": id])
        return RelayAdminDevicePackage(fileURL: destination, filename: "rctl_\(Self.deviceTarget)+relay_\(architecture.rawValue).deb",
                                       byteCount: Int64(data.count))
    }

    func revokeEnrollment(id: String) async throws {
        try await pause()
        guard let index = enrollments.firstIndex(where: { $0.id == id }) else { throw http(404, "not_found") }
        enrollments[index].status = .revoked
        enrollments[index].revokedAt = seconds(now())
        record("admin_enrollment_revoked", detail: ["enrollment_id": id])
    }

    func deleteEnrollment(id: String) async throws {
        try await pause()
        guard let row = enrollments.first(where: { $0.id == id }) else { throw http(404, "not_found") }
        guard !row.isActive else { throw http(409, "enrollment_active") }
        enrollments.removeAll { $0.id == id }
        record("admin_enrollment_deleted", detail: ["enrollment_id": id])
    }

    func clearEnrollmentHistory() async throws -> Int {
        try await pause()
        let removed = enrollments.filter { !$0.isActive }.count
        enrollments.removeAll { !$0.isActive }
        record("admin_enrollment_history_cleared", detail: ["deleted": String(removed)])
        return removed
    }

    // MARK: - Controllers

    func controllers() async throws -> [RelayAdminController] {
        try await pause()
        return controllerList
    }

    func createControllerPairing(_ request: RelayAdminPairingRequest) async throws -> ControllerPairingPayload {
        try await pause()
        guard !request.scopes.contains(.relayAdmin) else { throw http(403, "relay_admin_requires_browser") }
        let id = "pair_demo\(nextSerial())abcdefghijklmnop"
        pairings[id] = request
        record("controller_pairing_created", detail: ["pairing_id": id, "name": request.name])
        // `--rctl-demo-pairing=claim` lets screenshots and UI tests see a
        // code being claimed by another phone a few seconds later.
        if DebugLaunch.argument("rctl-demo-pairing") == "claim" {
            Task { @MainActor [weak self] in
                try? await Task.sleep(seconds: 4)
                self?.claimPairing(id: id, name: "Studio iPad", idiom: "pad")
            }
        }
        let payload = """
        {"v":1,"origin":"https://\(Self.host)","pairing_id":"\(id)","secret":"demo-pairing-secret-not-usable-0123456789",\
        "expires_at":\(seconds(now()) + Int64(request.ttlSeconds)),"protocol_major":1,"relay_id":"demo-relay-identity-0123456789abcdefghij"}
        """
        return try JSONDecoder().decode(ControllerPairingPayload.self, from: Data(payload.utf8))
    }

    func revokeControllerPairing(id: String) async throws {
        try await pause()
        guard pairings.removeValue(forKey: id) != nil else { throw http(404, "not_found") }
        record("controller_pairing_revoked", detail: ["pairing_id": id])
    }

    /// Another phone claims an open code: it becomes an authorized controller
    /// with the code's device scopes, and the code stops working.
    @discardableResult
    func claimPairing(id: String, name: String, idiom: String = "phone") -> RelayAdminController? {
        guard let request = pairings.removeValue(forKey: id) else { return nil }
        let current = now()
        var controller = RelayAdminController(id: "ctl_demo_paired\(nextSerial())", name: name, status: .active)
        controller.platform = "ios"
        controller.scopes = request.scopes
        controller.authorizationRevision = 1
        controller.createdAt = seconds(current)
        controller.lastSeenAt = seconds(current)
        controller.presence = .online
        controller.heartbeatAt = seconds(current)
        controller.keyFingerprint = "p7Rt2demoFingerprintNotReal1111111111111XyZ"
        controller.pairedIP = "198.51.100.77"
        controller.lastIP = "198.51.100.77"
        var client = RelayAdminControllerClient()
        client.idiom = idiom
        client.model = idiom == "pad" ? "iPad13,18" : "iPhone15,4"
        client.modelName = idiom == "pad" ? "iPad (10th generation)" : "iPhone 15"
        client.systemName = idiom == "pad" ? "iPadOS" : "iOS"
        client.systemVersion = "18.1"
        controller.client = client
        controller.clientUpdatedAt = seconds(current)
        controllerList.append(controller)
        nextAuditID += 1
        var entry = RelayAdminAuditEntry(id: nextAuditID, event: "controller_paired")
        entry.timestamp = seconds(current)
        entry.ip = "198.51.100.77"
        entry.method = "POST"
        if let data = try? JSONSerialization.data(withJSONObject: ["pairing_id": id, "controller_id": controller.id, "controller_name": name],
                                                  options: [.sortedKeys]) {
            entry.detail = String(decoding: data, as: UTF8.self)
        }
        audit.insert(entry, at: 0)
        return controller
    }

    func renameController(id: String, name: String) async throws -> String {
        try await pause()
        let index = try controllerIndex(id)
        controllerList[index].name = name
        record("controller_renamed", detail: ["controller_id": id, "controller_name": name])
        return name
    }

    func updateControllerPermissions(id: String, scopes: [String], expectedRevision: Int64) async throws -> RelayAdminControllerPermissions {
        try await pause()
        let index = try controllerIndex(id)
        var controller = controllerList[index]
        guard controller.isActive else { throw http(409, "controller_revoked") }
        guard controller.authorizationRevision == expectedRevision else { throw http(409, "controller_permissions_changed") }
        let known = scopes.compactMap(ControllerScope.init(rawValue:))
        guard known.contains(.relayAdmin) == controller.hasRelayAdmin else { throw http(403, "relay_admin_requires_browser") }
        let changed = Set(scopes) != Set(controller.scopes.map(\.rawValue) + controller.unrecognizedScopes)
        if changed {
            controller.scopes = ControllerScope.deviceScopes.filter(known.contains) + (known.contains(.relayAdmin) ? [.relayAdmin] : [])
            controller.unrecognizedScopes = scopes.filter { ControllerScope(rawValue: $0) == nil }
            controller.authorizationRevision = expectedRevision + 1
            controller.openSessions = 0
            controllerList[index] = controller
            record("controller_permissions_changed", detail: ["controller_id": id, "scopes": String(scopes.count)])
        }
        var result = RelayAdminControllerPermissions(scopes: controller.scopes, authorizationRevision: controller.authorizationRevision ?? expectedRevision,
                                                     changed: changed, disconnectConfirmed: true)
        result.unrecognizedScopes = controller.unrecognizedScopes
        return result
    }

    @discardableResult
    func revokeController(id: String) async throws -> RelayAdminControllerRevocation {
        try await pause()
        let index = try controllerIndex(id)
        controllerList[index].status = .revoked
        controllerList[index].revokedAt = seconds(now())
        controllerList[index].presence = nil
        controllerList[index].openSessions = 0
        record("controller_revoked", detail: ["controller_id": id, "controller_name": controllerList[index].name])
        return RelayAdminControllerRevocation(disconnectConfirmed: true)
    }

    func deleteController(id: String) async throws {
        try await pause()
        let index = try controllerIndex(id)
        guard !controllerList[index].isActive else { throw http(409, "controller_active") }
        controllerList.remove(at: index)
        record("controller_deleted", detail: ["controller_id": id])
    }

    func clearControllerHistory() async throws -> Int {
        try await pause()
        let removed = controllerList.filter { !$0.isActive }.count
        controllerList.removeAll { !$0.isActive }
        record("controller_history_cleared", detail: ["deleted": String(removed)])
        return removed
    }

    // MARK: - Guest access

    func guestGrants() async throws -> [RelayAdminGuestGrant] {
        try await pause()
        settle()
        return grants
    }

    func createGuestGrant(_ request: RelayAdminGuestRequest) async throws -> RelayAdminGuestInvitation {
        try await pause()
        let device = try reachableDevice(request.deviceID)
        guard RelayAdminDeviceRules.supportsGuests(device) else { throw http(409, "device_guest_access_not_supported") }
        guard RelayAdminGuestAccessStore.supports(request.permissions, on: device) else { throw http(409, "device_guest_operations_not_supported") }
        let id = "gst_demo\(nextSerial())"
        var grant = RelayAdminGuestGrant(id: id, status: .invited)
        grant.deviceID = device.id
        grant.deviceName = device.name
        grant.label = request.label
        grant.permissions = request.permissions
        grant.authorizationRevision = 1
        grant.createdAt = seconds(now())
        grant.expiresAt = seconds(now()) + Int64(request.ttlSeconds)
        // The relay closes the claim window after 15 minutes or at expiry, whichever is first.
        grant.claimDeadline = min(grant.expiresAt, seconds(now()) + 900)
        grant.allowDirect = request.allowDirect
        grants.insert(grant, at: 0)
        record("guest_grant_created", detail: ["grant_id": id, "device_id": device.id, "label": request.label])
        return RelayAdminGuestInvitation(id: id, invitationURL: "https://\(Self.host)/share/\(id)#demo-link-not-usable",
                                         expiresAt: grant.expiresAt, claimDeadline: grant.claimDeadline)
    }

    func updateGuestPermissions(id: String, permissions: [String], expectedRevision: Int64) async throws -> RelayAdminGuestDisconnect {
        try await pause()
        let index = try grantIndex(id)
        // The relay answers a revoked or expired grant like a stale revision.
        guard grants[index].status.isLive else { throw http(409, "guest_permissions_changed") }
        guard grants[index].authorizationRevision == expectedRevision else { throw http(409, "guest_permissions_changed") }
        let changed = Set(permissions) != Set(grants[index].permissions)
        if changed {
            grants[index].permissions = permissions
            grants[index].authorizationRevision += 1
            grants[index].connections = 0
            record("guest_permissions_changed", detail: ["grant_id": id])
        }
        return RelayAdminGuestDisconnect(disconnectConfirmed: true, changed: changed, authorizationRevision: grants[index].authorizationRevision)
    }

    func revokeGuestGrant(id: String) async throws -> RelayAdminGuestDisconnect {
        try await pause()
        let index = try grantIndex(id)
        let hadConnections = grants[index].connections > 0
        grants[index].status = .revoked
        grants[index].connections = 0
        record("guest_access_revoked", detail: ["grant_id": id])
        // One demo device "cannot confirm" so screens can show the lease warning.
        return RelayAdminGuestDisconnect(disconnectConfirmed: !(hadConnections && grants[index].deviceID == "dev-kitchen"))
    }

    func revokeAllGuestGrants() async throws -> RelayAdminGuestDisconnect {
        try await pause()
        for index in grants.indices where grants[index].status.isLive {
            grants[index].status = .revoked
            grants[index].connections = 0
        }
        record("guest_access_revoked", detail: ["scope": "all"])
        return RelayAdminGuestDisconnect(disconnectConfirmed: true)
    }

    func deleteGuestGrant(id: String) async throws {
        try await pause()
        let index = try grantIndex(id)
        guard !grants[index].status.isLive else { throw http(409, "guest_grant_active") }
        grants.remove(at: index)
        record("guest_grant_deleted", detail: ["grant_id": id])
    }

    // MARK: - Helpers

    private static let deviceTarget = "0.4.2"

    private func pause() async throws {
        try Task.checkCancellation()
        if latency > 0 { try await Task.sleep(seconds: latency) }
    }

    private func http(_ status: Int, _ code: String) -> ControllerClientError {
        .http(status: status, code: code)
    }

    private func seconds(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970) }

    private func nextSerial() -> Int {
        serial += 1
        return serial
    }

    private func deviceIndex(_ id: String) throws -> Int {
        guard let index = devices.firstIndex(where: { $0.id == id }) else { throw http(404, "not_found") }
        return index
    }

    private func controllerIndex(_ id: String) throws -> Int {
        guard let index = controllerList.firstIndex(where: { $0.id == id }) else { throw http(404, "not_found") }
        return index
    }

    private func grantIndex(_ id: String) throws -> Int {
        guard let index = grants.firstIndex(where: { $0.id == id }) else { throw http(404, "not_found") }
        return index
    }

    /// The typed device operations' preconditions, with the relay's codes.
    private func reachableDevice(_ id: String) throws -> RelayAdminDevice {
        let device = devices[try deviceIndex(id)]
        guard device.status == .approved else { throw http(403, "device_not_approved") }
        guard device.online else { throw http(404, "device_offline") }
        return device
    }

    /// Advances time-based transitions: relay checks and installs, device
    /// updates, enrollment expiry.
    private func settle() {
        let current = now()
        if let started = hostCheckStartedAt, current.timeIntervalSince(started) >= 2 {
            hostCheckStartedAt = nil
            host.checkedAt = seconds(current)
            if host.phase == .checking { host.phase = .idle }
        }
        if let job = hostJob {
            let elapsed = current.timeIntervalSince(job.startedAt)
            let phase: RelayAdminHostUpdates.Phase = elapsed < 3 ? .downloading : elapsed < 6 ? .installing : .succeeded
            host.phase = phase
            host.job?.phase = phase
            if phase == .succeeded {
                host.installed = job.target
                host.available = false
                host.target = nil
                host.job?.completedAt = seconds(job.startedAt.addingTimeInterval(6))
                hostJob = nil
                record("admin_host_update_request", detail: ["action": "installed", "version": job.target], actor: .system)
            }
        }
        for (id, job) in deviceJobs where current.timeIntervalSince(job.startedAt) >= 6 {
            if let index = devices.firstIndex(where: { $0.id == id }) {
                devices[index].packageVersion = job.to
                devices[index].daemonVersion = job.to
                devices[index].updateAvailable = false
            }
        }
        for index in enrollments.indices where enrollments[index].isActive && enrollments[index].expiresAt <= seconds(current) {
            enrollments[index].status = .expired
        }
        for index in grants.indices where grants[index].status.isLive && grants[index].expiresAt <= seconds(current) {
            grants[index].status = .expired
            grants[index].connections = 0
        }
    }

    private func record(_ event: String, detail: [String: String] = [:], actor: RelayAdminActorKind = .controller) {
        nextAuditID += 1
        var entry = RelayAdminAuditEntry(id: nextAuditID, event: event)
        entry.timestamp = seconds(now())
        entry.ip = "198.51.100.24"
        entry.method = "POST"
        entry.actorKind = actor
        if actor == .controller {
            entry.actorID = Self.context.controllerID
            entry.actorLabel = Self.context.controllerName
        }
        if !detail.isEmpty, let data = try? JSONSerialization.data(withJSONObject: detail, options: [.sortedKeys]) {
            entry.detail = String(decoding: data, as: UTF8.self)
        }
        audit.insert(entry, at: 0)
    }
}

// MARK: - Seed data

private extension DemoRelayAdminService {
    func seed() {
        let base = now()
        func ago(_ seconds: TimeInterval) -> Int64 { Int64(base.addingTimeInterval(-seconds).timeIntervalSince1970) }
        func ahead(_ seconds: TimeInterval) -> Int64 { Int64(base.addingTimeInterval(seconds).timeIntervalSince1970) }
        let modern = ["screen.webrtc", "camera.live", "controller.scoped_sessions", "update.transactional",
                      "network.local_access_policy", "guest.scoped_sessions_v1", "guest.operations_v1"]

        func device(_ id: String, _ name: String, _ status: RelayAdminDeviceStatus, online: Bool, version: String = "0.4.2",
                    features: [String], created: TimeInterval, seen: TimeInterval = 30) -> RelayAdminDevice {
            var device = RelayAdminDevice(id: id, name: name, status: status)
            device.online = online
            device.createdAt = ago(created)
            device.updatedAt = ago(min(created, seen + 60))
            device.lastSeenAt = ago(seen)
            device.approvedAt = status == .approved ? ago(created - 600) : nil
            device.daemonVersion = version
            device.packageVersion = version
            device.browserVersion = version
            device.protocolMajor = 1
            device.protocolMinor = 6
            device.features = features
            return device
        }
        var kitchen = device("dev-kitchen", "Kitchen iPad", .approved, online: true, version: "0.4.1", features: modern, created: 40 * 86_400)
        kitchen.updateAvailable = true
        var rootless = device("dev-rootless", "Reading iPad", .approved, online: true, version: "0.4.0",
                              features: modern + ["update.transactional.rootless"], created: 12 * 86_400)
        rootless.updateAvailable = true
        var legacy = device("dev-legacy", "Old iPad Air", .approved, online: true, version: "0.2.7", features: ["screen.webrtc"], created: 300 * 86_400)
        legacy.compatible = false
        legacy.compatibilityError = "Protocol 0.9 is no longer supported"
        legacy.legacyProtocol = true
        legacy.protocolMajor = 0
        legacy.protocolMinor = 9
        var lent = device("dev-lent", "Lent iPad", .revoked, online: false, features: modern, created: 90 * 86_400, seen: 9 * 86_400)
        lent.revokedAt = ago(8 * 86_400)
        devices = [
            device("dev-studio", "Studio iPad Pro", .approved, online: true, features: modern, created: 60 * 86_400),
            kitchen,
            device("dev-workshop", "Workshop iPad mini", .approved, online: false, features: modern, created: 20 * 86_400, seen: 3 * 3_600),
            device("dev-hall", "Hall iPad", .pending, online: true, features: modern, created: 1_200),
            device("dev-guestroom", "Guest room iPad", .pending, online: false, features: modern, created: 5_400, seen: 4_000),
            rootless,
            legacy,
            lent,
        ]

        func enrollment(_ id: String, _ label: String, _ status: RelayAdminEnrollmentStatus, created: TimeInterval, expires: Int64) -> RelayAdminEnrollment {
            var row = RelayAdminEnrollment(id: id, status: status)
            row.label = label
            row.createdAt = ago(created)
            row.expiresAt = expires
            if status == .used { row.usedAt = ago(created - 300) }
            if status == .revoked { row.revokedAt = ago(created - 120) }
            return row
        }
        enrollments = [
            enrollment("enr_demo_hall", "Hall iPad", .active, created: 300, expires: ahead(25 * 60)),
            enrollment("enr_demo_spare", "Spare iPad", .active, created: 2 * 86_400, expires: 4_102_444_800),
            enrollment("enr_demo_kitchen", "Kitchen iPad", .used, created: 40 * 86_400, expires: ago(40 * 86_400 - 1_800)),
            enrollment("enr_demo_test", "", .expired, created: 5 * 86_400, expires: ago(5 * 86_400 - 1_800)),
            enrollment("enr_demo_old", "Old token", .revoked, created: 15 * 86_400, expires: ago(14 * 86_400)),
        ]

        func controller(_ id: String, _ name: String, _ status: RelayAdminControllerStatus, scopes: [ControllerScope],
                        presence: RelayAdminPresence?, idiom: String, model: String, modelName: String, system: String,
                        paired: TimeInterval, seen: TimeInterval) -> RelayAdminController {
            var controller = RelayAdminController(id: id, name: name, status: status)
            controller.platform = "ios"
            controller.scopes = scopes
            controller.authorizationRevision = 3
            controller.createdAt = ago(paired)
            controller.lastSeenAt = ago(seen)
            controller.presence = presence
            controller.heartbeatAt = presence == .online ? ago(12) : ago(seen)
            controller.keyFingerprint = "q3Hk9demoFingerprintNotReal0000000000000AbC"
            controller.pairedIP = "198.51.100.24"
            controller.lastIP = "198.51.100.24"
            var client = RelayAdminControllerClient()
            client.idiom = idiom
            client.model = model
            client.modelName = modelName
            client.systemName = "iOS"
            client.systemVersion = system
            client.appVersion = "1.0"
            client.appBuild = "42"
            client.installChannel = "testflight"
            client.capabilities = ["webrtc.screen", "webrtc.camera", "relay.admin"]
            client.locale = "en_US"
            client.timezone = "Europe/Berlin"
            client.screen = idiom == "pad" ? "1640x2360@2" : "1179x2556@3"
            client.cpuCount = 6
            client.memoryBytes = 6_442_450_944
            controller.client = client
            controller.clientUpdatedAt = ago(paired - 60)
            controller.telemetry = ControllerTelemetry(batteryLevel: 74, batteryState: "unplugged", lowPower: false, thermal: "nominal",
                                                       network: "wifi", networkExpensive: false, networkConstrained: false,
                                                       lanIP: "192.168.1.40", memoryAvailableBytes: 2_100_000_000)
            controller.telemetryUpdatedAt = controller.heartbeatAt
            return controller
        }
        let everyday: [ControllerScope] = [.screenView, .deviceControl, .audioListen, .microphoneTalk, .camera, .filesRead, .filesWrite]
        var family = controller("ctl_demo_family", "Family iPhone", .active, scopes: [.screenView, .deviceControl], presence: .online,
                                idiom: "phone", model: "iPhone14,7", modelName: "iPhone 14", system: "17.6", paired: 30 * 86_400, seen: 40)
        family.openSessions = 1
        var lost = controller("ctl_demo_lost", "Lost iPhone", .revoked, scopes: [.screenView], presence: nil,
                              idiom: "phone", model: "iPhone12,1", modelName: "iPhone 11", system: "16.7", paired: 200 * 86_400, seen: 20 * 86_400)
        lost.revokedAt = ago(19 * 86_400)
        controllerList = [
            controller(Self.context.controllerID, Self.context.controllerName, .active, scopes: ControllerScope.deviceScopes + [.relayAdmin],
                       presence: .online, idiom: "phone", model: "iPhone16,1", modelName: "iPhone 15 Pro", system: "18.2", paired: 14 * 86_400, seen: 5),
            controller("ctl_demo_field", "Field iPad", .active, scopes: everyday, presence: .offline,
                       idiom: "pad", model: "iPad14,3", modelName: "iPad Pro 11-inch (4th generation)", system: "17.4", paired: 50 * 86_400, seen: 6 * 3_600),
            family,
            lost,
        ]

        func grant(_ id: String, _ label: String, device: RelayAdminDevice, status: RelayAdminGuestStatus, permissions: [String],
                   created: TimeInterval, expires: Int64, connections: Int = 0) -> RelayAdminGuestGrant {
            var grant = RelayAdminGuestGrant(id: id, status: status)
            grant.deviceID = device.id
            grant.deviceName = device.name
            grant.label = label
            grant.permissions = permissions
            grant.authorizationRevision = 1
            grant.createdAt = ago(created)
            grant.expiresAt = expires
            grant.claimDeadline = ago(created - 900)
            grant.connections = connections
            return grant
        }
        grants = [
            grant("gst_demo_support", "Support visit", device: devices[0], status: .invited, permissions: ["screen.view"], created: 600, expires: ahead(50 * 60)),
            grant("gst_demo_neighbor", "Neighbor", device: kitchen, status: .active,
                  permissions: ["screen.view", "input.touch", "input.keyboard"], created: 1_800, expires: ahead(3 * 3_600), connections: 1),
            grant("gst_demo_weekend", "Weekend help", device: devices[0], status: .expired, permissions: ["screen.view"], created: 3 * 86_400, expires: ago(3 * 86_400 - 3_600)),
            grant("gst_demo_contractor", "Contractor", device: kitchen, status: .revoked, permissions: ["screen.view", "device.info"], created: 6 * 86_400, expires: ago(5 * 86_400)),
        ]

        func session(_ id: String, agent: String, touch: Int?, created: TimeInterval, seen: TimeInterval, ip: String) -> RelayAdminBrowserSession {
            var session = RelayAdminBrowserSession(id: id)
            session.userAgent = agent
            session.touchPoints = touch
            session.createdAt = ago(created)
            session.lastSeenAt = ago(seen)
            session.expiresAt = ahead(29 * 86_400)
            session.ip = ip
            return session
        }
        sessions = [
            session("sess_demo_laptop", agent: "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.2 Safari/605.1.15",
                    touch: 0, created: 2 * 86_400, seen: 120, ip: "198.51.100.24"),
            session("sess_demo_desktop", agent: "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
                    touch: 0, created: 86_400, seen: 5_400, ip: "203.0.113.9"),
            session("sess_demo_tablet", agent: "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.2 Safari/605.1.15",
                    touch: 5, created: 300, seen: 60, ip: "192.168.1.52"),
        ]

        host = RelayAdminHostUpdates(installed: "1.4.0")
        host.agentVersion = "1.4.0"
        host.latest = "1.5.0"
        host.available = true
        host.checkedAt = ago(2 * 3_600)
        host.phase = .idle
        host.policy = .init(automatic: false, hourUTC: 3)
        host.job = RelayAdminHostUpdates.Job(target: "1.4.0", phase: .succeeded)
        host.job?.startedAt = ago(6 * 86_400)
        host.job?.completedAt = ago(6 * 86_400 - 90)

        seedAudit(base: base)
    }

    /// About two hundred events across every actor and event family, spread
    /// over ten days, generated from a fixed seed so screenshots repeat.
    func seedAudit(base: Date) {
        let kinds: [(event: String, actor: RelayAdminActorKind, detail: [String: String])] = [
            ("admin_login_succeeded", .admin, [:]),
            ("admin_login_failed", .admin, [:]),
            ("admin_device_approved", .admin, ["device_id": "dev-studio"]),
            ("device_connected", .device, ["device_id": "dev-kitchen"]),
            ("device_disconnected", .device, ["device_id": "dev-workshop"]),
            ("webrtc_signal_open", .controller, ["device_id": "dev-studio", "media": "screen"]),
            ("controller_access_refreshed", .controller, [:]),
            ("controller_paired", .controller, ["controller_id": "ctl_demo_family"]),
            ("controller_permissions_changed", .admin, ["controller_id": "ctl_demo_field", "scopes": "7"]),
            ("admin_enrollment_created", .admin, ["enrollment_id": "enr_demo_spare"]),
            ("device_enrollment_claimed", .device, ["enrollment_id": "enr_demo_kitchen"]),
            ("guest_grant_created", .admin, ["grant_id": "gst_demo_support", "label": "Support visit"]),
            ("guest_access_revoked", .controller, ["grant_id": "gst_demo_contractor"]),
            ("history_retention_applied", .system, ["controllers": "1", "enrollments": "2"]),
            ("admin_device_package_created", .admin, ["architecture": "iphoneos-arm"]),
            ("device_auth_failed", .device, ["device_id": "dev-legacy"]),
            ("controller_revoked", .admin, ["controller_id": "ctl_demo_lost", "controller_name": "Lost iPhone"]),
            ("admin_session_revoked", .controller, ["session_id": "sess_demo_old"]),
        ]
        var state: UInt64 = 0x5eed_2026
        func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state >> 33
        }
        var timestamp = base.addingTimeInterval(-10 * 86_400)
        var rows: [RelayAdminAuditEntry] = []
        for index in 0..<196 {
            timestamp = timestamp.addingTimeInterval(TimeInterval(1_200 + next() % 6_000))
            if timestamp > base.addingTimeInterval(-300) { timestamp = base.addingTimeInterval(-300 + TimeInterval(index % 60)) }
            let kind = kinds[Int(next() % UInt64(kinds.count))]
            var entry = RelayAdminAuditEntry(id: Int64(index + 1), event: kind.event)
            entry.timestamp = Int64(timestamp.timeIntervalSince1970)
            entry.method = "POST"
            entry.actorKind = kind.actor
            switch kind.actor {
            case .admin:
                let session = sessions[Int(next() % UInt64(sessions.count))]
                entry.actorID = session.id
                entry.sessionID = session.id
                entry.actorUserAgent = session.userAgent
                entry.actorTouchPoints = session.touchPoints
                entry.ip = session.ip
            case .controller:
                let controller = controllerList[Int(next() % UInt64(controllerList.count))]
                entry.actorID = controller.id
                entry.actorLabel = controller.name
                entry.ip = "198.51.100.24"
            case .device:
                entry.ip = "192.168.1.\(20 + next() % 40)"
            default:
                entry.ip = ""
            }
            if !kind.detail.isEmpty, let data = try? JSONSerialization.data(withJSONObject: kind.detail, options: [.sortedKeys]) {
                entry.detail = String(decoding: data, as: UTF8.self)
            }
            rows.append(entry)
        }
        audit = rows.reversed()
        nextAuditID = Int64(rows.count)
    }
}
#endif
