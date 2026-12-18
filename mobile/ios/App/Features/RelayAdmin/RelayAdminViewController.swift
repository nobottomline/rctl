import RctlClient
import UIKit

/// Relay administration hub.
///
/// Compact width: one scrolling screen with the relay's identity, attention
/// items and the list of areas; choosing an area pushes its screen.
///
/// Regular width (a regular size class at least `regularMinimumWidth` wide,
/// i.e. iPad and large phones in landscape): the same content becomes a
/// sidebar and the chosen area is embedded beside it. Drill-downs from the
/// embedded screen push onto the main stack.
///
/// Resizing never rebuilds anything: the hub's views stay, and the chosen
/// area's screen moves between the detail column and the navigation stack
/// (the way a split view collapses and expands), keeping its state.
///
/// Layout state and frames may change inside a size transition's animation,
/// but the navigation stack is only edited once no transition (resize, push
/// or pop) is running: UIKit drops or strands controllers edited mid-flight.
/// Until then a collapsing area stays on screen above the hub, and an
/// expanding hub waits for the area pushed above it instead of creating
/// another.
@MainActor
final class RelayAdminViewController: RCViewController, AppRoutable, UIScrollViewDelegate {
    enum Layout: Equatable { case compact, regular }

    /// A 320 pt sidebar plus the narrowest comfortable phone column (~380 pt).
    static let regularMinimumWidth: CGFloat = 700
    static let sidebarWidthRange: ClosedRange<CGFloat> = 300...360

    let route: AppRoute
    private let environment: AppEnvironment
    private var admin: RelayAdminModel { environment.relayAdmin }
    private(set) var layout: Layout = .compact
    private(set) var selectedSection: RelayAdminSection
    /// The area shown beside the sidebar (regular), or kept aside while compact.
    private(set) var detail: AdminSectionViewController?
    /// The user chose an area (or the route named one); collapsing then keeps it on screen.
    private var hasExplicitSelection: Bool

    // MARK: Views

    private let topBar = RCTopBar()
    private let scrollView = AdminScrollView()
    private let largeTitle = RCLargeTitleView(title: "Relay", subtitle: " \n ")
    private let attentionSection = RCSection(title: "Needs attention")
    private let areasSection = RCSection(title: "Manage")
    private let footer = RCLabel(style: .caption, color: RCColor.textTertiary, lines: 0, alignment: .center)
    private let divider = UIView()
    private let detailContainer = UIView()
    private lazy var pullToRefresh = RCRefreshControl(scrollView: scrollView) { [weak self] in
        await self?.refreshAll()
    }
    private var attentionRows: [String: RCListRow] = [:]
    private var areaRows: [RelayAdminSection: AdminSectionRow] = [:]

    // MARK: State

    private lazy var renderer = RenderScheduler { [weak self] in self?.render() }
    private var state: RelayAdminHubState?
    private var showsAttention = false
    private var pollingTokens: [RelayAdminPollingToken] = []
    private var pendingTraits: UITraitCollection?
    private var layoutSwitchScheduled = false
    /// A size transition is animating; stack edits wait for its completion.
    private var isResizing = false
    /// A stack edit is owed once the running transition ends.
    private var reconcilePending = false
    private var reconcileScheduled = false

    init(environment: AppEnvironment, section: RelayAdminSection?) {
        self.environment = environment
        route = .relayAdmin(section: section)
        selectedSection = section ?? .overview
        hasExplicitSelection = section != nil
        super.init(chrome: .adaptive)
        title = "Relay"
    }

    // MARK: Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        scrollView.alwaysBounceVertical = true
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.delegate = self
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.accessibilityIdentifier = "relay-admin-hub"
        view.addSubview(scrollView)
        _ = pullToRefresh
        [largeTitle, areasSection, attentionSection, footer].forEach(scrollView.addSubview)
        attentionSection.alpha = 0
        attentionSection.isHidden = true
        for section in [attentionSection, areasSection] {
            section.onHeightChange = { [weak self] _ in self?.contentHeightChanged() }
        }
        areasSection.setRows(RelayAdminSection.hubOrder.map { section in
            let row = AdminSectionRow(section: section)
            row.reservedTrailing = Self.reservedTrailing(for: section)
            row.onTap = { [weak self] in self?.open(section) }
            areaRows[section] = row
            return RCListGroupView.Item(id: section.rawValue, view: row)
        }, animated: false)

        divider.isUserInteractionEnabled = false
        divider.isHidden = true
        detailContainer.isHidden = true
        view.addSubview(divider)

        topBar.title = "Relay"
        topBar.showsBackButton = true
        topBar.onBack = { [weak self] in self?.environment.router.pop() }
        view.addSubview(topBar)
        // Above the top bar: while a collapse waits for a transition to end,
        // the chosen area covers the whole hub (see `reconcileDetail`).
        view.addSubview(detailContainer)

        renderer.observe(admin)
        for section in RelayAdminSection.allCases { renderer.observe(admin.store(for: section)) }
        let width = navigationController?.view.bounds.width ?? view.bounds.width
        setLayout(desiredLayout(width: width, traits: navigationController?.traitCollection ?? traitCollection))
        updateAppearanceColors()
        renderer.renderNow()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        renderer.resume()
        // The window may have changed size while another screen was on top.
        // During a pop this runs inside the transition: the layout changes
        // now, the stack once the pop finished.
        let desired = desiredLayout(width: navigationController?.view.bounds.width ?? view.bounds.width,
                                    traits: navigationController?.traitCollection ?? traitCollection)
        if desired != layout { setLayout(desired) }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if pollingTokens.isEmpty {
            pollingTokens = [admin.overview.beginPolling(), admin.devices.beginPolling(), admin.updates.beginPolling()]
        }
        // Counts for the area list; their own screens poll them.
        for section in [RelayAdminSection.enrollment, .controllers, .guests, .sessions] {
            let store = admin.store(for: section)
            Task { @MainActor in await store.refreshIfStale(maxAge: 60) }
        }
        if layout == .regular { becomeFirstResponder() }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        pollingTokens.forEach { $0.end() }
        pollingTokens = []
        renderer.suspend()
        // Administration closed: no package file may outlive it.
        if navigationController?.viewControllers.contains(self) != true {
            environment.shareFiles.removeAll()
        }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) { updateAppearanceColors() }
        view.setNeedsLayout()
    }

    private func updateAppearanceColors() {
        divider.backgroundColor = RCColor.line
    }

    // MARK: Layout switching

    func desiredLayout(width: CGFloat, traits: UITraitCollection) -> Layout {
        traits.horizontalSizeClass == .regular && width >= Self.regularMinimumWidth ? .regular : .compact
    }

    override func willTransition(to newCollection: UITraitCollection, with coordinator: UIViewControllerTransitionCoordinator) {
        super.willTransition(to: newCollection, with: coordinator)
        pendingTraits = newCollection
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in self?.pendingTraits = nil }
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        let desired = desiredLayout(width: size.width, traits: pendingTraits ?? traitCollection)
        isResizing = true
        // Frames switch with the resize so they animate together; the stack
        // edit the switch needs runs once the resize finished.
        coordinator.animate(alongsideTransition: { [weak self] _ in
            guard let self, desired != self.layout else { return }
            self.setLayout(desired)
            self.view.layoutIfNeeded()
        }, completion: { [weak self] _ in
            guard let self else { return }
            self.isResizing = false
            self.reconcilePending = true
            self.reconcileOnNextTurn()
        })
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let desired = desiredLayout(width: view.bounds.width, traits: traitCollection)
        if desired != layout, !isResizing {
            if view.window == nil {
                setLayout(desired)
            } else {
                scheduleLayoutSwitch()
            }
        }
        layoutViews()
    }

    /// Outside a size transition (e.g. traits settling after a push), switch
    /// on the next turn so the navigation stack is not edited mid-layout.
    private func scheduleLayoutSwitch() {
        guard !layoutSwitchScheduled else { return }
        layoutSwitchScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.layoutSwitchScheduled = false
                let desired = self.desiredLayout(width: self.view.bounds.width, traits: self.traitCollection)
                guard desired != self.layout, !self.isResizing else { return }
                self.setLayout(desired)
                self.view.setNeedsLayout()
            }
        }
    }

    /// Switches the layout state and chrome now, then brings the detail
    /// screen and the navigation stack in line as soon as that is safe.
    private func setLayout(_ next: Layout) {
        layout = next
        divider.isHidden = next == .compact
        topBar.contentColumnWidth = next == .compact ? RCLayout.maxContentWidth : nil
        for (section, row) in areaRows {
            row.showsSelection = next == .regular
            row.isChosen = section == selectedSection
        }
        reconcileDetail()
        if next == .regular, view.window != nil { becomeFirstResponder() }
    }

    /// Called by a section pushed right above the hub when the window became
    /// wide enough for two columns while the hub was not on screen.
    func reclaimPushedSection() {
        guard pushedSectionAboveHub != nil else { return }
        if layout == .regular { reconcileDetail() } else { setLayout(.regular) }
        view.setNeedsLayout()
    }

    /// An area screen sitting directly above the hub on the navigation stack.
    /// Item details pushed from an embedded area are not areas (no section).
    private var pushedSectionAboveHub: AdminSectionViewController? {
        guard let stack = navigationController?.viewControllers, let index = stack.firstIndex(of: self), index + 1 < stack.count,
              let pushed = stack[index + 1] as? AdminSectionViewController, pushed.section != nil else { return nil }
        return pushed
    }

    /// The navigation stack is edited only between transitions.
    private var canEditStack: Bool {
        !isResizing && navigationController != nil && navigationController?.transitionCoordinator == nil
    }

    /// Regular: show the area beside the sidebar, taking it back from the
    /// stack when it sits above the hub. Compact: an explicitly chosen area
    /// stays on screen by moving onto the stack above the hub; otherwise it
    /// is kept aside, unchanged, for the next expansion. Stack edits that
    /// cannot happen yet are retried after the running transition.
    private func reconcileDetail() {
        switch layout {
        case .regular:
            if let pushed = pushedSectionAboveHub, let section = pushed.section {
                guard canEditStack, let navigationController, let index = navigationController.viewControllers.firstIndex(of: self) else {
                    return deferReconcile()
                }
                var stack = navigationController.viewControllers
                stack.remove(at: index + 1)
                replaceStack(stack)
                selectedSection = section
                hasExplicitSelection = true
                // The stack lets go of the screen during its layout pass; if it
                // still holds it, show a fresh copy rather than break containment.
                embed(pushed.parent == nil ? pushed : RelayAdminScreens.make(section, environment: environment, presentation: .embedded),
                      animated: false)
            } else if let detail, detail.section == selectedSection {
                if detail.parent !== self { embed(detail, animated: false) }
            } else {
                embed(RelayAdminScreens.make(selectedSection, environment: environment, presentation: .embedded), animated: false)
            }
            updateSelection()
        case .compact:
            guard let detail, detail.parent === self else { break }
            guard hasExplicitSelection, navigationController != nil else {
                detach(detail)
                break
            }
            // Until the stack can take it, the area stays embedded and covers the hub.
            guard canEditStack, let navigationController, let index = navigationController.viewControllers.firstIndex(of: self) else {
                deferReconcile()
                break
            }
            detach(detail)
            detail.setPresentation(.pushed)
            var stack = navigationController.viewControllers
            stack.insert(detail, at: index + 1)
            self.detail = nil
            replaceStack(stack)
        }
        updateDetailVisibility()
    }

    /// The area is embedded while the layout is compact: a collapse waiting
    /// for a transition to end.
    private var isHandingOverDetail: Bool {
        layout == .compact && detail?.parent === self
    }

    private func updateDetailVisibility() {
        detailContainer.isHidden = layout == .compact && !isHandingOverDetail
        view.setNeedsLayout()
    }

    /// Retries `reconcileDetail` once the running transition is over: after a
    /// resize its completion does it; after a push or pop, the coordinator's.
    private func deferReconcile() {
        reconcilePending = true
        guard !isResizing, !reconcileScheduled else { return }
        reconcileScheduled = true
        if let coordinator = navigationController?.transitionCoordinator,
           coordinator.animate(alongsideTransition: nil, completion: { [weak self] _ in self?.reconcileOnNextTurn() }) {
            return
        }
        reconcileOnNextTurn()
    }

    /// Transition completions run before UIKit forgets the transition, so the
    /// retry waits one more turn.
    private func reconcileOnNextTurn() {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.reconcileScheduled = false
                guard self.reconcilePending else { return }
                self.reconcilePending = false
                let desired = self.desiredLayout(width: self.view.bounds.width, traits: self.traitCollection)
                if self.view.window != nil, desired != self.layout {
                    self.setLayout(desired)
                } else {
                    self.reconcileDetail()
                }
            }
        }
    }

    /// Applies a stack edit now, without a transition, so containment is
    /// settled before the hub adopts or hands over a screen.
    private func replaceStack(_ stack: [UIViewController]) {
        guard let navigationController else { return }
        UIView.performWithoutAnimation {
            navigationController.setViewControllers(stack, animated: false)
            navigationController.view.layoutIfNeeded()
        }
    }

    private func embed(_ controller: AdminSectionViewController, animated: Bool) {
        let previous = detail
        controller.setPresentation(.embedded)
        addChild(controller)
        controller.view.frame = detailContainer.bounds
        controller.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        detailContainer.addSubview(controller.view)
        controller.didMove(toParent: self)
        detail = controller
        guard let previous, previous !== controller else { return }
        if animated, view.window != nil {
            controller.view.alpha = 0
            RCMotion.animate(duration: RCMotion.quickDuration, animations: {
                controller.view.alpha = 1
                previous.view.alpha = 0
            }, completion: { [weak self] _ in
                previous.view.alpha = 1
                self?.detach(previous)
            })
        } else {
            detach(previous)
        }
    }

    private func detach(_ controller: AdminSectionViewController) {
        guard controller.parent === self else { return }
        controller.willMove(toParent: nil)
        controller.view.removeFromSuperview()
        controller.removeFromParent()
    }

    // MARK: Selection

    /// Opens an area: pushes it on compact, shows it beside the sidebar on regular.
    func open(_ section: RelayAdminSection) {
        switch layout {
        case .compact:
            environment.router.push(.relayAdminSection(section))
        case .regular:
            select(section, animated: true)
        }
    }

    func select(_ section: RelayAdminSection, animated: Bool) {
        hasExplicitSelection = true
        guard section != selectedSection || detail?.parent !== self else { return }
        selectedSection = section
        updateSelection()
        embed(RelayAdminScreens.make(section, environment: environment, presentation: .embedded), animated: animated)
    }

    private func updateSelection() {
        for (section, row) in areaRows { row.isChosen = section == selectedSection }
    }

    override var canBecomeFirstResponder: Bool { layout == .regular }

    override var keyCommands: [UIKeyCommand]? {
        // Arrows belong to a text field being edited (Activity's search in
        // the detail column), not to the area list.
        guard layout == .regular, !isEditingText else { return nil }
        return [UIKeyCommand.inputUpArrow, UIKeyCommand.inputDownArrow].map { input in
            let command = UIKeyCommand(input: input, modifierFlags: [], action: #selector(moveSelection(_:)))
            if #available(iOS 15, *) { command.wantsPriorityOverSystemBehavior = true }
            return command
        }
    }

    /// A text input anywhere on this screen, the embedded area included, has focus.
    var isEditingText: Bool {
        func editing(_ view: UIView) -> Bool {
            (view.isFirstResponder && view is UITextInput) || view.subviews.contains(where: editing)
        }
        return isViewLoaded && editing(view)
    }

    @objc private func moveSelection(_ command: UIKeyCommand) {
        let order = RelayAdminSection.hubOrder
        guard let index = order.firstIndex(of: selectedSection) else { return }
        let next = command.input == UIKeyCommand.inputUpArrow ? index - 1 : index + 1
        guard order.indices.contains(next) else { return }
        select(order[next], animated: true)
        if let row = areaRows[order[next]] { scrollView.scrollRectToVisible(row.convert(row.bounds, to: scrollView), animated: true) }
    }

    // MARK: Render

    private func makeSnapshot() -> RelayAdminHubSnapshot {
        var snapshot = RelayAdminHubSnapshot()
        snapshot.context = admin.context
        snapshot.status = admin.overview.state
        snapshot.devices = admin.devices.state
        snapshot.updates = admin.updates.state
        snapshot.enrollments = admin.enrollment.value
        snapshot.controllers = admin.controllers.value
        snapshot.guests = admin.guests.value
        snapshot.sessions = admin.sessions.value
        snapshot.now = Date()
        return snapshot
    }

    private func render() {
        let next = RelayAdminHubState(makeSnapshot())
        guard next != state else { return }
        let animated = state != nil && view.window != nil
        state = next
        largeTitle.title = next.title
        largeTitle.subtitle = next.subtitle
        footer.text = next.footer
        for row in next.rows {
            areaRows[row.section]?.setTrailing(Self.trailing(row.trailing), animated: animated)
        }
        applyAttention(next, animated: animated)
        guard view.bounds.width > 0 else { return }
        if animated {
            RCMotion.animate(RCMotion.standard) { [weak self] in self?.layoutViews() }
        } else {
            layoutViews()
        }
    }

    private func applyAttention(_ state: RelayAdminHubState, animated: Bool) {
        let activeIDs = Set(state.attention.map(\.id))
        for id in attentionRows.keys where !activeIDs.contains(id) {
            attentionRows[id] = nil
        }
        let items = state.attention.map { item -> RCListGroupView.Item in
            // Two detail lines: "Protocol no longer supported" fits a sidebar row instead of truncating.
            let content = RCListRow.Content(title: item.title, detail: item.detail, glyph: item.glyph,
                                            tileTone: Self.tileTone(item.tone), trailing: .chevron, detailLines: 2)
            let row: RCListRow
            if let existing = attentionRows[item.id] {
                row = existing
                if row.content != content { row.configure(content, animated: animated) }
            } else {
                row = RCListRow(content: content)
                row.accessibilityIdentifier = "admin-attention-\(item.id)"
                attentionRows[item.id] = row
            }
            let section = item.section
            row.onTap = { [weak self] in self?.open(section) }
            return RCListGroupView.Item(id: item.id, view: row)
        }
        let visible = state.attentionSettled && !items.isEmpty
        if visible { attentionSection.setRows(items, animated: animated && showsAttention) }
        guard visible != showsAttention else { return }
        showsAttention = visible
        attentionSection.isHidden = false
        attentionSection.accessibilityElementsHidden = !visible
        if animated {
            RCMotion.animate(duration: visible ? 0.24 : 0.14, delay: visible ? 0.08 : 0, animations: { [weak self] in
                self?.attentionSection.alpha = visible ? 1 : 0
            }, completion: { [weak self] _ in
                guard let self, !self.showsAttention else { return }
                self.attentionSection.isHidden = true
            })
        } else {
            attentionSection.alpha = visible ? 1 : 0
            attentionSection.isHidden = !visible
        }
    }

    /// The widest trailing content each area shows, reserved up front so a
    /// badge replacing a count never changes the row.
    static func reservedTrailing(for section: RelayAdminSection) -> AdminSectionRow.Trailing {
        switch section {
        case .overview: .value("00.00.00")
        case .devices: .badge("000 pending", .attention)
        case .enrollment, .controllers, .guests, .sessions: .value("000")
        case .activity: .none
        case .updates: .badge("Available", .attention)
        }
    }

    private static func trailing(_ trailing: RelayAdminHubState.Trailing) -> AdminSectionRow.Trailing {
        switch trailing {
        case .none: .none
        case let .value(text): .value(text)
        case let .badge(text, tone): .badge(text, badgeTone(tone))
        }
    }

    static func badgeTone(_ tone: RelayAdminTone) -> RCStatusBadge.Tone {
        switch tone {
        case .muted: .neutral
        case .positive: .success
        case .signal: .attention
        case .danger: .danger
        }
    }

    static func tileTone(_ tone: RelayAdminTone) -> RCIconTile.Tone {
        switch tone {
        case .muted: .neutral
        case .positive: .success
        case .signal: .accent
        case .danger: .danger
        }
    }

    // MARK: Layout

    private var sidebarWidth: CGFloat {
        let width = view.bounds.width
        guard layout == .regular else { return width }
        let range = Self.sidebarWidthRange
        return min(range.upperBound, max(range.lowerBound, (width * 0.34).rounded())) + view.safeAreaInsets.left
    }

    private func contentHeightChanged() {
        view.setNeedsLayout()
        if UIView.inheritedAnimationDuration > 0 { view.layoutIfNeeded() }
    }

    private func layoutViews() {
        let bounds = view.bounds
        let safe = view.safeAreaInsets
        let columnWidth = sidebarWidth
        let barHeight = topBar.preferredHeight(safeAreaTop: safe.top)
        scrollView.frame = CGRect(x: 0, y: 0, width: columnWidth, height: bounds.height)
        topBar.frame = CGRect(x: 0, y: 0, width: columnWidth, height: barHeight)
        scrollView.verticalScrollIndicatorInsets = UIEdgeInsets(top: barHeight, left: 0, bottom: safe.bottom, right: 0)
        if pullToRefresh.topOffset != barHeight { pullToRefresh.topOffset = barHeight }
        if layout == .regular {
            let hairline = RCLayout.hairline
            divider.frame = CGRect(x: columnWidth, y: 0, width: hairline, height: bounds.height)
            detailContainer.frame = CGRect(x: columnWidth + hairline, y: 0, width: max(0, bounds.width - columnWidth - hairline), height: bounds.height)
        } else if isHandingOverDetail {
            detailContainer.frame = bounds
        }

        let inset: (left: CGFloat, right: CGFloat) = layout == .regular
            ? (RCLayout.gutter + safe.left, RCLayout.gutter)
            : RCLayout.columnInset(width: bounds.width, safeArea: safe)
        let width = max(0, columnWidth - inset.left - inset.right)
        let fit = CGSize(width: width, height: .greatestFiniteMagnitude)
        var y = barHeight + RCSpace.xs
        largeTitle.frame = CGRect(x: inset.left, y: y, width: width, height: largeTitle.sizeThatFits(fit).height)
        y = largeTitle.frame.maxY + RCSpace.xxl
        // "Manage" comes first and never moves: attention items are known only
        // after three reads settle, and a section arriving above the list would
        // push the rows away from a finger already on its way to one. The
        // signals that matter most are on the rows themselves (pending count
        // on Devices, Available on Updates), so placing the details below
        // hides nothing. The same order holds in the iPad sidebar.
        areasSection.frame = CGRect(x: inset.left, y: y, width: width, height: areasSection.sizeThatFits(fit).height)
        areasSection.layoutIfNeeded()
        y = areasSection.frame.maxY
        if showsAttention {
            attentionSection.frame = CGRect(x: inset.left, y: y + RCSpace.xxl, width: width, height: attentionSection.sizeThatFits(fit).height)
            attentionSection.layoutIfNeeded()
            y = attentionSection.frame.maxY
        } else {
            attentionSection.frame.origin = CGPoint(x: inset.left, y: y + RCSpace.xxl)
        }
        y += RCSpace.lg
        let footerHeight = ceil(footer.sizeThatFits(fit).height)
        footer.frame = CGRect(x: inset.left, y: y, width: width, height: footerHeight)
        let contentHeight = ceil(footer.frame.maxY + safe.bottom + RCSpace.xxxl)
        if scrollView.contentSize != CGSize(width: columnWidth, height: contentHeight) {
            scrollView.contentSize = CGSize(width: columnWidth, height: contentHeight)
        }
        updateTopBarProgress()
    }

    // MARK: Scrolling and refresh

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateTopBarProgress()
        pullToRefresh.scrollViewDidScroll()
    }

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint, targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        pullToRefresh.scrollViewWillEndDragging()
    }

    private func updateTopBarProgress() {
        topBar.setScrollProgress(largeTitle.collapseProgress(in: scrollView, topBarHeight: topBar.bounds.height))
    }

    /// The hub's own reads always; other areas only if they were loaded.
    private func refreshAll() async {
        let hubSections: Set<RelayAdminSection> = [.overview, .devices, .updates]
        let stores = RelayAdminSection.allCases.map(admin.store(for:)).filter { hubSections.contains($0.section) || $0.hasLoaded }
        await withTaskGroup(of: Void.self) { group in
            for store in stores {
                group.addTask {
                    await store.refresh()
                }
            }
        }
    }
}
