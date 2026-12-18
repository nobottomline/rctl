import RctlClient
import UIKit

/// What an administration screen shows in its content area.
enum AdminContentPhase: Equatable {
    /// No value yet: skeleton rows.
    case loading
    /// No value and the last load failed: the failure with Retry.
    case failed(RelayAdminFailure)
    /// Loaded, nothing to list: a calm empty state.
    case empty(AdminEmptyState)
    /// The subclass's content.
    case content

    /// The usual mapping from one resource.
    static func from<Value>(_ resource: RelayAdminResource<Value>, empty: AdminEmptyState? = nil,
                            isEmpty: (Value) -> Bool = { _ in false }) -> AdminContentPhase {
        guard let value = resource.value else {
            if let failure = resource.failure { return .failed(failure) }
            return .loading
        }
        if let empty, isEmpty(value) { return .empty(empty) }
        return .content
    }
}

struct AdminEmptyState: Equatable {
    var glyph: RCIconGlyph
    var title: String
    var message: String
}

/// A confirmation dialog for a destructive or consequential action. The
/// message names the target in full.
struct AdminConfirmation {
    var title: String
    var message: String
    var actionTitle: String
    var glyph: RCIconGlyph = .triangleAlert
    var isDestructive = true
}

/// Feedback after an action.
struct AdminToast {
    var title: String
    var message: String?
    var tone: RCToast.Tone = .success
}

/// Base for every relay administration screen: sections, item details and
/// the overview. It works pushed (top bar with Back) and embedded in the
/// hub's detail column (no Back), and can move between the two at runtime.
///
/// The base owns the scroll view, collapsing title, pull to refresh, the
/// loading skeleton, empty and error states with Retry, the stale-data
/// notice, polling while visible, and helpers for toasts, confirmations,
/// device-owner authentication and running actions.
///
/// Subclasses override a small set of hooks:
/// - `observedStores` — stores whose changes re-render (and, by default, poll);
/// - `contentPhase()` — loading / failed / empty / content, usually
///   `AdminContentPhase.from(store.state, ...)`;
/// - `staleResourceDate()` — when the shown value is stale (default: the
///   first observed store's failed refresh);
/// - `renderContent(animated:)`, `contentHeight(forWidth:)`, `layoutContent(width:)`
///   — build into `contentView` with frame layout;
/// - `topBarActions()` — trailing top bar buttons;
/// - `refreshContent()` — pull to refresh (default: refresh observed stores).
@MainActor
class AdminSectionViewController: RCViewController, AppRoutable, UIScrollViewDelegate {
    enum Presentation: Equatable {
        case pushed
        /// Inside the hub's detail column on wide layouts.
        case embedded
    }

    let environment: AppEnvironment
    let route: AppRoute
    let section: RelayAdminSection?
    private(set) var presentation: Presentation

    var admin: RelayAdminModel { environment.relayAdmin }

    // MARK: Views

    let topBar = RCTopBar()
    let scrollView = AdminScrollView()
    let largeTitle: RCLargeTitleView
    /// Subclass content, laid out by `layoutContent(width:)` at the column width.
    let contentView = UIView()
    private lazy var pullToRefresh = RCRefreshControl(scrollView: scrollView) { [weak self] in
        await self?.refreshContent()
    }
    private let staleNotice = RCCallout(text: "", icon: .history, tone: .neutral)
    private let skeleton = RCListGroupView.placeholder(rows: 3)
    private let stateView = RCEmptyStateView(icon: .circleAlert, title: "", message: "")
    private lazy var retryButton: RCButton = {
        let button = RCButton(title: "Try again", icon: .refreshCw, variant: .secondary, size: .medium)
        button.accessibilityIdentifier = "admin-retry"
        button.onTap = { [weak self] in
            guard let self else { return }
            Task { await self.refreshContent() }
        }
        return button
    }()

    // MARK: State

    private(set) lazy var renderer = RenderScheduler { [weak self] in self?.render() }
    private(set) var phase: AdminContentPhase = .loading
    private var shownStale: Date?
    private var pollingTokens: [RelayAdminPollingToken] = []
    private var isVisible = false
    private var hasRendered = false
    private var returnToHubScheduled = false

    init(environment: AppEnvironment, route: AppRoute, section: RelayAdminSection?, title: String, presentation: Presentation) {
        self.environment = environment
        self.route = route
        self.section = section
        self.presentation = presentation
        largeTitle = RCLargeTitleView(title: title)
        super.init(chrome: .adaptive)
        self.title = title
    }

    // MARK: Hooks

    /// Stores that drive this screen. Their changes re-render; by default the
    /// screen also polls them while visible.
    var observedStores: [any RelayAdminStoring] { [] }

    /// Stores polled while visible. Defaults to `observedStores`.
    var pollingStores: [any RelayAdminStoring] { observedStores }

    func contentPhase() -> AdminContentPhase { .content }

    /// When the shown value was loaded, if a later refresh failed.
    func staleResourceDate() -> Date? { nil }

    /// Update content subviews from the stores. Called once per run-loop turn
    /// after any observed change; diff into existing views.
    func renderContent(animated: Bool) {}

    func contentHeight(forWidth width: CGFloat) -> CGFloat { 0 }

    /// Place subviews inside `contentView` (origin at its top-left).
    func layoutContent(width: CGFloat) {}

    func topBarActions() -> [UIView] { [] }

    /// Widest the content column grows on a wide window. Two-column detail
    /// screens raise it; it is capped at `maximumWideContentWidth`. Read on
    /// every layout pass, so it may depend on the current width. The title,
    /// stale notice, placeholders and top bar follow the same column.
    var maximumContentWidth: CGFloat { RCLayout.maxContentWidth }

    static let maximumWideContentWidth: CGFloat = 960

    /// `maximumContentWidth` within the supported range.
    final var contentColumnWidth: CGFloat {
        min(Self.maximumWideContentWidth, max(RCLayout.maxFormWidth, maximumContentWidth))
    }

    /// The width between the gutters and safe areas, before any column cap.
    final var availableContentWidth: CGFloat {
        guard isViewLoaded else { return 0 }
        let safe = view.safeAreaInsets
        return max(0, view.bounds.width - safe.left - safe.right - 2 * RCLayout.gutter)
    }

    /// Pull to refresh and Retry.
    func refreshContent() async {
        let stores = observedStores
        await withTaskGroup(of: Void.self) { group in
            for store in stores {
                group.addTask {
                    await store.refresh()
                }
            }
        }
    }

    // MARK: Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        scrollView.alwaysBounceVertical = true
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.delegate = self
        scrollView.showsHorizontalScrollIndicator = false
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
        topBar.title = title
        topBar.contentColumnWidth = contentColumnWidth
        topBar.onBack = { [weak self] in self?.environment.router.pop() }
        applyPresentation()
        view.addSubview(topBar)
        for store in observedStores { renderer.observe(store) }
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
        isVisible = true
        startPolling()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        isVisible = false
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        stopPolling()
        renderer.suspend()
    }

    private func startPolling() {
        guard pollingTokens.isEmpty else { return }
        pollingTokens = pollingStores.map { $0.beginPolling() }
    }

    private func stopPolling() {
        pollingTokens.forEach { $0.end() }
        pollingTokens = []
    }

    /// Called by the hub when the screen moves between its detail column and
    /// the navigation stack.
    func setPresentation(_ presentation: Presentation) {
        guard presentation != self.presentation else { return }
        self.presentation = presentation
        if isViewLoaded { applyPresentation() }
    }

    private func applyPresentation() {
        topBar.showsBackButton = presentation == .pushed
        topBar.trailingViews = topBarActions()
        view.setNeedsLayout()
    }

    /// Re-reads `topBarActions()` after the set of actions changed.
    func reloadTopBarActions() {
        let actions = topBarActions()
        if !topBar.trailingViews.elementsEqual(actions, by: ===) { topBar.trailingViews = actions }
    }

    /// Updates the screen title (detail screens learn their item's name late).
    func setScreenTitle(_ title: String) {
        guard title != self.title else { return }
        self.title = title
        largeTitle.title = title
        topBar.title = title
        view.setNeedsLayout()
    }

    override var allowsInteractivePop: Bool { presentation == .pushed }

    // MARK: Render

    private func render() {
        let animated = hasRendered && view.window != nil
        hasRendered = true
        let nextPhase = contentPhase()
        let stale = nextPhase == .content ? staleResourceDate() : nil
        applyPhase(nextPhase, animated: animated)
        applyStale(stale)
        renderContent(animated: animated)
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
            stateView.icon = .circleAlert
            stateView.update(title: "Could not load \(section?.title.lowercased() ?? "this page")", message: failure.message)
            stateView.accessibilityHint = failure.accessibilityHint
            stateView.setActions([retryButton])
        case let .empty(empty):
            stateView.icon = empty.glyph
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
        for (view, visible) in targets {
            view.isUserInteractionEnabled = visible
            view.accessibilityElementsHidden = !visible
            let alpha: CGFloat = visible ? 1 : 0
            guard view.alpha != alpha else { continue }
            if animated, switching {
                RCMotion.animate(duration: visible ? 0.22 : 0.12, delay: visible ? 0.08 : 0) { view.alpha = alpha }
            } else {
                view.alpha = alpha
            }
        }
    }

    private static func sameKind(_ lhs: AdminContentPhase, _ rhs: AdminContentPhase) -> Bool {
        switch (lhs, rhs) {
        case (.loading, .loading), (.content, .content), (.failed, .failed), (.empty, .empty): true
        default: false
        }
    }

    private func applyStale(_ date: Date?) {
        shownStale = date
        if let date {
            staleNotice.text = "Showing data from \(RelayAdminFormat.relative(Int64(date.timeIntervalSince1970), now: Date())). The latest refresh failed."
        }
        staleNotice.isHidden = date == nil
    }

    // MARK: Layout

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let bounds = view.bounds
        scrollView.frame = bounds
        topBar.frame = CGRect(x: 0, y: 0, width: bounds.width, height: topBar.preferredHeight(safeAreaTop: view.safeAreaInsets.top))
        scrollView.verticalScrollIndicatorInsets = UIEdgeInsets(top: topBar.frame.height, left: 0, bottom: view.safeAreaInsets.bottom, right: 0)
        if pullToRefresh.topOffset != topBar.frame.height { pullToRefresh.topOffset = topBar.frame.height }
        layoutPage()
        returnToHubIfWide()
    }

    /// A section pushed above the hub on a narrow window goes back into the
    /// hub's detail column once the window is wide enough for it.
    private func returnToHubIfWide() {
        guard presentation == .pushed, section != nil, !returnToHubScheduled, let navigationController,
              let index = navigationController.viewControllers.firstIndex(of: self), index > 0,
              let hub = navigationController.viewControllers[index - 1] as? RelayAdminViewController,
              hub.desiredLayout(width: view.bounds.width, traits: traitCollection) == .regular else { return }
        returnToHubScheduled = true
        DispatchQueue.main.async { [weak self, weak hub] in
            MainActor.assumeIsolated {
                self?.returnToHubScheduled = false
                hub?.reclaimPushedSection()
            }
        }
    }

    private func layoutPage() {
        let bounds = view.bounds
        let safe = view.safeAreaInsets
        let column = contentColumnWidth
        if topBar.contentColumnWidth != column { topBar.contentColumnWidth = column }
        let inset = RCLayout.columnInset(width: bounds.width, safeArea: safe, maxWidth: column)
        let width = max(0, bounds.width - inset.left - inset.right)
        let fit = CGSize(width: width, height: .greatestFiniteMagnitude)
        var y = topBar.preferredHeight(safeAreaTop: safe.top) + RCSpace.xs
        largeTitle.frame = CGRect(x: inset.left, y: y, width: width, height: largeTitle.sizeThatFits(fit).height)
        y = largeTitle.frame.maxY + RCSpace.xl
        if !staleNotice.isHidden {
            staleNotice.frame = CGRect(x: inset.left, y: y, width: width, height: staleNotice.sizeThatFits(fit).height)
            y = staleNotice.frame.maxY + RCSpace.lg
        }
        let bodyTop = y
        skeleton.frame = CGRect(x: inset.left, y: bodyTop, width: width, height: skeleton.sizeThatFits(fit).height)
        let stateHeight = max(stateView.sizeThatFits(fit).height, 220)
        stateView.frame = CGRect(x: inset.left, y: bodyTop + RCSpace.xl, width: width, height: stateHeight)
        let contentHeight = ceil(contentHeight(forWidth: width))
        contentView.frame = CGRect(x: inset.left, y: bodyTop, width: width, height: contentHeight)
        layoutContent(width: width)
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

    /// Re-runs layout after content changed height (inside a spring when animated).
    func setNeedsContentLayout(animated: Bool) {
        guard isViewLoaded, view.bounds.width > 0 else { return }
        if animated, view.window != nil {
            RCMotion.animate(RCMotion.standard) { [weak self] in self?.layoutPage() }
        } else {
            layoutPage()
        }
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

    /// A transient message over the screen.
    func showToast(_ toast: AdminToast) {
        let icon: RCIconGlyph = switch toast.tone {
        case .success: .circleCheck
        case .warning: .triangleAlert
        case .error: .circleAlert
        case .info: .info
        }
        RCToast.show(toast.title, message: toast.message, tone: toast.tone, icon: icon, in: view.window)
    }

    /// Asks before a destructive action. Resolves to false when cancelled or
    /// when the dialog is torn down without a choice.
    func confirm(_ confirmation: AdminConfirmation) async -> Bool {
        await withCheckedContinuation { continuation in
            let once = AdminResumeOnce(continuation)
            let finish: @MainActor (Bool) -> Void = { once.resume($0) }
            RCDialog.present(
                title: confirmation.title,
                message: confirmation.message,
                icon: confirmation.glyph,
                tone: confirmation.isDestructive ? .danger : .accent,
                actions: [
                    RCDialogAction("Cancel", style: .cancel) { finish(false) },
                    RCDialogAction(confirmation.actionTitle, style: confirmation.isDestructive ? .destructive : .primary) { finish(true) },
                ],
                from: self,
                onFinish: { finish(false) }
            )
        }
    }

    /// Biometrics or passcode before a sensitive action. Cancelling aborts
    /// quietly; a failure explains itself.
    func confirmDeviceOwner(reason: String) async -> Bool {
        switch await environment.deviceOwnerAuthentication.authenticate(reason: reason) {
        case .authorized:
            return true
        case .cancelled:
            return false
        case let .failed(message):
            showToast(AdminToast(title: "Not confirmed", message: message, tone: .error))
            return false
        }
    }

    /// Runs one administration action end to end: optional confirmation,
    /// optional device-owner authentication, the operation, then a toast for
    /// the result or the failure. Returns the result, or nil when the action
    /// did not happen.
    ///
    /// ```swift
    /// await perform(
    ///     confirmation: AdminConfirmation(title: "Revoke device access?", message: "“\(name)” will be …", actionTitle: "Revoke access"),
    ///     success: { _ in AdminToast(title: "\(name) access revoked") }
    /// ) { try await self.admin.devices.revoke(id: id) }
    /// ```
    @discardableResult
    func perform<Output: Sendable>(
        confirmation: AdminConfirmation? = nil,
        ownerReason: String? = nil,
        success: ((Output) -> AdminToast?)? = nil,
        _ operation: () async throws -> Output
    ) async -> Output? {
        // The relay the user is looking at now. A relay switch while the
        // dialog or the system prompt is up must not send the action to the
        // relay selected afterwards, so the request is bound to this one.
        guard let relay = admin.context else { return nil }
        if let confirmation, !(await confirm(confirmation)) { return nil }
        if let ownerReason, !(await confirmDeviceOwner(reason: ownerReason)) { return nil }
        do {
            let output = try await admin.run(on: relay, operation)
            RCHaptics.play(.success)
            if let toast = success?(output) { showToast(toast) }
            return output
        } catch {
            let failure = RelayAdminFailure(error)
            guard !failure.isSilent else { return nil }
            RCHaptics.play(.error)
            showToast(AdminToast(title: "Action failed", message: failure.message, tone: .error))
            return nil
        }
    }

    /// Opens a route on the main navigation stack (drill-downs from embedded
    /// sections push over the hub).
    func open(_ route: AppRoute) {
        environment.router.push(route)
    }

#if DEBUG
    var stateGlyphForTesting: RCIconGlyph { stateView.icon }
#endif
}

/// Resumes a continuation exactly once: dialog handlers and `onFinish` can both fire.
@MainActor
private final class AdminResumeOnce {
    private var continuation: CheckedContinuation<Bool, Never>?

    init(_ continuation: CheckedContinuation<Bool, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: Bool) {
        continuation?.resume(returning: value)
        continuation = nil
    }
}

/// Rows are controls; a drag that starts on one must still scroll.
@MainActor
final class AdminScrollView: UIScrollView {
    override func touchesShouldCancel(in view: UIView) -> Bool { true }
}
