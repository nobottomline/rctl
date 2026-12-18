import RctlClient
import UIKit

/// Native controllers paired with the relay: Authorized and Revoked lists,
/// row menus, Clear history, and Pair controller in the top bar. Selecting a
/// controller opens its detail.
@MainActor
final class RelayAdminControllersViewController: AdminSectionViewController {
    private lazy var actions = RelayAdminControllerActions(host: self)
    private lazy var pairButton: RCIconButton = {
        let button = RCIconButton(icon: .plus, variant: .primary, accessibilityLabel: "Pair controller")
        button.accessibilityIdentifier = "admin-pair-controller"
        button.onTap = { [weak self] in self?.openPairing() }
        return button
    }()

    private var segments: RCSegmentedControl?
    private var segmentTitles: [String] = []
    private let infoButton = RCIconButton(icon: .info, variant: .ghost, diameter: 36, iconSize: 18, accessibilityLabel: "About presence")
    private let list = RCListGroupView()
    private let emptyRow = RelayAdminControllerMessageRow()
    private let footnote = RCLabel(style: .footnote, color: RCColor.textTertiary, lines: 0)
    private let clearButton = RCButton(title: "Clear history", icon: .trash2, variant: .secondary, size: .small)

    private var rows: [String: RelayAdminControllerRowView] = [:]
    private var segment: RelayAdminControllerSegment?
    private var state: RelayAdminControllersListState?

    init(environment: AppEnvironment, presentation: Presentation) {
        super.init(environment: environment, route: .relayAdminSection(.controllers), section: .controllers,
                   title: RelayAdminSection.controllers.title, presentation: presentation)
    }

    override var observedStores: [any RelayAdminStoring] { [admin.controllers, admin.overview] }
    override var pollingStores: [any RelayAdminStoring] { [admin.controllers] }

    override func viewDidLoad() {
        super.viewDidLoad()
        infoButton.accessibilityIdentifier = "admin-controllers-presence-info"
        infoButton.onTap = { [weak self] in self?.explainPresence() }
        list.separatorInset = RCListRow.insets.left + RCListRow.tileSide + RCSpace.md
        list.onHeightChange = { [weak self] _ in self?.setNeedsContentLayout(animated: UIView.inheritedAnimationDuration > 0) }
        list.accessibilityIdentifier = "admin-controllers-list"
        footnote.accessibilityIdentifier = "admin-controllers-footnote"
        clearButton.accessibilityIdentifier = "admin-controllers-clear-history"
        clearButton.onTap = { [weak self] in
            guard let self, let count = self.state?.revoked.count else { return }
            Task { await self.actions.clearHistory(count: count) }
        }
        [infoButton, list, footnote, clearButton].forEach(contentView.addSubview)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // Only for the retention window in the Revoked footnote.
        Task { [admin] in await admin.overview.refreshIfStale(maxAge: 300) }
    }

    override func topBarActions() -> [UIView] { [pairButton] }

    override func contentPhase() -> AdminContentPhase {
        .from(admin.controllers.state, empty: AdminEmptyState(
            glyph: .smartphone, title: "No native controllers paired",
            message: "Pair a controller to use this relay from another phone or tablet."
        )) { $0.isEmpty }
    }

    override func staleResourceDate() -> Date? {
        admin.controllers.state.failure != nil ? admin.controllers.loadedAt : nil
    }

    // MARK: Render

    override func renderContent(animated: Bool) {
        let store = admin.controllers
        guard let controllers = store.value else {
            largeTitle.subtitle = nil
            return
        }
        let next = RelayAdminControllersListState(controllers: controllers, currentControllerID: store.service.currentControllerID, now: Date())
        let previousSegment = segment
        let segment = self.segment ?? next.initialSegment
        self.segment = segment
        state = next
        largeTitle.subtitle = next.summary
        applySegments(next, selected: segment)

        let models = next.rows(for: segment)
        var items = models.map { model -> RCListGroupView.Item in
            RCListGroupView.Item(id: model.id, view: row(for: model, pending: store.pendingMutations, animated: animated))
        }
        let keep = Set(next.authorized.map(\.id) + next.revoked.map(\.id))
        for id in rows.keys where !keep.contains(id) { rows[id] = nil }
        if let message = next.emptyMessage(for: segment) {
            emptyRow.text = message
            items = [RCListGroupView.Item(id: "empty-\(segment.rawValue)", view: emptyRow)]
        }
        let switching = previousSegment != nil && previousSegment != segment
        if list.isTargetPlaceholder || list.targetItemIDs != items.map(\.id) {
            list.setItems(items, transition: !animated ? .none : switching ? .replace : .rows)
        }

        let showsHistory = segment == .revoked
        footnote.text = RelayAdminControllersListState.revokedFootnote(retentionSeconds: admin.overview.value?.historyRetentionSeconds)
        footnote.isHidden = !showsHistory
        clearButton.isHidden = !showsHistory || next.revoked.isEmpty
        clearButton.isEnabled = !store.isPending("clear-history")
        clearButton.setLoading(store.isPending("clear-history"), animated: animated)
    }

    private func applySegments(_ state: RelayAdminControllersListState, selected: RelayAdminControllerSegment) {
        let titles = RelayAdminControllerSegment.allCases.map(state.segmentTitle)
        if titles != segmentTitles || segments == nil {
            // The control has no API to retitle a segment; counts change only after
            // a mutation or a refresh that changed the lists, so swapping is rare.
            let control = RCSegmentedControl(items: titles.map { RCSegmentedControl.Item(title: $0) }, selectedIndex: selected.rawValue)
            // Start where the old one was, so the swap never animates in from the corner.
            if let previous = segments { control.frame = previous.frame }
            segments?.removeFromSuperview()
            control.accessibilityIdentifier = "admin-controllers-segments"
            control.onChange = { [weak self] index in self?.selectSegment(index) }
            contentView.addSubview(control)
            segments = control
            segmentTitles = titles
        } else if segments?.selectedIndex != selected.rawValue {
            segments?.setSelectedIndex(selected.rawValue, animated: false)
        }
    }

    private func selectSegment(_ index: Int) {
        guard let next = RelayAdminControllerSegment(rawValue: index), next != segment else { return }
        segment = next
        renderer.setNeedsRender()
    }

    private func row(for model: RelayAdminControllerRow, pending: Set<String>, animated: Bool) -> RelayAdminControllerRowView {
        let busy = ["rename", "revoke", "delete"].contains { pending.contains("\($0):\(model.id)") }
        let content = RelayAdminControllerRowView.Content(
            title: model.title,
            detail: model.detail,
            meta: model.meta,
            glyph: model.isTablet ? .tablet : .smartphone,
            tileTone: model.isActive ? .accent : .neutral,
            badge: model.badge.text,
            badgeTone: RelayAdminControllerStyle.badgeTone(model.badge.tone),
            isBusy: busy
        )
        let row: RelayAdminControllerRowView
        if let existing = rows[model.id] {
            row = existing
            row.configure(content, animated: animated)
        } else {
            row = RelayAdminControllerRowView(content: content)
            let id = model.id
            row.onTap = { [weak self] in self?.open(.relayAdminController(id: id)) }
            row.accessibilityIdentifier = "admin-controller-\(id)"
            row.accessibilityHintText = "Opens controller details"
            let more = RCIconButton(icon: .ellipsis, variant: .ghost, diameter: 32, iconSize: 18, accessibilityLabel: "More actions")
            more.accessibilityIdentifier = "admin-controller-menu-\(id)"
            RCMenu.attach(to: more, alignment: .trailing) { [weak self] in self?.menu(forControllerID: id) ?? [] }
            row.trailingView = more
            RCContextMenuInteraction { [weak self] in
                guard let sections = self?.menu(forControllerID: id), !sections.isEmpty else { return nil }
                return sections
            }.attach(to: row)
            rows[model.id] = row
        }
        row.trailingView?.accessibilityLabel = "More actions for \(model.title)"
        row.accessibilityCustomActions = model.actions.filter { $0 != .viewDetails }.map { action in
            let id = model.id
            return UIAccessibilityCustomAction(name: action.title) { [weak self] _ in
                guard let self, let controller = self.admin.controllers.controller(id: id) else { return false }
                self.actions.run(action, for: controller)
                return true
            }
        }
        return row
    }

    private func menu(forControllerID id: String) -> [RCMenuSection] {
        guard let controller = admin.controllers.controller(id: id) else { return [] }
        let isCurrent = admin.controllers.isCurrentController(id)
        return actions.menu(for: controller, actions: RelayAdminControllerAction.menu(for: controller, isCurrent: isCurrent))
    }

    // MARK: Actions

    private func openPairing() {
        RelayAdminControllerActions.push(RelayAdminPairingFormViewController(environment: environment), from: self)
    }

    private func explainPresence() {
        RCDialog.present(
            title: "Presence",
            message: RelayAdminControllersListState.presenceExplanation + "\n\n" + RelayAdminControllersListState.sessionsExplanation,
            icon: .info,
            tone: .neutral,
            actions: [RCDialogAction("OK", style: .primary)],
            from: self
        )
    }

    // MARK: Layout

    private struct Frames {
        var segments: CGRect = .zero
        var info: CGRect = .zero
        var list: CGRect = .zero
        var footnote: CGRect = .zero
        var clear: CGRect = .zero
        var height: CGFloat = 0
    }

    private func frames(width: CGFloat) -> Frames {
        var frames = Frames()
        let infoSide = RCLayout.minimumHitTarget
        let segmentsWidth = min(max(0, width - infoSide - RCSpace.sm), 420)
        let segmentsHeight = segments?.sizeThatFits(CGSize(width: segmentsWidth, height: .greatestFiniteMagnitude)).height ?? 0
        let rowHeight = max(segmentsHeight, infoSide)
        frames.segments = CGRect(x: 0, y: (rowHeight - segmentsHeight) / 2, width: segmentsWidth, height: segmentsHeight)
        frames.info = CGRect(x: width - infoSide, y: (rowHeight - infoSide) / 2, width: infoSide, height: infoSide)
        var y = rowHeight + RCSpace.md
        let fit = CGSize(width: width, height: .greatestFiniteMagnitude)
        frames.list = CGRect(x: 0, y: y, width: width, height: list.sizeThatFits(fit).height)
        y = frames.list.maxY
        if !footnote.isHidden {
            let inset: CGFloat = 4
            let height = ceil(footnote.sizeThatFits(CGSize(width: width - inset * 2, height: .greatestFiniteMagnitude)).height)
            frames.footnote = CGRect(x: inset, y: y + RCSpace.sm + 2, width: width - inset * 2, height: height)
            y = frames.footnote.maxY
        }
        if !clearButton.isHidden {
            let size = clearButton.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
            frames.clear = CGRect(x: 0, y: y + RCSpace.lg, width: min(width, size.width), height: size.height)
            y = frames.clear.maxY
        }
        frames.height = y
        return frames
    }

    override func contentHeight(forWidth width: CGFloat) -> CGFloat {
        frames(width: width).height
    }

    override func layoutContent(width: CGFloat) {
        let frames = frames(width: width)
        let rtl = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        func place(_ rect: CGRect) -> CGRect {
            rtl ? CGRect(x: width - rect.maxX, y: rect.minY, width: rect.width, height: rect.height) : rect
        }
        segments?.frame = place(frames.segments)
        infoButton.frame = place(frames.info)
        list.frame = frames.list
        list.layoutIfNeeded()
        footnote.frame = place(frames.footnote)
        clearButton.frame = place(frames.clear)
    }
}

/// A calm message inside a list card (an empty segment).
@MainActor
final class RelayAdminControllerMessageRow: RCView, RCListGroupRow {
    var groupHighlightHandler: ((UIView, Bool) -> Void)?
    var groupSizeHandler: ((UIView, Bool) -> Void)?
    private let label = RCLabel(style: .callout, color: RCColor.textSecondary, lines: 0)
    private static let insets = UIEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)

    var text: String {
        get { label.text ?? "" }
        set {
            guard newValue != label.text else { return }
            label.text = newValue
            accessibilityLabel = newValue
            setNeedsLayout()
        }
    }

    override func setUp() {
        isAccessibilityElement = true
        accessibilityTraits = .staticText
        label.isAccessibilityElement = false
        addSubview(label)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let inner = max(0, size.width - Self.insets.left - Self.insets.right)
        let height = ceil(label.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
        return CGSize(width: size.width, height: max(RCLayout.minimumHitTarget, height + Self.insets.top + Self.insets.bottom))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let inner = max(0, bounds.width - Self.insets.left - Self.insets.right)
        let height = ceil(label.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
        label.frame = CGRect(x: Self.insets.left, y: (bounds.height - height) / 2, width: inner, height: height)
    }
}
