import RctlClient
import UIKit

/// Everything the device reports about itself: hardware, system and identity
/// from its live info, then each diagnostics category exactly as reported,
/// so new device data needs no app change. Identifiers copy on tap.
///
/// Pushed from the device detail and shares its live reads. It has no route
/// of its own; it carries the device's route so administration closing
/// (relay switched, access removed) takes it down with the detail.
@MainActor
final class RelayAdminDeviceDiagnosticsViewController: AdminColumnsSectionViewController {
    let deviceID: String
    private let detail: RelayAdminDeviceDetail

    private let hardware = RelayAdminDeviceFactRows(title: "Hardware", identifierPrefix: "admin-diagnostics-hardware")
    private let system = RelayAdminDeviceFactRows(title: "System", identifierPrefix: "admin-diagnostics-system")
    private let identity = RelayAdminDeviceFactRows(title: "Identity", identifierPrefix: "admin-diagnostics-identity")
    /// Shown while categories load or when they could not be read.
    private let categoriesStatus = RelayAdminDeviceFactRows(title: "Diagnostics", identifierPrefix: "admin-diagnostics-status")
    private let categoriesNotice = AdminNoticeRow()
    private var categories: [String: RelayAdminDeviceFactRows] = [:]
    private var categoryOrder: [String] = []
    private var info: RelayAdminDeviceDiagnosticsState?
    private var renderedCategories: [RelayAdminDeviceDiagnosticsState.Group]?
    private var renderedCategoriesFailure: RelayAdminFailure?
    private var showsIdentity = false
    private var categoriesStatusShown = false

    init(environment: AppEnvironment, deviceID: String, detail: RelayAdminDeviceDetail) {
        self.deviceID = deviceID
        self.detail = detail
        super.init(environment: environment, route: .relayAdminDevice(id: deviceID), section: nil, title: "Diagnostics", presentation: .pushed)
        for rows in [hardware, system, identity, categoriesStatus] {
            configure(rows)
            contentView.addSubview(rows.section)
        }
        categoriesNotice.accessibilityIdentifier = "admin-diagnostics-notice"
    }

    private func configure(_ rows: RelayAdminDeviceFactRows) {
        rows.section.onHeightChange = { [weak self] _ in self?.setNeedsContentLayout(animated: UIView.inheritedAnimationDuration > 0) }
        rows.onCopy = { [weak self] fact in self?.showToast(RelayAdminDeviceDiagnosticsState.copiedToast(label: fact.label)) }
    }

    override var observedStores: [any RelayAdminStoring] { [admin.devices, detail.info, detail.diagnostics] }

    /// The device list always; the device's own reads are polled only while
    /// it can answer, and that changes while the screen is shown.
    override var pollingStores: [any RelayAdminStoring] { [admin.devices] }

    private var isOnScreen = false
    private var devicePolling: [RelayAdminPollingToken] = []

    private func updateDevicePolling() {
        let reachable = admin.devices.device(id: deviceID).map(RelayAdminDeviceRules.isReachable) ?? false
        if isOnScreen, reachable {
            if devicePolling.isEmpty { devicePolling = [detail.info.beginPolling(), detail.diagnostics.beginPolling()] }
        } else if !devicePolling.isEmpty {
            devicePolling.forEach { $0.end() }
            devicePolling = []
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        isOnScreen = false
        updateDevicePolling()
    }

    override func refreshContent() async {
        var stores: [any RelayAdminStoring] = [admin.devices]
        if let device = admin.devices.device(id: deviceID), RelayAdminDeviceRules.isReachable(device) {
            stores += [detail.info, detail.diagnostics]
        }
        let loads = stores.map { store in Task { @MainActor in await store.refresh() } }
        for load in loads { await load.value }
    }

    override func contentPhase() -> AdminContentPhase {
        guard admin.devices.hasLoaded else { return .from(admin.devices.state) }
        guard let device = admin.devices.device(id: deviceID) else {
            return .empty(AdminEmptyState(glyph: .tabletSmartphone, title: "Device removed", message: "This device is no longer on the relay."))
        }
        if device.status == .revoked {
            return .empty(AdminEmptyState(glyph: .gauge, title: "Diagnostics unavailable",
                                          message: "Revoked devices no longer connect, so diagnostics are unavailable."))
        }
        if device.status != .approved {
            return .empty(AdminEmptyState(glyph: .gauge, title: "Diagnostics unavailable", message: "Approve the device to read its diagnostics."))
        }
        if !device.online {
            return .empty(AdminEmptyState(glyph: .wifiOff, title: "Device is offline",
                                          message: "Diagnostics are read from the device and are unavailable until it reconnects."))
        }
        return .from(detail.info.state)
    }

    override func staleResourceDate() -> Date? {
        detail.info.state.failure != nil ? detail.info.loadedAt : nil
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        isOnScreen = true
        updateDevicePolling()
        if let device = admin.devices.device(id: deviceID), RelayAdminDeviceRules.isReachable(device), !detail.diagnostics.hasLoaded {
            Task { [detail] in await detail.diagnostics.refreshIfStale(maxAge: 60) }
        }
    }

    // MARK: Render

    override func renderContent(animated: Bool) {
        updateDevicePolling()
        if let value = detail.info.value {
            let next = RelayAdminDeviceDiagnosticsState(info: value)
            if next != info {
                info = next
                hardware.apply(next.hardware.facts, animated: animated)
                system.apply(next.system.facts, animated: animated)
                showsIdentity = next.identity != nil
                identity.section.isHidden = !showsIdentity
                if let group = next.identity { identity.apply(group.facts, animated: animated) }
            }
        }
        renderCategories(animated: animated)
    }

    private func renderCategories(animated: Bool) {
        let resource = detail.diagnostics.state
        defer { categoriesStatus.section.isHidden = !categoriesStatusShown }
        if let value = resource.value {
            renderedCategoriesFailure = nil
            let groups = RelayAdminDeviceDiagnosticsState.categories(value)
            categoriesStatusShown = groups.isEmpty
            if groups.isEmpty {
                categoriesNotice.configure(text: "The device reports no further diagnostics.")
                categoriesStatus.applyNotice(categoriesNotice, animated: animated)
            }
            guard groups != renderedCategories else { return }
            renderedCategories = groups
            categoryOrder = groups.map(\.id)
            for group in groups {
                let rows = categories[group.id] ?? makeCategory(group)
                rows.apply(group.facts, animated: animated)
            }
            for (id, rows) in categories where !categoryOrder.contains(id) {
                rows.section.removeFromSuperview()
                categories[id] = nil
            }
        } else if let failure = resource.failure {
            categoriesStatusShown = true
            guard failure != renderedCategoriesFailure else { return }
            renderedCategoriesFailure = failure
            categoriesNotice.configure(text: "Couldn’t read diagnostics. \(failure.message)",
                                       tone: .danger, hint: failure.accessibilityHint)
            categoriesStatus.applyNotice(categoriesNotice, animated: animated)
        } else {
            categoriesStatusShown = true
            categoriesStatus.applySkeleton(labels: ["Network", "Capture", "Daemon"], animated: animated)
        }
    }

    private func makeCategory(_ group: RelayAdminDeviceDiagnosticsState.Group) -> RelayAdminDeviceFactRows {
        let slug = group.title.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: "-")
        let rows = RelayAdminDeviceFactRows(title: group.title, identifierPrefix: "admin-diagnostics-\(slug)")
        configure(rows)
        categories[group.id] = rows
        contentView.addSubview(rows.section)
        return rows
    }

    // MARK: Layout

    override func columnItems() -> [ColumnItem] {
        var sections: [UIView] = [hardware.section, system.section]
        if showsIdentity { sections.append(identity.section) }
        sections += categoryOrder.compactMap { categories[$0]?.section }
        if categoriesStatusShown { sections.append(categoriesStatus.section) }
        return sections.map { ColumnItem(view: $0, column: .balanced) }
    }
}
