import RctlClient
import UIKit

/// One device: its relay record and, when reachable, live info.
@MainActor
final class RelayAdminDeviceDetailViewController: AdminDetailViewController {
    let deviceID: String
    private let detail: RelayAdminDeviceDetail
    private lazy var record = addGroup("Relay record")
    private lazy var live = addGroup("Live")

    init(environment: AppEnvironment, deviceID: String) {
        self.deviceID = deviceID
        detail = environment.relayAdmin.devices.detail(for: deviceID)
        let name = environment.relayAdmin.devices.device(id: deviceID)?.name ?? "Device"
        super.init(environment: environment, route: .relayAdminDevice(id: deviceID), section: nil, title: name, presentation: .pushed)
        _ = record
        _ = live
    }

    override var observedStores: [any RelayAdminStoring] { [admin.devices, detail.info] }

    /// Live info only polls while the device can answer.
    override var pollingStores: [any RelayAdminStoring] {
        guard let device = admin.devices.device(id: deviceID), RelayAdminDeviceRules.isReachable(device) else { return [admin.devices] }
        return [admin.devices, detail.info]
    }

    override func contentPhase() -> AdminContentPhase {
        if admin.devices.hasLoaded, admin.devices.device(id: deviceID) == nil {
            return .empty(AdminEmptyState(glyph: .tabletSmartphone, title: "Device removed", message: "This device is no longer on the relay."))
        }
        return .from(admin.devices.state)
    }

    override func renderContent(animated: Bool) {
        guard let device = admin.devices.device(id: deviceID) else { return }
        setScreenTitle(device.name)
        let now = Date()
        record.apply([
            ("Status", RelayAdminFormat.humanize(device.status.rawValue) + (device.online ? " · online" : " · offline")),
            ("Device ID", device.id),
            ("Created", RelayAdminFormat.absolute(device.createdAt)),
            ("Last seen", RelayAdminFormat.relative(device.lastSeenAt, now: now)),
            ("Daemon", device.daemonVersion ?? "legacy"),
            ("Protocol", device.protocolMajor.map { "\($0).\(device.protocolMinor ?? 0)" } ?? "unknown"),
        ], animated: animated)
        let info = detail.info.value
        live.section.isHidden = info == nil
        if let info {
            live.apply([
                ("Model", info.modelID ?? info.model ?? RelayAdminFormat.missing),
                ("iOS", info.iOSVersion ?? RelayAdminFormat.missing),
                ("Battery", info.battery ?? RelayAdminFormat.missing),
                ("Brightness", info.brightness.map { "\(Int(($0 * 100).rounded()))%" } ?? RelayAdminFormat.missing),
            ], animated: animated)
        }
    }
}
