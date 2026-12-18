import RctlClient
import UIKit

/// Base for administration screens that are pushed but are not routes:
/// forms and drafts (Pair controller, permissions, guest links) and screens
/// that hold a secret (the pairing code). Secrets and drafts never live in
/// routes; the router still closes these screens with the rest of
/// administration because they sit above an administration route.
///
/// Provides the top bar with Back, a collapsing large title with subtitle, a
/// scroll view, frame layout in a column, an optional bar pinned to the
/// bottom edge, keyboard avoidance, store observation and polling while
/// visible. Sections with loading, empty and failed states use
/// `AdminSectionViewController` instead; these pages show data that is
/// already loaded and keep editing state the section base does not have.
@MainActor
class AdminPageViewController: RCViewController, UIScrollViewDelegate {
    let environment: AppEnvironment
    var admin: RelayAdminModel { environment.relayAdmin }

    let topBar = RCTopBar()
    let scrollView = AdminScrollView()
    let largeTitle: RCLargeTitleView
    /// Subclass content, laid out by `layoutContent(width:)` at the column width.
    let contentView = UIView()

    private(set) lazy var renderer = RenderScheduler { [weak self] in self?.render() }
    private var hasRendered = false
    private var pollingTokens: [RelayAdminPollingToken] = []
    private var keyboardOverlap: CGFloat = 0
    /// Height covered at the bottom by the pinned bar, the keyboard or the safe area.
    private var coveredBottom: CGFloat = 0

    init(environment: AppEnvironment, title: String, subtitle: String? = nil) {
        self.environment = environment
        largeTitle = RCLargeTitleView(title: title, subtitle: subtitle)
        super.init(chrome: .adaptive)
        self.title = title
    }

    // MARK: Hooks

    /// Stores whose changes re-render the screen.
    var observedStores: [any RelayAdminStoring] { [] }
    /// Stores polled while the screen is visible.
    var pollingStores: [any RelayAdminStoring] { [] }
    /// Column width; read on every layout pass, so it may follow the window.
    var columnMaxWidth: CGFloat { RCLayout.maxContentWidth }
    /// Gap between the large title and the content.
    var titleSpacing: CGFloat { RCSpace.xl }

    func renderContent(animated: Bool) {}

    /// Lays out `contentView`'s subviews for `width` and returns the height used.
    func layoutContent(width: CGFloat) -> CGFloat { 0 }

    /// A bar pinned to the bottom edge that rides above the keyboard (a
    /// form's commit bar). Place it and return its height; 0 means none.
    func layoutPinnedBar(columnInsets: (left: CGFloat, right: CGFloat), keyboardOverlap: CGFloat) -> CGFloat { 0 }

    /// Back button and the VoiceOver escape gesture. Subclasses that must
    /// finish something first override it.
    func handleBack() {
        navigationController?.popViewController(animated: true)
    }

    /// The view kept visible while the keyboard is up. Defaults to the
    /// container of the focused text input.
    func viewToRevealAboveKeyboard() -> UIView? {
        Self.firstResponder(in: contentView).map { $0.superview ?? $0 }
    }

    // MARK: Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        scrollView.alwaysBounceVertical = true
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.keyboardDismissMode = .interactive
        scrollView.delegate = self
        scrollView.showsHorizontalScrollIndicator = false
        view.addSubview(scrollView)
        scrollView.addSubview(largeTitle)
        scrollView.addSubview(contentView)
        topBar.title = title
        topBar.showsBackButton = true
        topBar.onBack = { [weak self] in self?.handleBack() }
        view.addSubview(topBar)
        for store in observedStores { renderer.observe(store) }
        renderer.observe(admin)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillChangeFrame(_:)),
                                               name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        renderer.renderNow()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        renderer.resume()
        renderer.setNeedsRender()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if pollingTokens.isEmpty { pollingTokens = pollingStores.map { $0.beginPolling() } }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        pollingTokens.forEach { $0.end() }
        pollingTokens = []
        renderer.suspend()
    }

    override func accessibilityPerformEscape() -> Bool {
        guard allowsInteractivePop else { return false }
        handleBack()
        return true
    }

    /// Renders on the next run-loop turn (after local state changed).
    func setNeedsRender() {
        renderer.setNeedsRender()
    }

    private func render() {
        let animated = hasRendered && view.window != nil
        hasRendered = true
        renderContent(animated: animated)
        setNeedsContentLayout(animated: animated)
    }

    /// Re-runs layout after content changed height. Inside a running
    /// animation (a section growing) the layout joins it.
    func setNeedsContentLayout(animated: Bool) {
        guard isViewLoaded, view.bounds.width > 0 else { return }
        if animated, view.window != nil, UIView.inheritedAnimationDuration == 0 {
            RCMotion.animate(RCMotion.standard) { [weak self] in self?.layoutPage() }
        } else {
            layoutPage()
        }
    }

    // MARK: Layout

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutPage()
    }

    private func layoutPage() {
        let bounds = view.bounds
        let safe = view.safeAreaInsets
        let maxWidth = columnMaxWidth
        let inset = RCLayout.columnInset(width: bounds.width, safeArea: safe, maxWidth: maxWidth)
        let width = max(0, bounds.width - inset.left - inset.right)
        scrollView.frame = bounds
        let barHeight = topBar.preferredHeight(safeAreaTop: safe.top)
        if topBar.contentColumnWidth != maxWidth { topBar.contentColumnWidth = maxWidth }
        topBar.frame = CGRect(x: 0, y: 0, width: bounds.width, height: barHeight)

        let pinned = layoutPinnedBar(columnInsets: inset, keyboardOverlap: keyboardOverlap)
        let fit = CGSize(width: width, height: .greatestFiniteMagnitude)
        largeTitle.frame = CGRect(x: inset.left, y: barHeight + RCSpace.xs, width: width, height: largeTitle.sizeThatFits(fit).height)
        let contentTop = largeTitle.frame.maxY + titleSpacing
        let height = ceil(layoutContent(width: width))
        contentView.frame = CGRect(x: inset.left, y: contentTop, width: width, height: height)

        let contentSize: CGSize
        if pinned > 0 {
            // The bar covers the bottom: content scrolls under it, inset by its height.
            coveredBottom = pinned + keyboardOverlap
            contentSize = CGSize(width: bounds.width, height: ceil(contentView.frame.maxY + RCSpace.xxl))
            if scrollView.contentInset.bottom != coveredBottom { scrollView.contentInset.bottom = coveredBottom }
        } else {
            coveredBottom = max(safe.bottom, keyboardOverlap)
            contentSize = CGSize(width: bounds.width, height: ceil(contentView.frame.maxY + coveredBottom + RCSpace.xxxl))
        }
        if scrollView.contentSize != contentSize { scrollView.contentSize = contentSize }
        let indicators = UIEdgeInsets(top: barHeight, left: 0, bottom: coveredBottom, right: 0)
        if scrollView.verticalScrollIndicatorInsets != indicators { scrollView.verticalScrollIndicatorInsets = indicators }
        updateTopBarProgress()
    }

    // MARK: Scrolling

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateTopBarProgress()
    }

    private func updateTopBarProgress() {
        topBar.setScrollProgress(largeTitle.collapseProgress(in: scrollView, topBarHeight: topBar.bounds.height))
    }

    /// Scrolls `target` (inside `contentView`) into the area above the keyboard and the pinned bar.
    func reveal(_ target: UIView, animated: Bool) {
        let rect = target.convert(target.bounds, to: scrollView).insetBy(dx: 0, dy: -RCSpace.lg)
        let top = topBar.frame.height
        let visible = scrollView.bounds.height - top - coveredBottom
        guard visible > 0 else { return }
        var offset = scrollView.contentOffset.y
        if rect.maxY > offset + top + visible { offset = rect.maxY - top - visible }
        if rect.minY < offset + top { offset = rect.minY - top }
        let maximum = max(0, scrollView.contentSize.height + scrollView.contentInset.bottom - scrollView.bounds.height)
        offset = min(max(0, offset), maximum)
        guard abs(offset - scrollView.contentOffset.y) > 0.5 else { return }
        scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: offset), animated: animated)
    }

    @objc private func keyboardWillChangeFrame(_ notification: Notification) {
        guard isViewLoaded, let window = view.window, let info = notification.userInfo,
              let endFrame = (info[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue else { return }
        let frame = view.convert(endFrame, from: window.screen.coordinateSpace)
        // Only a keyboard docked to the bottom edge covers content; a floating
        // or undocked iPad keyboard leaves the layout alone.
        let docked = frame.intersects(view.bounds) && frame.maxY >= view.bounds.maxY - 1
        let overlap = docked ? max(0, view.bounds.maxY - frame.minY) : 0
        guard abs(overlap - keyboardOverlap) > 0.5 else { return }
        keyboardOverlap = overlap
        let duration = (info[UIResponder.keyboardAnimationDurationUserInfoKey] as? NSNumber)?.doubleValue ?? 0.25
        let curve = (info[UIResponder.keyboardAnimationCurveUserInfoKey] as? NSNumber)?.uintValue ?? 7
        let options = UIView.AnimationOptions(rawValue: curve << 16).union([.beginFromCurrentState, .allowUserInteraction])
        UIView.animate(withDuration: duration, delay: 0, options: options) {
            self.layoutPage()
            if overlap > 0, let target = self.viewToRevealAboveKeyboard() { self.reveal(target, animated: false) }
        }
    }

    private static func firstResponder(in view: UIView) -> UIView? {
        if view.isFirstResponder { return view }
        for subview in view.subviews {
            if let found = firstResponder(in: subview) { return found }
        }
        return nil
    }

    // MARK: Feedback

    func showToast(_ toast: AdminToast) {
        let icon: RCIconGlyph = switch toast.tone {
        case .success: .circleCheck
        case .warning: .triangleAlert
        case .error: .circleAlert
        case .info: .info
        }
        RCToast.show(toast.title, message: toast.message, tone: toast.tone, icon: icon, in: view.window)
    }

    /// Biometrics or passcode before granting access or creating a secret.
    /// Cancelling aborts quietly; a failure explains itself.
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
}
