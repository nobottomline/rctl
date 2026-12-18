import RctlClient
import UIKit

/// One controller: its access, permissions, reported device and condition,
/// network and identity, recent activity, and the commands for its state.
/// Wide regular layouts put the facts on the left and the commands and
/// activity on the right.
@MainActor
final class RelayAdminControllerDetailViewController: AdminSectionViewController {
    let controllerID: String
    private lazy var actions = RelayAdminControllerActions(host: self)

    private let badges = RelayAdminControllerBadgeStrip()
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
    private let activityMessage = RelayAdminControllerMessageRow()

    private var actionRows: [RelayAdminControllerAction: RCListRow] = [:]
    private var factRows: [String: RCKeyValueRow] = [:]
    private var activityRows: [Int64: RCListRow] = [:]
    private var state: RelayAdminControllerDetailState?
    private var isWide = false

    static let twoColumnMinimumWidth: CGFloat = 860
    /// Local override point until the section base offers a wider regular
    /// column (planned at about 960 pt); then this screen should use it.
    static let twoColumnMaximumWidth: CGFloat = 960
    static let columnGap: CGFloat = RCSpace.xxxl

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
            badges.configure(next.badges, animated: animated)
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
                activityMessage.text = failure.message
                setActivityItems([RCListGroupView.Item(id: "message", view: activityMessage)], animated: animated)
            } else if !activity.group.isTargetPlaceholder {
                activity.showPlaceholder(rows: 2, animated: false)
            }
            return
        }
        let context = RelayAdminActivityFormat.Context(controllers: admin.controllers.value ?? [])
        let entries = RelayAdminControllerDetailState.activity(for: controllerID, entries: feed.entries, context: context, now: now)
        guard !entries.isEmpty else {
            activityMessage.text = "No recent activity for this controller."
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
                if await actions.delete(controller) { environment.router.pop() }
            }
        default:
            actions.run(action, for: controller)
        }
    }

    // MARK: Layout

    /// Two columns on wide regular layouts. The base lays content out in the
    /// 620 pt reading column; this screen widens the title and content to the
    /// wide column so facts and commands sit side by side.
    private func wideColumn() -> (x: CGFloat, width: CGFloat)? {
        guard traitCollection.horizontalSizeClass == .regular else { return nil }
        let safe = view.safeAreaInsets
        let available = view.bounds.width - safe.left - safe.right - RCLayout.gutter * 2
        guard available >= Self.twoColumnMinimumWidth else { return nil }
        let width = min(available, Self.twoColumnMaximumWidth)
        return (safe.left + RCLayout.gutter + floor((available - width) / 2), width)
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        let wide = wideColumn()
        isWide = wide != nil
        let column = wide?.width ?? RCLayout.maxContentWidth
        if topBar.contentColumnWidth != column { topBar.contentColumnWidth = column }
    }

    private struct Frames {
        var frames: [ObjectIdentifier: CGRect] = [:]
        var height: CGFloat = 0
    }

    private func frames(width: CGFloat) -> Frames {
        var result = Frames()
        func height(_ view: UIView, _ width: CGFloat) -> CGFloat {
            ceil(view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
        }
        func stack(_ views: [UIView], x: CGFloat, y: CGFloat, width: CGFloat) -> CGFloat {
            var y = y
            var first = true
            for view in views where !view.isHidden {
                if !first { y += view === danger ? RCSpace.xl : RCSpace.xxl }
                first = false
                let h = height(view, width)
                result.frames[ObjectIdentifier(view)] = CGRect(x: x, y: y, width: width, height: h)
                y += h
            }
            return y
        }
        let badgeHeight = height(badges, width)
        result.frames[ObjectIdentifier(badges)] = CGRect(x: 0, y: 0, width: width, height: badgeHeight)
        let top = badgeHeight + RCSpace.xl
        let facts: [UIView] = [access, permissions, device, capabilities, condition, network, identity]
        if isWide {
            let side = min(420, max(320, floor(width * 0.38)))
            let main = width - side - Self.columnGap
            let left = stack(facts, x: 0, y: top, width: main)
            let right = stack([manage, danger, activity], x: main + Self.columnGap, y: top, width: side)
            result.height = max(left, right)
        } else {
            result.height = stack([manage, danger] + facts + [activity], x: 0, y: top, width: width)
        }
        return result
    }

    private func effectiveWidth(_ width: CGFloat) -> CGFloat {
        wideColumn()?.width ?? width
    }

    override func contentHeight(forWidth width: CGFloat) -> CGFloat {
        frames(width: effectiveWidth(width)).height
    }

    override func layoutContent(width: CGFloat) {
        let wide = wideColumn()
        let width = wide?.width ?? width
        if let wide {
            largeTitle.frame = CGRect(x: wide.x, y: largeTitle.frame.minY, width: wide.width, height: largeTitle.frame.height)
            contentView.frame = CGRect(x: wide.x, y: contentView.frame.minY, width: wide.width, height: contentView.frame.height)
        }
        let frames = frames(width: width)
        let rtl = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        for view in sections {
            guard let frame = frames.frames[ObjectIdentifier(view)] else { continue }
            view.frame = rtl ? CGRect(x: width - frame.maxX, y: frame.minY, width: frame.width, height: frame.height) : frame
            view.layoutIfNeeded()
        }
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
