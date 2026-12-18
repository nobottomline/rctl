import RctlClient
import UIKit

/// Devices: every device the relay knows, grouped by approval, with notices
/// for pending approvals and protocol problems. A row opens the device's
/// administration detail; its menu (long press, or VoiceOver actions) holds
/// the browser admin's device actions.
///
/// Rows, groups and notices are long-lived views keyed by id; each render
/// diffs the store's latest value into them.
@MainActor
final class RelayAdminDevicesViewController: AdminSectionViewController {
    private var banners: [RelayAdminDevicesBanner.Kind: RCCallout] = [:]
    private var bannerOrder: [RelayAdminDevicesBanner.Kind] = []
    private var groupSections: [RelayAdminDeviceRowState.Group: RCSection] = [:]
    private var groupOrder: [RelayAdminDeviceRowState.Group] = []
    private var rows: [String: RCListRow] = [:]
    private var accessibilityActionNames: [String: [String]] = [:]
    private var state: RelayAdminDevicesState?
    private var renderedPending: Set<String> = []
#if DEBUG
    /// Lets tests and screenshots open a row's menu without a long press.
    private(set) var contextMenus: [String: RCContextMenuInteraction] = [:]
#endif

    private var actions: RelayAdminDeviceActions { RelayAdminDeviceActions(host: self) }

    init(environment: AppEnvironment, presentation: Presentation) {
        super.init(environment: environment, route: .relayAdminSection(.devices), section: .devices,
                   title: RelayAdminSection.devices.title, presentation: presentation)
    }

    /// The relay status carries the update targets that decide "Update available".
    override var observedStores: [any RelayAdminStoring] { [admin.devices, admin.overview] }

    override func contentPhase() -> AdminContentPhase {
        .from(admin.devices.state, empty: AdminEmptyState(
            glyph: .tabletSmartphone, title: "No devices yet",
            message: "Download a private package from Enrollment and install it to see the device appear here."
        )) { $0.isEmpty }
    }

    override func staleResourceDate() -> Date? {
        admin.devices.state.failure != nil ? admin.devices.loadedAt : nil
    }

    override func renderContent(animated: Bool) {
        guard let devices = admin.devices.value else { return }
        let status = admin.overview.value
        let next = RelayAdminDevicesState(devices: devices, status: status, now: Date())
        let pending = admin.devices.pendingMutations
        guard next != state || pending != renderedPending else { return }
        state = next
        renderedPending = pending
        applyBanners(next.banners)
        applyGroups(next.groups, devices: devices, status: status, animated: animated)
    }

    // MARK: Banners

    private func applyBanners(_ next: [RelayAdminDevicesBanner]) {
        bannerOrder = next.map(\.kind)
        for banner in next {
            let callout = banners[banner.kind] ?? makeBanner(banner.kind)
            callout.text = banner.text
            callout.tone = banner.tone.calloutTone
            callout.isHidden = false
        }
        for (kind, callout) in banners where !bannerOrder.contains(kind) {
            callout.isHidden = true
        }
    }

    private func makeBanner(_ kind: RelayAdminDevicesBanner.Kind) -> RCCallout {
        let glyph: RCIconGlyph = switch kind {
        case .pending: .shieldAlert
        case .incompatible, .legacy: .triangleAlert
        }
        let callout = RCCallout(text: "", icon: glyph, tone: .neutral)
        callout.accessibilityIdentifier = "admin-devices-banner-\(kind.rawValue)"
        banners[kind] = callout
        contentView.addSubview(callout)
        return callout
    }

    // MARK: Groups

    private func applyGroups(_ groups: [RelayAdminDevicesGroupState], devices: [RelayAdminDevice], status: RelayAdminStatus?, animated: Bool) {
        let byID = Dictionary(devices.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        groupOrder = groups.map(\.group)
        var live: Set<String> = []
        for group in groups {
            let section = groupSections[group.group] ?? makeSection(group.group)
            section.title = group.title
            section.subtitle = group.subtitle
            section.isHidden = false
            let items = group.rows.compactMap { rowState -> RCListGroupView.Item? in
                guard let device = byID[rowState.id] else { return nil }
                live.insert(rowState.id)
                let row = configuredRow(rowState, device: device, status: status, animated: animated)
                return RCListGroupView.Item(id: rowState.id, view: row)
            }
            section.setItems(items, animated: animated)
        }
        for (group, section) in groupSections where !groupOrder.contains(group) {
            section.setItems([], animated: false)
            section.isHidden = true
        }
        for id in rows.keys where !live.contains(id) {
            rows[id] = nil
            accessibilityActionNames[id] = nil
#if DEBUG
            contextMenus[id] = nil
#endif
        }
    }

    private func makeSection(_ group: RelayAdminDeviceRowState.Group) -> RCSection {
        let section = RCSection(title: "")
        section.accessibilityIdentifier = "admin-devices-group-\(group.rawValue)"
        section.onHeightChange = { [weak self] _ in self?.setNeedsContentLayout(animated: UIView.inheritedAnimationDuration > 0) }
        groupSections[group] = section
        contentView.addSubview(section)
        return section
    }

    private func configuredRow(_ rowState: RelayAdminDeviceRowState, device: RelayAdminDevice, status: RelayAdminStatus?, animated: Bool) -> RCListRow {
        let busy = admin.devices.hasPendingMutation(id: device.id)
        let content = RCListRow.Content(
            title: rowState.name,
            detail: rowState.detail,
            detailAccessory: rowState.detailAccessory,
            glyph: .tabletSmartphone,
            tileTone: rowState.group == .approved && rowState.isOnline && device.compatible ? .accent : .neutral,
            trailing: .badgeAndChevron(text: rowState.badge.text, tone: rowState.badge.tone.badgeTone, busy: busy),
            appearsEnabled: rowState.appearsEnabled
        )
        let row: RCListRow
        if let existing = rows[device.id] {
            row = existing
            if row.content != content { row.configure(content, animated: animated) }
        } else {
            row = RCListRow(content: content)
            row.accessibilityIdentifier = "admin-device-\(device.id)"
            row.accessibilityHintText = "Opens device details. Actions are available in the menu."
            let id = device.id
            row.onTap = { [weak self] in self?.open(.relayAdminDevice(id: id)) }
            let menu = RCContextMenuInteraction { [weak self] in self?.menu(forDeviceID: id) }
            menu.attach(to: row)
#if DEBUG
            contextMenus[id] = menu
#endif
            rows[id] = row
        }
        // VoiceOver offers each action directly instead of a generic "Show menu".
        let customActions = actions.accessibilityActions(for: device, status: status) { [weak self] in
            self?.open(.relayAdminDevice(id: device.id))
        }
        let names = customActions.map(\.name)
        if accessibilityActionNames[device.id] != names {
            accessibilityActionNames[device.id] = names
            row.accessibilityCustomActions = customActions
        }
        return row
    }

    private func menu(forDeviceID id: String) -> [RCMenuSection]? {
        guard let device = admin.devices.device(id: id) else { return nil }
        return actions.menu(for: device, status: admin.overview.value) { [weak self] in
            self?.open(.relayAdminDevice(id: id))
        }
    }

    // MARK: Layout

    private var visibleBanners: [RCCallout] { bannerOrder.compactMap { banners[$0] } }
    private var visibleSections: [RCSection] { groupOrder.compactMap { groupSections[$0] } }

    override func contentHeight(forWidth width: CGFloat) -> CGFloat {
        layout(width: width, apply: false)
    }

    override func layoutContent(width: CGFloat) {
        layout(width: width, apply: true)
    }

    @discardableResult
    private func layout(width: CGFloat, apply: Bool) -> CGFloat {
        let fit = CGSize(width: width, height: .greatestFiniteMagnitude)
        var y: CGFloat = 0
        let bannerViews = visibleBanners
        for banner in bannerViews {
            let height = ceil(banner.sizeThatFits(fit).height)
            if apply { banner.frame = CGRect(x: 0, y: y, width: width, height: height) }
            y += height + RCSpace.md
        }
        if !bannerViews.isEmpty { y += RCSpace.md }
        let sections = visibleSections
        for (index, section) in sections.enumerated() {
            let height = ceil(section.sizeThatFits(fit).height)
            if apply {
                section.frame = CGRect(x: 0, y: y, width: width, height: height)
                section.layoutIfNeeded()
            }
            y += height + (index == sections.count - 1 ? 0 : RCSpace.xxl)
        }
        return y
    }
}
