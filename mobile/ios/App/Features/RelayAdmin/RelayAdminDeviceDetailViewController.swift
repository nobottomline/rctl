import RctlClient
import UIKit

/// One device as relay administration sees it: status, live info when the
/// device can answer, its relay record and compatibility, the last update,
/// and every action the relay allows on it. On wide windows the facts sit
/// on the left and the actions on the right.
///
/// The screen re-reads its device from the list store on every poll, so it
/// stays live; it closes itself after the device is deleted.
@MainActor
final class RelayAdminDeviceDetailViewController: AdminColumnsSectionViewController {
    let deviceID: String
    let detail: RelayAdminDeviceDetail

    private let badges = AdminBadgeStripView()
    private let live = RelayAdminDeviceFactRows(title: "Live", identifierPrefix: "admin-device-live")
    private let lastUpdate = RelayAdminDeviceFactRows(title: "Last update", identifierPrefix: "admin-device-update")
    private let record = RelayAdminDeviceFactRows(title: "Relay record", identifierPrefix: "admin-device-record")
    private let compatibility = RelayAdminDeviceFactRows(title: "Compatibility", identifierPrefix: "admin-device-compatibility")
    private let actionsSection = RCSection(title: "Actions")
    private let dangerSection = RCSection(title: "Danger zone")
    private let liveNotice = AdminNoticeRow()
    private let refreshButton = RCIconButton(icon: .refreshCw, variant: .plain, diameter: 32, iconSize: 16, accessibilityLabel: "Refresh live info")
    private let diagnosticsRow = RCListRow(content: RCListRow.Content(title: "Diagnostics", detail: "Hardware and identity",
                                                                      glyph: .gauge, tileTone: .neutral, trailing: .chevron))
    private var actionRows: [RelayAdminDeviceDetailAction: RCListRow] = [:]
    private var state: RelayAdminDeviceDetailState?
    private var renderedPending: Set<String> = []
    private var renderedLocalAccess: RelayAdminLocalAccess?

    private var isOnScreen = false
    private var infoPolling: RelayAdminPollingToken?
    private var updatePolling: RelayAdminPollingToken?
    /// The device may still report idle right after accepting a job.
    private var updateRequestedAt: Date?
    private struct ControllerDeviceSyncKey: Equatable {
        let loadedAt: Date?
        let signature: String
    }
    private var closesAfterDelete = false
    private var lastControllerSyncKey: ControllerDeviceSyncKey?
    private var isSyncingControllerDevices = false

    private static let updateStartGrace: TimeInterval = 30

    private var actions: RelayAdminDeviceActions { RelayAdminDeviceActions(host: self) }

    init(environment: AppEnvironment, deviceID: String) {
        self.deviceID = deviceID
        detail = environment.relayAdmin.devices.detail(for: deviceID)
        let name = environment.relayAdmin.devices.device(id: deviceID)?.name ?? "Device"
        super.init(environment: environment, route: .relayAdminDevice(id: deviceID), section: nil, title: name, presentation: .pushed)
        setUpSections()
    }

    override var leadingFraction: CGFloat { 0.58 }

    private func setUpSections() {
        for rows in [live, lastUpdate, record, compatibility] {
            rows.section.onHeightChange = { [weak self] _ in self?.setNeedsContentLayout(animated: UIView.inheritedAnimationDuration > 0) }
            rows.onCopy = { [weak self] fact in
                self?.showToast(fact.label == "Device ID" ? RelayAdminDeviceCopy.copiedIDToast : RelayAdminDeviceDiagnosticsState.copiedToast(label: fact.label))
            }
        }
        for section in [actionsSection, dangerSection] {
            section.onHeightChange = { [weak self] _ in self?.setNeedsContentLayout(animated: UIView.inheritedAnimationDuration > 0) }
        }
        actionsSection.accessibilityIdentifier = "admin-device-actions"
        dangerSection.accessibilityIdentifier = "admin-device-danger"
        refreshButton.accessibilityIdentifier = "admin-device-live-refresh"
        refreshButton.onTap = { [weak self] in
            guard let self else { return }
            Task { await self.refreshLive() }
        }
        diagnosticsRow.accessibilityIdentifier = "admin-device-diagnostics"
        diagnosticsRow.onTap = { [weak self] in self?.openDiagnostics() }
        liveNotice.accessibilityIdentifier = "admin-device-live-notice"
        badges.accessibilityIdentifier = "admin-device-badges"
        // Reading order on narrow screens; wide screens split facts and actions.
        [badges, live.section, actionsSection, lastUpdate.section, record.section, compatibility.section, dangerSection]
            .forEach(contentView.addSubview)
    }

    override var observedStores: [any RelayAdminStoring] {
        [admin.devices, admin.overview, detail.info, detail.updateStatus, detail.localAccess]
    }

    /// Detail reads poll only while the device can answer; the screen holds
    /// those tokens itself because reachability changes while it is shown.
    override var pollingStores: [any RelayAdminStoring] { [admin.devices, admin.overview] }

    override func viewDidLoad() {
        super.viewDidLoad()
        // Whether this phone can open a remote session follows its own device list.
        renderer.observe(environment.appModel)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        isOnScreen = true
        updateDetailPolling()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        isOnScreen = false
        updateDetailPolling()
    }

    override func contentPhase() -> AdminContentPhase {
        if admin.devices.hasLoaded, admin.devices.device(id: deviceID) == nil {
            return .empty(AdminEmptyState(glyph: .tabletSmartphone, title: "Device removed", message: "This device is no longer on the relay."))
        }
        return .from(admin.devices.state)
    }

    override func staleResourceDate() -> Date? {
        admin.devices.state.failure != nil ? admin.devices.loadedAt : nil
    }

    override func refreshContent() async {
        lastControllerSyncKey = nil
        var stores: [any RelayAdminStoring] = [admin.devices, admin.overview]
        if let device, RelayAdminDeviceRules.isReachable(device) {
            stores += [detail.info, detail.updateStatus]
            if RelayAdminDeviceRules.canChangeLocalAccess(device) { stores.append(detail.localAccess) }
        }
        let loads = stores.map { store in Task { @MainActor in await store.refresh() } }
        for load in loads { await load.value }
    }

    private var device: RelayAdminDevice? { admin.devices.device(id: deviceID) }

    private var canOpenRemote: Bool {
        guard let device, let profile = environment.appModel.profile else { return false }
        return RelayAdminDeviceRemoteAccess.canOpen(device, controllerDevices: environment.appModel.devices, scopes: profile.controller.scopes)
    }

    // MARK: Render

    override func renderContent(animated: Bool) {
        guard let device else {
            // Removed: stop asking it for live info and update status.
            updateDetailPolling()
            if closesAfterDelete { closeAfterDelete() }
            return
        }
        setScreenTitle(device.name)
        syncControllerDevicesIfNeeded(for: device)
        let next = RelayAdminDeviceDetailState(device: device, status: admin.overview.value, info: detail.info.state,
                                               updateStatus: detail.updateStatus.value, canOpenRemote: canOpenRemote, now: Date())
        let pending = admin.devices.pendingMutations
        let localAccess = detail.localAccess.value
        let changed = next != state || pending != renderedPending || localAccess != renderedLocalAccess
        refreshButton.isSpinning = detail.info.state.isLoading && next.canRefreshLive
        guard changed else {
            updateDetailPolling()
            return
        }
        state = next
        renderedPending = pending
        renderedLocalAccess = localAccess
        badges.configure(next.badges.map { AdminBadgeStripView.Badge(text: $0.text, tone: $0.tone.badgeTone) }, animated: animated)
        renderLive(next, animated: animated)
        record.apply(next.record, animated: animated)
        compatibility.apply(next.compatibility, animated: animated)
        lastUpdate.section.isHidden = next.lastUpdate == nil
        if let facts = next.lastUpdate {
            lastUpdate.apply(facts, animated: animated)
            lastUpdate.section.subtitle = next.updateIsRunning ? "In progress" : nil
        }
        renderActions(next, device: device, animated: animated)
        loadLocalAccessIfNeeded(device)
        updateDetailPolling()
    }

    private func renderLive(_ state: RelayAdminDeviceDetailState, animated: Bool) {
        live.section.accessoryView = state.canRefreshLive ? refreshButton : nil
        switch state.live {
        case .loading:
            live.applySkeleton(labels: ["Model", "iOS", "Battery", "Brightness"], animated: animated)
            live.section.footnote = nil
        case let .loaded(facts, staleSince):
            live.apply(facts, extra: [RCListGroupView.Item(id: "diagnostics", view: diagnosticsRow)], animated: animated)
            live.section.footnote = staleSince.map {
                "Showing info from \(RelayAdminFormat.relative(Int64($0.timeIntervalSince1970), now: Date())). The device did not answer the latest refresh."
            }
        case .notApproved, .revoked, .offline, .failed:
            let tone: AdminNoticeRow.Tone = if case .failed = state.live { .danger } else { .neutral }
            let hint: String? = if case let .failed(_, hint) = state.live { hint } else { nil }
            liveNotice.configure(text: state.live.message ?? "", tone: tone, hint: hint)
            live.applyNotice(liveNotice, animated: animated)
            live.section.footnote = nil
        }
    }

    private func renderActions(_ state: RelayAdminDeviceDetailState, device: RelayAdminDevice, animated: Bool) {
        let busy = admin.devices.hasPendingMutation(id: device.id)
        func item(_ action: RelayAdminDeviceDetailAction) -> RCListGroupView.Item {
            let running = mutation(for: action).map { admin.devices.isPending($0, id: device.id) } ?? false
            let opensScreen = action == .openRemote || action == .localAccess
            // Offered but blocked (approving an offline device): dimmed, with the reason in full.
            let reason = action.unavailableReason(for: device)
            let tone: RCIconTile.Tone = action.isDestructive ? .danger
                : (reason == nil && (action == .openRemote || action == .approve) ? .accent : .neutral)
            let content = RCListRow.Content(
                title: action.title,
                detail: reason ?? actionDetail(action, device: device),
                glyph: RelayAdminDeviceActions.glyph(for: action),
                tileTone: tone,
                trailing: running ? .badge(text: action.progressTitle, tone: .neutral, busy: true) : (opensScreen ? .chevron : .none),
                appearsEnabled: reason == nil && (!busy || running),
                detailLines: reason == nil ? 1 : 4
            )
            let row = actionRows[action] ?? makeActionRow(action, content: content)
            if row.content != content { row.configure(content, animated: animated) }
            row.isEnabled = !busy && reason == nil
            return RCListGroupView.Item(id: action.rawValue, view: row)
        }
        let regular = state.actions.filter { !$0.isDangerZone }
        let danger = state.actions.filter(\.isDangerZone)
        actionsSection.isHidden = regular.isEmpty
        actionsSection.setItems(regular.map(item), animated: animated && !actionsSection.isHidden)
        dangerSection.setItems(danger.map(item), animated: animated)
    }

    private func actionDetail(_ action: RelayAdminDeviceDetailAction, device: RelayAdminDevice) -> String? {
        switch action {
        case .openRemote: nil
        case .approve: "Lets it connect to the relay"
        case .localAccess: RelayAdminLocalAccessCopy.modeSummary(detail.localAccess.value)
        case .update:
            if let target = RelayAdminDeviceDisplay.updateTarget(for: device, status: admin.overview.value) {
                RelayAdminDeviceDisplay.version(of: device).map { "\($0) → \(target)" } ?? "Install \(target)"
            } else {
                "Install the relay’s latest release"
            }
        case .respring: "Closes every open app"
        case .revoke: "Disconnects and blocks it"
        case .delete: "Removes it from the relay"
        }
    }

    private func mutation(for action: RelayAdminDeviceDetailAction) -> RelayAdminDevicesStore.Mutation? {
        switch action {
        case .openRemote: nil
        case .approve: .approve
        case .localAccess: .localAccess
        case .update: .update
        case .respring: .respring
        case .revoke: .revoke
        case .delete: .delete
        }
    }

    private func makeActionRow(_ action: RelayAdminDeviceDetailAction, content: RCListRow.Content) -> RCListRow {
        let row = RCListRow(content: content)
        row.accessibilityIdentifier = "admin-device-action-\(action.rawValue)"
        row.onTap = { [weak self] in self?.run(action) }
        actionRows[action] = row
        return row
    }

    // MARK: Actions

    private func run(_ action: RelayAdminDeviceDetailAction) {
        guard let device, !admin.devices.hasPendingMutation(id: device.id) else { return }
        switch action {
        case .openRemote:
            open(.relayControl(deviceID: device.id))
        case .approve:
            Task { await actions.approve(device) }
        case .localAccess:
            actions.presentLocalAccess(device, detail: detail)
        case .update:
            Task {
                guard await actions.update(device) != nil else { return }
                updateRequestedAt = Date()
                updateDetailPolling()
                await detail.updateStatus.refresh()
            }
        case .respring:
            Task { await actions.respring(device) }
        case .revoke:
            Task { await actions.revoke(device) }
        case .delete:
            Task {
                guard await actions.delete(device) else { return }
                closesAfterDelete = true
                if self.device == nil { closeAfterDelete() }
            }
        }
    }

    /// The device is gone; return to where the user came from.
    private func closeAfterDelete() {
        closesAfterDelete = false
        guard let navigationController, navigationController.topViewController === self else { return }
        environment.router.pop()
    }

    private func openDiagnostics() {
        guard let navigationController else { return }
        if navigationController.topViewController is RelayAdminDeviceDiagnosticsViewController { return }
        let screen = RelayAdminDeviceDiagnosticsViewController(environment: environment, deviceID: deviceID, detail: detail)
        navigationController.pushViewController(screen, animated: true)
    }

    private func refreshLive() async {
        async let info: Void = detail.info.refresh()
        async let update: Void = detail.updateStatus.refresh()
        _ = await (info, update)
    }

    private func loadLocalAccessIfNeeded(_ device: RelayAdminDevice) {
        guard RelayAdminDeviceRules.canChangeLocalAccess(device), !detail.localAccess.hasLoaded,
              !detail.localAccess.state.isLoading, detail.localAccess.state.failure == nil else { return }
        Task { [detail] in await detail.localAccess.refreshIfStale(maxAge: 60) }
    }

    /// Refreshes this controller's signed `/api/controller/devices` list when
    /// Relay Admin shows an approved, online device that the controller list
    /// does not yet reflect (for example right after approval or an OTA update),
    /// so Open Remote appears and carries current `features`.
    ///
    /// Suppresses concurrent refreshes and avoids spinning within one admin
    /// snapshot, while retrying automatically on the next `admin.devices` poll
    /// if the previous refresh failed or returned stale data.
    private func syncControllerDevicesIfNeeded(for device: RelayAdminDevice) {
        guard RelayAdminDeviceRules.isReachable(device), device.compatible,
              environment.appModel.profile != nil else { return }
        let own = environment.appModel.devices.first { $0.id == device.id }
        let matches = own.map {
            $0.online == device.online &&
                $0.compatible == device.compatible &&
                $0.daemonVersion == device.daemonVersion &&
                Set($0.features) == Set(device.features)
        } ?? false
        if matches {
            lastControllerSyncKey = nil
            return
        }
        guard !isSyncingControllerDevices, !environment.appModel.isBusy else { return }
        let signature = "\(device.status.rawValue)|\(device.online)|\(device.compatible)|\(device.daemonVersion ?? "")|\(device.features.sorted().joined(separator: ","))"
        let key = ControllerDeviceSyncKey(loadedAt: admin.devices.loadedAt, signature: signature)
        guard lastControllerSyncKey != key else { return }
        lastControllerSyncKey = key
        isSyncingControllerDevices = true
        let appModel = environment.appModel
        Task { [weak self] in
            await appModel.refreshDevices(silent: true)
            self?.isSyncingControllerDevices = false
        }
    }

    /// Live info polls while the device can answer; update status polls
    /// while an update runs (and briefly after starting one).
    private func updateDetailPolling() {
        let reachable = device.map(RelayAdminDeviceRules.isReachable) ?? false
        if isOnScreen, reachable {
            if infoPolling == nil { infoPolling = detail.info.beginPolling() }
        } else {
            infoPolling?.end()
            infoPolling = nil
        }
        if let requested = updateRequestedAt, Date().timeIntervalSince(requested) > Self.updateStartGrace,
           !(state?.updateIsRunning ?? false) {
            updateRequestedAt = nil
        }
        let tracking = (state?.updateIsRunning ?? false) || updateRequestedAt != nil
        if isOnScreen, reachable, tracking {
            if updatePolling == nil { updatePolling = detail.updateStatus.beginPolling() }
        } else {
            updatePolling?.end()
            updatePolling = nil
        }
        if isOnScreen, reachable, !detail.updateStatus.hasLoaded, !detail.updateStatus.state.isLoading, detail.updateStatus.state.failure == nil {
            Task { [detail] in await detail.updateStatus.refreshIfStale(maxAge: 60) }
        }
    }

    // MARK: Layout

    override func columnItems() -> [ColumnItem] {
        var items = [ColumnItem(view: badges, column: .leading), ColumnItem(view: live.section, column: .leading)]
        if !actionsSection.isHidden { items.append(ColumnItem(view: actionsSection, column: .trailing)) }
        if state?.lastUpdate != nil { items.append(ColumnItem(view: lastUpdate.section, column: .leading)) }
        items += [ColumnItem(view: record.section, column: .leading), ColumnItem(view: compatibility.section, column: .leading),
                  ColumnItem(view: dangerSection, column: .trailing)]
        return items
    }
}
