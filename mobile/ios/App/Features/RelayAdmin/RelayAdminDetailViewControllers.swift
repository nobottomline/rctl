import RctlClient
import UIKit

// Item detail screens (stubs until the full screens land). Each shows the
// record from its area's store and keeps it live while visible.

/// Key/value rows in one group, reused across renders.
@MainActor
private final class AdminDetailRows {
    let section: AdminGroupSectionView
    private var rows: [String: AdminKeyValueRowView] = [:]

    init(title: String) {
        section = AdminGroupSectionView(title: title)
        section.group.separatorInset = 16
    }

    func apply(_ values: [(String, String)], animated: Bool) {
        section.setRows(values.map { key, value in
            let row = rows[key] ?? AdminKeyValueRowView()
            rows[key] = row
            row.configure(key: key, value: value)
            return RCListGroupView.Item(id: key, view: row)
        }, animated: animated)
    }
}

/// A detail screen made of key/value groups.
@MainActor
class AdminDetailViewController: AdminSectionViewController {
    private var groups: [AdminDetailRows] = []

    fileprivate func addGroup(_ title: String) -> AdminDetailRows {
        let group = AdminDetailRows(title: title)
        group.section.group.onHeightChange = { [weak self] _ in self?.setNeedsContentLayout(animated: UIView.inheritedAnimationDuration > 0) }
        groups.append(group)
        contentView.addSubview(group.section)
        return group
    }

    override func contentHeight(forWidth width: CGFloat) -> CGFloat {
        let fit = CGSize(width: width, height: .greatestFiniteMagnitude)
        let visible = groups.filter { !$0.section.isHidden }
        return visible.map { $0.section.sizeThatFits(fit).height }.reduce(0, +) + CGFloat(max(0, visible.count - 1)) * RCSpace.xxl
    }

    override func layoutContent(width: CGFloat) {
        let fit = CGSize(width: width, height: .greatestFiniteMagnitude)
        var y: CGFloat = 0
        for group in groups where !group.section.isHidden {
            let height = group.section.sizeThatFits(fit).height
            group.section.frame = CGRect(x: 0, y: y, width: width, height: height)
            group.section.layoutIfNeeded()
            y += height + RCSpace.xxl
        }
    }
}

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

/// One controller: its access and the profile it reported.
@MainActor
final class RelayAdminControllerDetailViewController: AdminDetailViewController {
    let controllerID: String
    private lazy var access = addGroup("Access")
    private lazy var device = addGroup("Device")

    init(environment: AppEnvironment, controllerID: String) {
        self.controllerID = controllerID
        let name = environment.relayAdmin.controllers.controller(id: controllerID)?.name ?? "Controller"
        super.init(environment: environment, route: .relayAdminController(id: controllerID), section: nil, title: name, presentation: .pushed)
        _ = access
        _ = device
    }

    override var observedStores: [any RelayAdminStoring] { [admin.controllers] }

    override func contentPhase() -> AdminContentPhase {
        if admin.controllers.hasLoaded, admin.controllers.controller(id: controllerID) == nil {
            return .empty(AdminEmptyState(glyph: .smartphone, title: "Controller removed", message: "This controller is no longer on the relay."))
        }
        return .from(admin.controllers.state)
    }

    override func renderContent(animated: Bool) {
        guard let controller = admin.controllers.controller(id: controllerID) else { return }
        setScreenTitle(controller.name)
        let now = Date()
        access.apply([
            ("Status", controller.isActive ? "Authorized" : "Revoked"),
            ("Paired", RelayAdminFormat.absolute(controller.createdAt)),
            ("Last request", controller.lastSeenAt.map { RelayAdminFormat.relative($0, now: now) } ?? "never"),
            ("Permissions", controller.scopes.map(RelayAdminScopeCatalog.label(for:)).joined(separator: ", ")),
        ], animated: animated)
        device.apply([
            ("Device", RelayAdminFormat.controllerDevice(controller)),
            ("Key fingerprint", controller.keyFingerprint.map { "SHA-256 \(RelayAdminFormat.shortID($0, head: 12, tail: 8))" } ?? RelayAdminFormat.missing),
        ], animated: animated)
    }
}

/// One browser admin session.
@MainActor
final class RelayAdminSessionDetailViewController: AdminDetailViewController {
    let sessionID: String
    private lazy var details = addGroup("Session")

    init(environment: AppEnvironment, sessionID: String) {
        self.sessionID = sessionID
        super.init(environment: environment, route: .relayAdminSession(id: sessionID), section: nil, title: "Session", presentation: .pushed)
        _ = details
    }

    override var observedStores: [any RelayAdminStoring] { [admin.sessions] }

    private var session: RelayAdminBrowserSession? { admin.sessions.value?.first { $0.id == sessionID } }

    override func contentPhase() -> AdminContentPhase {
        if admin.sessions.hasLoaded, session == nil {
            return .empty(AdminEmptyState(glyph: .monitor, title: "Session ended", message: "This browser session is no longer signed in."))
        }
        return .from(admin.sessions.state)
    }

    override func renderContent(animated: Bool) {
        guard let session else { return }
        setScreenTitle(RelayAdminFormat.describeClient(userAgent: session.userAgent, hints: session.clientHints, touchPoints: session.touchPoints))
        let now = Date()
        details.apply([
            ("IP address", session.ip.isEmpty ? "unknown" : session.ip),
            ("Signed in", RelayAdminFormat.absolute(session.createdAt)),
            ("Last seen", RelayAdminFormat.relative(session.lastSeenAt, now: now)),
            ("Auto sign-out", RelayAdminFormat.countdown(session.expiresAt, now: now)),
        ], animated: animated)
    }
}
