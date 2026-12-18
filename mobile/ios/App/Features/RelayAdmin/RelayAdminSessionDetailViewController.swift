import RctlClient
import UIKit

/// Detail screen for a single browser admin session.
///
/// Uses a 620 pt readable column on phones and narrow windows, and expands to
/// two balanced columns (details, user agent and sign-out left; recent session
/// activity right) on wide iPad layouts.
@MainActor
final class RelayAdminSessionDetailViewController: RCViewController, AppRoutable, UIScrollViewDelegate {
    let sessionID: String
    let route: AppRoute

    private let environment: AppEnvironment
    private var admin: RelayAdminModel { environment.relayAdmin }

    // MARK: Chrome

    private let topBar = RCTopBar()
    private let scrollView = AdminScrollView()
    private let largeTitle = RCLargeTitleView(title: "Session")
    private let staleNotice = RCCallout(text: "", icon: .history, tone: .neutral)
    private let skeleton = RCListGroupView.placeholder(rows: 4)
    private let stateView = RCEmptyStateView(icon: .monitor, title: "", message: "")
    private lazy var retryButton: RCButton = {
        let button = RCButton(title: "Try again", icon: .refreshCw, variant: .secondary, size: .medium)
        button.accessibilityIdentifier = "admin-retry"
        button.onTap = { [weak self] in
            guard let self else { return }
            Task { await self.refreshContent() }
        }
        return button
    }()
    private lazy var pullToRefresh = RCRefreshControl(scrollView: scrollView) { [weak self] in
        await self?.refreshContent()
    }

    // MARK: Content

    private let contentView = UIView()
    private let detailsSection = RCSection(title: "Details")
    private let activitySection = RCSection(title: "Recent activity · this session")
    private let userAgentSection = RCSection(title: "User agent")
    private let userAgentRow = RelayAdminWrappingValueRow(content: .init(label: nil, value: "", valueIsMonospaced: true, isCopyable: true))
    private let recentNote = RCCallout(text: RelayAdminSessionDetailViewState.recentSignInNote, icon: .shieldAlert, tone: .neutral)
    private let signOutButton = RCButton(title: "Sign out session", icon: .logOut, variant: .destructive, size: .large)

    private var factRowsByID: [String: RCKeyValueRow] = [:]
    private var activityRowsByID: [Int64: RCListRow] = [:]

    // MARK: State

    private lazy var renderer = RenderScheduler { [weak self] in self?.render() }
    private var phase: AdminContentPhase = .loading
    private var detailState: RelayAdminSessionDetailViewState?
    private var pollingTokens: [RelayAdminPollingToken] = []
    private var hasRendered = false

    private static let wideTwoColumnThreshold: CGFloat = 760
    private static let wideMaxContentWidth: CGFloat = 960
    private static let columnGap: CGFloat = RCSpace.xxl

    init(environment: AppEnvironment, sessionID: String) {
        self.environment = environment
        self.sessionID = sessionID
        route = .relayAdminSession(id: sessionID)
        super.init(chrome: .adaptive)
        title = "Session"
    }

    // MARK: Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        scrollView.alwaysBounceVertical = true
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.delegate = self
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.accessibilityIdentifier = "admin-session-detail-scroll"
        view.addSubview(scrollView)
        _ = pullToRefresh

        staleNotice.isHidden = true
        staleNotice.accessibilityIdentifier = "admin-stale-notice"
        staleNotice.setAction(title: "Refresh") { [weak self] in
            guard let self else { return }
            Task { await self.refreshContent() }
        }

        stateView.alpha = 0
        contentView.alpha = 0
        [largeTitle, staleNotice, skeleton, stateView, contentView].forEach(scrollView.addSubview)

        detailsSection.group.separatorInset = RCKeyValueRow.insets.left
        detailsSection.onHeightChange = { [weak self] _ in self?.relayoutContent() }
        activitySection.onHeightChange = { [weak self] _ in self?.relayoutContent() }
        userAgentSection.group.separatorInset = RCKeyValueRow.insets.left
        userAgentSection.onHeightChange = { [weak self] _ in self?.relayoutContent() }

        userAgentRow.accessibilityIdentifier = "admin-session-user-agent"
        userAgentRow.accessibilityLabelOverride = "User agent"
        userAgentSection.setItems([RCListGroupView.Item(id: "user-agent", view: userAgentRow)], animated: false)

        recentNote.isHidden = true
        recentNote.accessibilityIdentifier = "admin-session-recent-note"

        signOutButton.accessibilityIdentifier = "admin-session-sign-out"
        signOutButton.onTap = { [weak self] in
            guard let self else { return }
            Task { await self.signOutSession() }
        }

        [detailsSection, activitySection, userAgentSection, recentNote, signOutButton].forEach(contentView.addSubview)

        topBar.title = title
        topBar.showsBackButton = true
        topBar.contentColumnWidth = RCLayout.maxContentWidth
        topBar.onBack = { [weak self] in self?.environment.router.pop() }
        view.addSubview(topBar)

        renderer.observe(admin.sessions)
        renderer.observe(admin.activity)
        renderer.observe(admin)
        renderer.renderNow()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        renderer.resume()
        renderer.setNeedsRender()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if pollingTokens.isEmpty {
            pollingTokens = [admin.sessions.beginPolling(), admin.activity.beginPolling()]
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        pollingTokens.forEach { $0.end() }
        pollingTokens = []
        renderer.suspend()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.preferredContentSizeCategory != previousTraitCollection?.preferredContentSizeCategory {
            view.setNeedsLayout()
        }
    }

    // MARK: Render

    private var session: RelayAdminBrowserSession? {
        admin.sessions.value?.first { $0.id == sessionID }
    }

    private func computePhase() -> AdminContentPhase {
        if admin.sessions.hasLoaded, session == nil {
            return .empty(AdminEmptyState(
                glyph: .monitor,
                title: "Session ended",
                message: "This browser session is no longer signed in."
            ))
        }
        return .from(admin.sessions.state)
    }

    private func render() {
        let animated = hasRendered && view.window != nil
        hasRendered = true
        let nextPhase = computePhase()
        applyPhase(nextPhase, animated: animated)

        if nextPhase == .content, admin.sessions.state.failure != nil, let date = admin.sessions.loadedAt {
            staleNotice.text = "Showing data from \(RelayAdminFormat.relative(Int64(date.timeIntervalSince1970), now: Date())). The latest refresh failed."
            staleNotice.isHidden = false
        } else {
            staleNotice.isHidden = true
        }

        if let session {
            let next = RelayAdminSessionDetailViewState(
                session: session,
                auditEntries: admin.activity.entries,
                activityHasLoaded: admin.activity.hasLoaded,
                activityFailed: admin.activity.state.failure != nil,
                pendingMutations: admin.sessions.pendingMutations,
                now: Date()
            )
            if next != detailState {
                detailState = next
                applyDetailState(next, animated: animated)
            }
        }

        guard view.bounds.width > 0 else { return }
        if animated {
            RCMotion.animate(RCMotion.standard) { [weak self] in self?.layoutPage() }
        } else {
            layoutPage()
        }
    }

    private func applyPhase(_ next: AdminContentPhase, animated: Bool) {
        let previous = phase
        phase = next
        switch next {
        case let .failed(failure):
            stateView.update(title: "Could not load session", message: failure.message)
            stateView.accessibilityHint = failure.accessibilityHint
            stateView.setActions([retryButton])
        case let .empty(empty):
            stateView.update(title: empty.title, message: empty.message)
            stateView.accessibilityHint = nil
            stateView.setActions([])
        case .loading, .content:
            break
        }
        let targets: [(UIView, Bool)] = [
            (skeleton, next == .loading),
            (stateView, { if case .failed = next { return true }; if case .empty = next { return true }; return false }()),
            (contentView, next == .content),
        ]
        let switching = !Self.sameKind(previous, next)
        for (target, visible) in targets {
            target.isUserInteractionEnabled = visible
            target.accessibilityElementsHidden = !visible
            let alpha: CGFloat = visible ? 1 : 0
            guard target.alpha != alpha else { continue }
            if animated, switching {
                RCMotion.animate(duration: visible ? 0.22 : 0.12, delay: visible ? 0.08 : 0) { target.alpha = alpha }
            } else {
                target.alpha = alpha
            }
        }
    }

    private static func sameKind(_ lhs: AdminContentPhase, _ rhs: AdminContentPhase) -> Bool {
        switch (lhs, rhs) {
        case (.loading, .loading), (.content, .content), (.failed, .failed), (.empty, .empty): true
        default: false
        }
    }

    private func applyDetailState(_ state: RelayAdminSessionDetailViewState, animated: Bool) {
        title = state.clientLabel
        largeTitle.title = state.clientLabel
        largeTitle.subtitle = state.ipSubtitle
        topBar.title = state.clientLabel

        let factItems = state.facts.map { fact -> RCListGroupView.Item in
            let content = RCKeyValueRow.Content(
                label: fact.label,
                value: fact.value,
                valueIsMonospaced: fact.isMonospaced,
                isCopyable: fact.isCopyable
            )
            let row: RCKeyValueRow
            if let existing = factRowsByID[fact.id] {
                row = existing
                row.configure(content, animated: animated)
            } else {
                row = RCKeyValueRow(content: content)
                row.accessibilityIdentifier = "admin-session-fact-\(fact.id)"
                factRowsByID[fact.id] = row
            }
            return RCListGroupView.Item(id: fact.id, view: row)
        }
        detailsSection.setItems(factItems, animated: animated)

        if state.isActivityLoading {
            activitySection.isHidden = false
            activitySection.showPlaceholder(rows: 2, animated: false)
        } else if state.recentActivity.isEmpty {
            activitySection.isHidden = true
        } else {
            activitySection.isHidden = false
            let items = state.recentActivity.map { entry -> RCListGroupView.Item in
                let content = RCListRow.Content(
                    title: entry.title,
                    detail: entry.detail,
                    glyph: entry.glyph,
                    tileTone: RelayAdminActivityPresentation.tileTone(for: entry.tone),
                    trailing: .captionAndChevron(entry.relativeTime)
                )
                let row: RCListRow
                if let existing = activityRowsByID[entry.id] {
                    row = existing
                    if row.content != content { row.configure(content, animated: animated) }
                } else {
                    let entryID = entry.id
                    row = RCListRow(content: content)
                    row.accessibilityIdentifier = "admin-session-activity-\(entryID)"
                    row.onTap = { [weak self] in self?.presentActivityDetail(entryID: entryID) }
                    activityRowsByID[entryID] = row
                }
                return RCListGroupView.Item(id: String(entry.id), view: row)
            }
            let keep = Set(state.recentActivity.map(\.id))
            for id in activityRowsByID.keys where !keep.contains(id) { activityRowsByID[id] = nil }
            activitySection.setItems(items, animated: animated)
        }

        userAgentRow.configure(.init(
            label: nil,
            value: state.userAgent,
            valueIsMonospaced: true,
            isCopyable: state.hasUserAgent
        ))

        recentNote.isHidden = state.recentSignInNote == nil
        if let note = state.recentSignInNote {
            recentNote.text = note
        }
        signOutButton.isEnabled = state.canSignOut
        signOutButton.isLoading = state.isRevoking
        signOutButton.accessibilityHint = state.isRecentlySignedIn ? state.recentSignInNote : "Signs out this browser session"
    }

    // MARK: Layout

    private var usesTwoColumns: Bool {
        view.bounds.width >= Self.wideTwoColumnThreshold && !activitySection.isHidden
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let bounds = view.bounds
        scrollView.frame = bounds
        topBar.contentColumnWidth = usesTwoColumns ? Self.wideMaxContentWidth : RCLayout.maxContentWidth
        topBar.frame = CGRect(x: 0, y: 0, width: bounds.width, height: topBar.preferredHeight(safeAreaTop: view.safeAreaInsets.top))
        scrollView.verticalScrollIndicatorInsets = UIEdgeInsets(top: topBar.frame.height, left: 0, bottom: view.safeAreaInsets.bottom, right: 0)
        if pullToRefresh.topOffset != topBar.frame.height { pullToRefresh.topOffset = topBar.frame.height }
        layoutPage()
    }

    private func relayoutContent() {
        guard isViewLoaded, view.bounds.width > 0 else { return }
        if UIView.inheritedAnimationDuration > 0, view.window != nil {
            RCMotion.animate(RCMotion.standard) { [weak self] in self?.layoutPage() }
        } else {
            layoutPage()
        }
    }

    private func layoutPage() {
        let bounds = view.bounds
        let safe = view.safeAreaInsets
        let maxWidth = usesTwoColumns ? Self.wideMaxContentWidth : RCLayout.maxContentWidth
        let inset = RCLayout.columnInset(width: bounds.width, safeArea: safe, maxWidth: maxWidth)
        let width = max(0, bounds.width - inset.left - inset.right)
        let fit = CGSize(width: width, height: .greatestFiniteMagnitude)

        var y = topBar.preferredHeight(safeAreaTop: safe.top) + RCSpace.xs
        largeTitle.frame = CGRect(x: inset.left, y: y, width: width, height: ceil(largeTitle.sizeThatFits(fit).height))
        y = largeTitle.frame.maxY + RCSpace.xl

        if !staleNotice.isHidden {
            staleNotice.frame = CGRect(x: inset.left, y: y, width: width, height: ceil(staleNotice.sizeThatFits(fit).height))
            y = staleNotice.frame.maxY + RCSpace.lg
        }

        let bodyTop = y
        let narrowInset = RCLayout.columnInset(width: bounds.width, safeArea: safe)
        let narrowWidth = max(0, bounds.width - narrowInset.left - narrowInset.right)
        let narrowFit = CGSize(width: narrowWidth, height: .greatestFiniteMagnitude)
        skeleton.frame = CGRect(x: narrowInset.left, y: bodyTop, width: narrowWidth, height: skeleton.sizeThatFits(narrowFit).height)
        let stateHeight = max(stateView.sizeThatFits(narrowFit).height, 220)
        stateView.frame = CGRect(x: narrowInset.left, y: bodyTop + RCSpace.xl, width: narrowWidth, height: stateHeight)

        let contentHeight = layoutContentViews(width: width)
        contentView.frame = CGRect(x: inset.left, y: bodyTop, width: width, height: contentHeight)

        let bodyHeight: CGFloat = switch phase {
        case .loading: skeleton.frame.height
        case .failed, .empty: RCSpace.xl + stateHeight
        case .content: contentHeight
        }
        let total = ceil(bodyTop + bodyHeight + safe.bottom + RCSpace.xxxl)
        if scrollView.contentSize != CGSize(width: bounds.width, height: total) {
            scrollView.contentSize = CGSize(width: bounds.width, height: total)
        }
        updateTopBarProgress()
    }

    @discardableResult
    private func layoutContentViews(width: CGFloat) -> CGFloat {
        if usesTwoColumns {
            let columnWidth = floor((width - Self.columnGap) / 2)
            let leftFit = CGSize(width: columnWidth, height: .greatestFiniteMagnitude)
            let rightX = columnWidth + Self.columnGap
            let rightWidth = max(0, width - rightX)
            let rightFit = CGSize(width: rightWidth, height: .greatestFiniteMagnitude)

            var leftY: CGFloat = 0
            let detailsHeight = ceil(detailsSection.sizeThatFits(leftFit).height)
            detailsSection.frame = CGRect(x: 0, y: leftY, width: columnWidth, height: detailsHeight)
            detailsSection.layoutIfNeeded()
            leftY = detailsSection.frame.maxY + RCSpace.xxl

            let uaHeight = ceil(userAgentSection.sizeThatFits(leftFit).height)
            userAgentSection.frame = CGRect(x: 0, y: leftY, width: columnWidth, height: uaHeight)
            userAgentSection.layoutIfNeeded()
            leftY = userAgentSection.frame.maxY + RCSpace.xl

            if !recentNote.isHidden {
                let noteHeight = ceil(recentNote.sizeThatFits(leftFit).height)
                recentNote.frame = CGRect(x: 0, y: leftY, width: columnWidth, height: noteHeight)
                leftY = recentNote.frame.maxY + RCSpace.md
            }

            let buttonHeight = max(RCButton.Size.large.height, ceil(signOutButton.sizeThatFits(leftFit).height))
            signOutButton.frame = CGRect(x: 0, y: leftY, width: columnWidth, height: buttonHeight)
            leftY = signOutButton.frame.maxY

            let activityHeight = ceil(activitySection.sizeThatFits(rightFit).height)
            activitySection.frame = CGRect(x: rightX, y: 0, width: rightWidth, height: activityHeight)
            activitySection.layoutIfNeeded()

            return ceil(max(leftY, activityHeight))
        }

        let fit = CGSize(width: width, height: .greatestFiniteMagnitude)
        var y: CGFloat = 0

        let detailsHeight = ceil(detailsSection.sizeThatFits(fit).height)
        detailsSection.frame = CGRect(x: 0, y: y, width: width, height: detailsHeight)
        detailsSection.layoutIfNeeded()
        y = detailsSection.frame.maxY + RCSpace.xxl

        if !activitySection.isHidden {
            let activityHeight = ceil(activitySection.sizeThatFits(fit).height)
            activitySection.frame = CGRect(x: 0, y: y, width: width, height: activityHeight)
            activitySection.layoutIfNeeded()
            y = activitySection.frame.maxY + RCSpace.xxl
        }

        let uaHeight = ceil(userAgentSection.sizeThatFits(fit).height)
        userAgentSection.frame = CGRect(x: 0, y: y, width: width, height: uaHeight)
        userAgentSection.layoutIfNeeded()
        y = userAgentSection.frame.maxY + RCSpace.xl

        if !recentNote.isHidden {
            let noteHeight = ceil(recentNote.sizeThatFits(fit).height)
            recentNote.frame = CGRect(x: 0, y: y, width: width, height: noteHeight)
            y = recentNote.frame.maxY + RCSpace.md
        }

        let buttonHeight = max(RCButton.Size.large.height, ceil(signOutButton.sizeThatFits(fit).height))
        signOutButton.frame = CGRect(x: 0, y: y, width: width, height: buttonHeight)
        return ceil(signOutButton.frame.maxY)
    }

    // MARK: Scrolling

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

    // MARK: Actions

    private func refreshContent() async {
        let sessionsTask = Task { @MainActor in await self.admin.sessions.refresh() }
        let activityTask = Task { @MainActor in await self.admin.activity.refresh() }
        await sessionsTask.value
        await activityTask.value
    }

    private func presentActivityDetail(entryID: Int64) {
        guard let entry = admin.activity.entries.first(where: { $0.id == entryID }) else { return }
        let state = RelayAdminActivityDetailState(
            entry: entry,
            sessions: admin.sessions.value ?? [],
            controllers: admin.controllers.value ?? [],
            now: Date()
        )
        let sheet = RelayAdminActivityDetailSheetController(state: state)
        sheet.prepareFittingSize(width: min(view.bounds.width, 540))
        RCSheet.present(sheet, from: self, detents: [.fitting, .large])
    }

    private func signOutSession() async {
        guard let detailState, detailState.canSignOut else { return }
        let confirmation = RelayAdminSessionsViewState.signOutConfirmation(for: detailState.clientLabel)
        let confirmed = await withCheckedContinuation { continuation in
            var resumed = false
            let finish: @MainActor (Bool) -> Void = { value in
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: value)
            }
            RCDialog.present(
                title: confirmation.title,
                message: confirmation.message,
                icon: confirmation.glyph,
                tone: .danger,
                actions: [
                    RCDialogAction("Cancel", style: .cancel) { finish(false) },
                    RCDialogAction(confirmation.actionTitle, style: .destructive) { finish(true) },
                ],
                from: self,
                onFinish: { finish(false) }
            )
        }
        guard confirmed else { return }
        do {
            try await admin.sessions.revoke(id: sessionID)
            RCHaptics.play(.success)
            RCToast.show(RelayAdminSessionsViewState.sessionRevokedToast.title, tone: .success, icon: .circleCheck, in: view.window)
            environment.router.pop()
        } catch {
            let failure = RelayAdminFailure(error)
            guard !failure.isSilent else { return }
            RCHaptics.play(.error)
            RCToast.show("Action failed", message: failure.message, tone: .error, icon: .circleAlert, in: view.window)
        }
    }
}
