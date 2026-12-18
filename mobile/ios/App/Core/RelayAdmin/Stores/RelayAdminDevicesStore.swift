import Foundation
import RctlClient

/// Every device the relay knows, in all statuses, plus per-device live reads
/// (`detail(for:)`) and the device mutations.
@MainActor
final class RelayAdminDevicesStore: RelayAdminStore<[RelayAdminDevice]> {
    /// The device restarts its listener after a local access change; the web
    /// admin re-reads after the same pause.
    static let localAccessSettleDelay: TimeInterval = 4.5

    init(service: RelayAdminService) {
        super.init(section: .devices, service: service)
    }

    override func load(using service: RelayAdminService) async throws -> [RelayAdminDevice] {
        try await service.devices()
    }

    func device(id: String) -> RelayAdminDevice? {
        value?.first { $0.id == id }
    }

    var pending: [RelayAdminDevice] { (value ?? []).filter { $0.status == .pending } }
    var incompatible: [RelayAdminDevice] { (value ?? []).filter { !$0.compatible } }

    /// Approved devices that can take a remote update to the relay's target
    /// for their lane (rootful or rootless).
    func devicesNeedingUpdate(status: RelayAdminStatus?) -> [RelayAdminDevice] {
        guard let status else { return [] }
        return (value ?? []).filter { RelayAdminDeviceRules.canUpdate($0, status: status) }
    }

    /// Live reads for one device. The screen keeps the returned object while
    /// it is shown and holds polling tokens on its stores.
    func detail(for deviceID: String) -> RelayAdminDeviceDetail {
        let detail = RelayAdminDeviceDetail(deviceID: deviceID, service: service)
        detail.register(with: coordinator)
        return detail
    }

    // MARK: Mutations

    /// Device mutations, so screens can show progress on the matching control.
    enum Mutation: String, CaseIterable, Sendable {
        case approve, revoke, delete, update
        case localAccess = "local-access"
        case respring
    }

    /// The `pendingMutations` key of one mutation on one device.
    static func key(_ mutation: Mutation, id: String) -> String {
        "\(mutation.rawValue):\(id)"
    }

    func isPending(_ mutation: Mutation, id: String) -> Bool {
        isPending(Self.key(mutation, id: id))
    }

    /// Any mutation on the device is running.
    func hasPendingMutation(id: String) -> Bool {
        Mutation.allCases.contains { isPending($0, id: id) }
    }

    func approve(id: String) async throws {
        try await mutate(Self.key(.approve, id: id), refreshing: [.overview, .activity]) { try await $0.approveDevice(id: id) }
    }

    func revoke(id: String) async throws {
        try await mutate(Self.key(.revoke, id: id), refreshing: [.overview, .activity, .guests]) { try await $0.revokeDevice(id: id) }
    }

    func delete(id: String) async throws {
        try await mutate(Self.key(.delete, id: id), refreshing: [.overview, .activity, .guests]) { try await $0.deleteDevice(id: id) }
    }

    func startUpdate(id: String) async throws -> RelayAdminDeviceUpdateJob {
        try await mutate(Self.key(.update, id: id), refreshing: [.activity]) { try await $0.updateDevice(id: id) }
    }

    /// LAN + Relay (`true`) or Relay only (`false`). The device reconnects;
    /// the list reloads once it has had time to come back.
    func setLocalAccess(id: String, enabled: Bool) async throws -> RelayAdminLocalAccess {
        try await mutate(Self.key(.localAccess, id: id), refreshing: [.activity], refreshDelay: Self.localAccessSettleDelay) {
            try await $0.setDeviceLocalAccess(id: id, enabled: enabled)
        }
    }

    /// Restarts SpringBoard on the device.
    func respring(id: String) async throws {
        try await mutate(Self.key(.respring, id: id), refreshing: [.activity]) { try await $0.respringDevice(id: id) }
    }
}

/// Live reads of one device through the relay. Each is its own store so a
/// screen can show info while diagnostics are still loading or unavailable.
@MainActor
final class RelayAdminDeviceDetail {
    let deviceID: String
    /// Model, iOS, battery, brightness (`/v1/deviceinfo`), polled while shown.
    let info: RelayAdminResourceStore<RelayAdminDeviceInfo>
    /// LAN + Relay or Relay only.
    let localAccess: RelayAdminResourceStore<RelayAdminLocalAccess>
    /// The device's own transactional update status.
    let updateStatus: RelayAdminResourceStore<RelayAdminDeviceUpdateStatus>
    /// Grouped diagnostics; load on demand, not polled.
    let diagnostics: RelayAdminResourceStore<RelayAdminDiagnostics>

    init(deviceID: String, service: RelayAdminService) {
        self.deviceID = deviceID
        info = RelayAdminResourceStore(section: .devices, service: service) { try await $0.deviceInfo(id: deviceID) }
        localAccess = RelayAdminResourceStore(section: .devices, service: service) { try await $0.deviceLocalAccess(id: deviceID) }
        updateStatus = RelayAdminResourceStore(section: .devices, service: service, pollingInterval: 5) {
            try await $0.deviceUpdateStatus(id: deviceID)
        }
        diagnostics = RelayAdminResourceStore(section: .devices, service: service, pollingInterval: 60) {
            try await $0.deviceDiagnostics(id: deviceID)
        }
    }

    var stores: [any RelayAdminStoring] { [info, localAccess, updateStatus, diagnostics] }

    fileprivate func register(with model: RelayAdminModel?) {
        guard let model else { return }
        for store in stores { model.register(store) }
    }
}

/// Which device actions apply, mirroring the browser admin's rules.
enum RelayAdminDeviceRules {
    /// The relay delivers a pending device's credential only at the moment of
    /// approval, over the device's open connection. Approving an offline
    /// device stores the credential's hash with no way to hand over the
    /// secret, and the device is then refused for good ("enrollment already
    /// used"). Until the relay keeps the credential for later delivery,
    /// approval is offered only while the device is online.
    static func canApprove(_ device: RelayAdminDevice) -> Bool {
        device.status == .pending && device.online
    }

    /// Live info, local access and respring need an online, approved device.
    static func isReachable(_ device: RelayAdminDevice) -> Bool {
        device.status == .approved && device.online
    }

    static func canChangeLocalAccess(_ device: RelayAdminDevice) -> Bool {
        isReachable(device) && device.compatible && device.supports(RelayAdminDevice.localAccessPolicyFeature)
    }

    /// The relay's target version for the device's lane, when updates are configured there.
    static func updateTarget(for device: RelayAdminDevice, status: RelayAdminStatus) -> (configured: Bool, version: String?) {
        if device.supports(RelayAdminDevice.rootlessUpdateFeature) {
            return (status.rootlessUpdateConfigured, status.rootlessUpdateTargetVersion)
        }
        return (status.updateConfigured, status.updateTargetVersion)
    }

    static func updateAvailable(_ device: RelayAdminDevice, status: RelayAdminStatus) -> Bool {
        if let answer = device.updateAvailable { return answer }
        let target = updateTarget(for: device, status: status)
        guard let version = target.version else { return true }
        return (device.packageVersion ?? device.daemonVersion) != version
    }

    static func canUpdate(_ device: RelayAdminDevice, status: RelayAdminStatus) -> Bool {
        isReachable(device) && device.compatible && device.supports(RelayAdminDevice.transactionalUpdateFeature) &&
            updateTarget(for: device, status: status).configured && updateAvailable(device, status: status)
    }

    /// Temporary guest access needs an approved, online device with guest support.
    static func supportsGuests(_ device: RelayAdminDevice) -> Bool {
        isReachable(device) && device.supports(RelayAdminDevice.guestSessionsFeature)
    }
}
