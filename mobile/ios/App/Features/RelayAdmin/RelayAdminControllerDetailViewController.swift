import RctlClient
import UIKit

/// One controller: its access, permissions, reported device and condition,
/// network and identity, recent activity, and the commands for its state.
/// Wide regular layouts put the facts on the left and the commands and
/// activity on the right.
@MainActor
final class RelayAdminControllerDetailViewController: AdminColumnsSectionViewController {
    let controllerID: String
    private lazy var actions = RelayAdminControllerActions(host: self)

    private let badges = AdminBadgeStripView()
    private let manage = RCSection(title: "Manage")
    private let danger = RCListGroupView()
    private let access = RCSection(title: "Access")
    private let permissions = RCSection(title: "Permissions")
    private let permissionChips = RelayAdminControllerChipFlowView()
    private let device = RCSection(title: "Device")
    private let capabilities = RCSection(title: "App capabilities")
    private let capabilityChips = RelayAdminControllerChipFlowView()
    private let condition = RCSection(title: "Last reported condition")
    private let network = RCSection(title: "Network")
    private let identity = RCSection(title: "Identity")
    private let activity = RCSection(title: "Recent activity · this controller")
    private let activityMessage = AdminNoticeRow()

    private var actionRows: [RelayAdminControllerAction: RCListRow] = [:]
    private var factRows: [String: RCKeyValueRow] = [:]
    private var activityRows: [Int64: RCListRow] = [:]
    private var state: RelayAdminControllerDetailState?

    init(environment: AppEnvironment, controllerID: String) {
        self.controllerID = controllerID
        let name = environment.relayAdmin.controllers.controller(id: controllerID)?.name ?? "Controller"
        super.init(environment: environment, route: .relayAdminController(id: controllerID), section: nil, title: name, presentation: .pushed)
    }

    override var observedStores: [any RelayAdminStoring] { [admin.controllers, admin.activity] }

    private var sections: [UIView] {
        [badges, manage, danger, access, permissions, device, capabilities, condition, network, identity, activity]
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // Disconnecting this phone runs on the app model; its progress disables the commands.
        renderer.observe(environment.appModel)
        for section in [manage, access, permissions, device, capabilities, condition, network, identity, activity] {
            section.onHeightChange = { [weak self] _ in self?.setNeedsContentLayout(animated: UIView.inheritedAnimationDuration > 0) }
        }
        danger.onHeightChange = { [weak self] _ in self?.setNeedsContentLayout(animated: UIView.inheritedAnimationDuration > 0) }
        for section in [access, device, condition, network, identity] { section.group.separatorInset = 12 }
        activity.group.separatorInset = 12
        permissions.setItems([RCListGroupView.Item(id: "chips", view: permissionChips)], animated: false)
        capabilities.setItems([RCListGroupView.Item(id: "chips", view: capabilityChips)], animated: false)
        badges.accessibilityIdentifier = "admin-controller-badges"
        permissionChips.accessibilityIdentifier = "admin-controller-permissions"
        activity.accessibilityIdentifier = "admin-controller-activity"
        sections.forEach(contentView.addSubview)
    }

    override func contentPhase() -> AdminContentPhase {
        if admin.controllers.hasLoaded, admin.controllers.controller(id: controllerID) == nil {
            return .empty(AdminEmptyState(glyph: .smartphone, title: "Controller removed",
                                          message: "This controller is no longer on the relay."))
        }
        return .from(admin.controllers.state)
    }

    override func staleResourceDate() -> Date? {
        admin.controllers.state.failure != nil ? admin.controllers.loadedAt : nil
    }

    // MARK: Render

    override func renderContent(animated: Bool) {
        guard let controller = admin.controllers.controller(id: controllerID) else { return }
        let isCurrent = admin.controllers.isCurrentController(controllerID)
        let now = Date()
        let next = RelayAdminControllerDetailState(controller: controller, isCurrent: isCurrent, now: now)
        setScreenTitle(next.name)
        largeTitle.subtitle = next.deviceLine
        if next != state {
            state = next
            badges.configure(next.badges.map { AdminBadgeStripView.Badge(text: $0.text, tone: RelayAdminControllerStyle.badgeTone($0.tone)) },
                             animated: animated)
            renderActions(next, controller: controller, animated: animated)
            apply(next.access, to: access, prefix: "access", animated: animated)
            permissionChips.configure(next.permissions)
            permissions.setFootnote(controller.hasRelayAdmin ? "Administer relay is managed in the browser admin." : nil, animated: animated)
            device.isHidden = next.device == nil
            device.subtitle = next.deviceReported
            apply(next.device ?? [], to: device, prefix: "device", animated: animated)
            capabilities.isHidden = next.capabilities.isEmpty
            capabilityChips.configure(next.capabilities.map {
                RelayAdminControllerPermissionChip(id: $0, label: $0, isElevated: false, isUnrecognized: false)
            })
            condition.isHidden = next.condition == nil
            condition.subtitle = next.conditionCaption
            apply(next.condition ?? [], to: condition, prefix: "condition", animated: animated)
            apply(next.network, to: network, prefix: "network", animated: animated)
            apply(next.identity, to: identity, prefix: "identity", animated: animated)
        }
        renderBusy(controller)
        renderActivity(now: now, animated: animated)
    }

    private func renderActions(_ state: RelayAdminControllerDetailState, controller: RelayAdminController, animated: Bool) {
        let regular = state.actions.filter { !$0.isDestructive }
        let destructive = state.actions.filter(\.isDestructive)
        manage.isHidden = regular.isEmpty
        manage.setItems(regular.map { RCListGroupView.Item(id: "\($0)", view: actionRow($0, state: state, controller: controller, animated: animated)) },
                        animated: animated)
        manage.setFootnote(state.permissionsNote, animated: animated)
        danger.isHidden = destructive.isEmpty
        danger.setItems(destructive.map { RCListGroupView.Item(id: "\($0)", view: actionRow($0, state: state, controller: controller, animated: animated)) },
                        animated: animated)
    }

    private func actionRow(_ action: RelayAdminControllerAction, state: RelayAdminControllerDetailState,
                           controller: RelayAdminController, animated: Bool) -> RCListRow {
        let detail: String? = switch action {
        case .editPermissions: state.canEditPermissions ? RelayAdminFormat.plural(state.permissions.count, "permission") + " granted" : "Unavailable on this relay"
        case .disconnectThisPhone: "Signs out and forgets this relay"
        default: nil
        }
        let content = RCListRow.Content(
            title: action.title,
            detail: detail,
            glyph: RelayAdminControllerActions.glyph(action),
            tileTone: action.isDestructive ? .danger : .neutral,
            trailing: action == .editPermissions ? .chevron : .none,
            appearsEnabled: action != .editPermissions || state.canEditPermissions
        )
        let row: RCListRow
        if let existing = actionRows[action] {
            row = existing
            if row.content != content { row.configure(content, animated: animated) }
        } else {
            row = RCListRow(content: content)
            row.accessibilityIdentifier = "admin-controller-action-\(Self.identifier(action))"
            row.onTap = { [weak self] in self?.perform(action) }
            actionRows[action] = row
        }
        row.accessibilityHintText = action == .editPermissions && !state.canEditPermissions ? state.permissionsNote : nil
        return row
    }

    private static func identifier(_ action: RelayAdminControllerAction) -> String {
        switch action {
        case .viewDetails: "details"
        case .editPermissions: "permissions"
        case .rename: "rename"
        case .revoke: "revoke"
        case .disconnectThisPhone: "disconnect"
        case .delete: "delete"
        }
    }

    /// Shows progress on the row whose command is running.
    private func renderBusy(_ controller: RelayAdminController) {
        let pending = admin.controllers.pendingMutations
        for (action, row) in actionRows {
            let key: String? = switch action {
            case .rename: "rename:\(controller.id)"
            case .revoke: "revoke:\(controller.id)"
            case .delete: "delete:\(controller.id)"
            case .editPermissions: "permissions:\(controller.id)"
            default: nil
            }
            row.isEnabled = !(key.map(pending.contains) ?? false) && !environment.appModel.isRevoking
        }
    }

    private func apply(_ facts: [RelayAdminControllerFact], to section: RCSection, prefix: String, animated: Bool) {
        let items = facts.map { fact -> RCListGroupView.Item in
            let key = "\(prefix).\(fact.label)"
            let row = factRows[key] ?? {
                let row = RCKeyValueRow(content: RCKeyValueRow.Content(label: fact.label))
                row.accessibilityIdentifier = "admin-controller-fact-\(prefix)-\(fact.label.lowercased().replacingOccurrences(of: " ", with: "-"))"
                factRows[key] = row
                return row
            }()
            let tone: RCKeyValueRow.Tone = switch fact.tone {
            case .primary: .primary
            case .secondary: .secondary
            case .danger: .danger
            }
            let content = RCKeyValueRow.Content(label: fact.label, value: fact.value, valueIsMonospaced: fact.isMonospaced, tone: tone,
                                                isCopyable: fact.isCopyable)
            if row.content != content { row.configure(content, animated: animated) }
            if let copy = fact.copyValue, (row.pasteboard as? RelayAdminControllerFullValuePasteboard)?.value != copy {
                // The row shows a shortened value; the copy is the full one.
                row.pasteboard = RelayAdminControllerFullValuePasteboard(value: copy)
            }
            return RCListGroupView.Item(id: key, view: row)
        }
        if section.group.isTargetPlaceholder || section.group.targetItemIDs != items.map(\.id) {
            section.setItems(items, animated: animated)
        }
    }

    private func renderActivity(now: Date, animated: Bool) {
        let store = admin.activity
        guard let feed = store.value else {
            if let failure = store.state.failure {
                activityMessage.configure(text: failure.message, tone: .danger, hint: failure.accessibilityHint)
                setActivityItems([RCListGroupView.Item(id: "message", view: activityMessage)], animated: animated)
            } else if !activity.group.isTargetPlaceholder {
                activity.showPlaceholder(rows: 2, animated: false)
            }
            return
        }
        let context = RelayAdminActivityFormat.Context(controllers: admin.controllers.value)
        let entries = RelayAdminControllerDetailState.activity(for: controllerID, entries: feed.entries, context: context, now: now)
        guard !entries.isEmpty else {
            activityMessage.configure(text: "No recent activity for this controller.")
            setActivityItems([RCListGroupView.Item(id: "message", view: activityMessage)], animated: animated)
            return
        }
        let items = entries.map { entry -> RCListGroupView.Item in
            let content = RCListRow.Content(title: entry.title, detail: entry.actor, trailing: .caption(entry.time))
            let row = activityRows[entry.id] ?? {
                let row = RCListRow(content: content)
                row.isUserInteractionEnabled = false
                row.accessibilityTraits = .staticText
                activityRows[entry.id] = row
                return row
            }()
            if row.content != content { row.configure(content, animated: animated) }
            return RCListGroupView.Item(id: String(entry.id), view: row)
        }
        let keep = Set(entries.map(\.id))
        for id in activityRows.keys where !keep.contains(id) { activityRows[id] = nil }
        setActivityItems(items, animated: animated)
    }

    private func setActivityItems(_ items: [RCListGroupView.Item], animated: Bool) {
        guard activity.group.isTargetPlaceholder || activity.group.targetItemIDs != items.map(\.id) else { return }
        activity.setItems(items, transition: activity.group.isTargetPlaceholder && animated ? .replace : animated ? .rows : .none)
    }

    // MARK: Commands

    private func perform(_ action: RelayAdminControllerAction) {
        guard let controller = admin.controllers.controller(id: controllerID) else { return }
        switch action {
        case .delete:
            Task {
                // Only when this screen is still on top: another one pushed meanwhile stays.
                if await actions.delete(controller), navigationController?.topViewController === self { environment.router.pop() }
            }
        default:
            actions.run(action, for: controller)
        }
    }

    // MARK: Layout

    /// Facts on the left, commands and activity in a narrower right column.
    override var twoColumnMinimumWidth: CGFloat { 860 }
    override var leadingFraction: CGFloat { 0.6 }
    override var columnGap: CGFloat { RCSpace.xxxl }

    override func columnItems() -> [ColumnItem] {
        let facts: [UIView] = [access, permissions, device, capabilities, condition, network, identity].filter { !$0.isHidden }
        let commands: [UIView] = [manage, danger].filter { !$0.isHidden }
        // The first section under the badges sits closer; Danger hugs Manage.
        func items(_ views: [UIView], column: Column) -> [ColumnItem] {
            views.enumerated().map { index, view in
                ColumnItem(view: view, column: column, spacing: index == 0 || view === danger ? RCSpace.xl : Self.sectionGap)
            }
        }
        let header = ColumnItem(view: badges, column: .full)
        if isShowingTwoColumns {
            return [header] + items(facts, column: .leading) + items(commands + [activity], column: .trailing)
        }
        return [header] + items(commands + facts + [activity], column: .leading)
    }
}

/// Writes a fixed full value whatever the row passes, for rows that show a
/// shortened form (key fingerprints). Still local-only and expiring.
@MainActor
private final class RelayAdminControllerFullValuePasteboard: RCPasteboardWriting {
    let value: String

    init(value: String) {
        self.value = value
    }

    func setExpiringLocalString(_ value: String, expirationDate: Date) {
        RCSystemPasteboard.shared.setExpiringLocalString(self.value, expirationDate: expirationDate)
    }
}
