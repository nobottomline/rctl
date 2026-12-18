import UIKit

/// Shared frame of the two permission forms (create a link, change a link):
/// top bar and collapsing title, a scroll view, and a commit bar pinned to
/// the bottom that rides above the keyboard.
///
/// The section base keeps content in the 620 pt reading column; these forms
/// need a wider page on iPad so details and permissions sit side by side and
/// the picker can show its categories column, so they keep their own frame.
/// They are pushed by the guest section (never routed); the router closes
/// them with the rest of administration when access is lost.
@MainActor
class RelayAdminGuestFormViewController: RCViewController, UIScrollViewDelegate {
    let environment: AppEnvironment
    var admin: RelayAdminModel { environment.relayAdmin }

    let topBar = RCTopBar()
    let scrollView = AdminScrollView()
    let largeTitle: RCLargeTitleView
    /// Subclass content, laid out by `layoutForm(width:wide:)`.
    let contentView = UIView()
    let footer: RelayAdminGuestFooterBar

    private(set) lazy var renderer = RenderScheduler { [weak self] in self?.render() }
    private var pollingTokens: [RelayAdminPollingToken] = []
    private var keyboardOverlap: CGFloat = 0
    private var hasRendered = false
    private(set) var isWide = false
#if DEBUG
    private var didApplyDebugScroll = false
#endif

    /// A request is running: Back, the swipe and the controls wait for it.
    var isBusy = false {
        didSet { if isBusy != oldValue { renderer.setNeedsRender() } }
    }

    /// Widest page; beyond it the form centers.
    static let maximumWideWidth: CGFloat = 1_040
    /// Narrowest window that gets two columns (an iPad in portrait or a wide split).
    static let wideMinimumWidth: CGFloat = 760

    init(environment: AppEnvironment, title: String, intro: String, buttonTitle: String, buttonIcon: RCIconGlyph?) {
        self.environment = environment
        largeTitle = RCLargeTitleView(title: title, subtitle: intro)
        footer = RelayAdminGuestFooterBar(buttonTitle: buttonTitle, icon: buttonIcon)
        super.init(chrome: .adaptive)
        self.title = title
    }

    // MARK: Hooks

    /// Stores whose changes re-render the form and that poll while it is visible.
    var observedStores: [any RelayAdminStoring] { [] }

    /// Diff the stores and the form state into the subviews.
    func renderForm(animated: Bool) {}

    /// Place subviews inside `contentView`; returns the content height.
    func layoutForm(width: CGFloat, wide: Bool) -> CGFloat { 0 }

    /// The commit bar's button.
    func submit() {}

    // MARK: Lifecycle

    override var allowsInteractivePop: Bool { !isBusy }

    override func viewDidLoad() {
        super.viewDidLoad()
        scrollView.alwaysBounceVertical = true
        scrollView.keyboardDismissMode = .interactive
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.delegate = self
        scrollView.showsHorizontalScrollIndicator = false
        view.addSubview(scrollView)
        [largeTitle, contentView].forEach(scrollView.addSubview)
        footer.button.onTap = { [weak self] in self?.submit() }
        view.addSubview(footer)
        topBar.title = title
        topBar.showsBackButton = true
        topBar.onBack = { [weak self] in self?.goBack() }
        view.addSubview(topBar)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillChangeFrame(_:)),
                                               name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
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
        if pollingTokens.isEmpty { pollingTokens = observedStores.map { $0.beginPolling() } }
#if DEBUG
        // Screenshot hook: `--rctl-admin-guests-scroll=<pt>` scrolls the form once.
        if !didApplyDebugScroll, let value = DebugLaunch.argument("rctl-admin-guests-scroll").flatMap(Double.init) {
            didApplyDebugScroll = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let maximum = max(0, self.scrollView.contentSize.height + self.scrollView.contentInset.bottom - self.scrollView.bounds.height)
                    self.scrollView.contentOffset.y = min(CGFloat(value), maximum)
                }
            }
        }
#endif
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        pollingTokens.forEach { $0.end() }
        pollingTokens = []
        renderer.suspend()
    }

    override func accessibilityPerformEscape() -> Bool {
        guard !isBusy else { return false }
        goBack()
        return true
    }

    func goBack() {
        guard !isBusy else { return }
        navigationController?.popViewController(animated: true)
    }

    // MARK: Render

    private func render() {
        let animated = hasRendered && view.window != nil
        hasRendered = true
        renderForm(animated: animated)
        guard view.bounds.width > 0 else { return }
        if animated {
            RCMotion.animate(RCMotion.standard) { [weak self] in self?.layoutPage() }
        } else {
            layoutPage()
        }
    }

    /// Re-runs layout after content changed height (inside the caller's animation when animated).
    func setNeedsFormLayout(animated: Bool) {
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
        isWide = traitCollection.horizontalSizeClass == .regular && bounds.width >= Self.wideMinimumWidth
        let maxWidth = isWide ? Self.maximumWideWidth : RCLayout.maxFormWidth
        let inset = RCLayout.columnInset(width: bounds.width, safeArea: safe, maxWidth: maxWidth)
        let width = max(0, bounds.width - inset.left - inset.right)
        scrollView.frame = bounds
        let barHeight = topBar.preferredHeight(safeAreaTop: safe.top)
        topBar.contentColumnWidth = maxWidth
        topBar.frame = CGRect(x: 0, y: 0, width: bounds.width, height: barHeight)

        footer.columnInsets = inset
        footer.bottomInset = keyboardOverlap > 0 ? 0 : safe.bottom
        let footerHeight = footer.sizeThatFits(CGSize(width: bounds.width, height: .greatestFiniteMagnitude)).height
        footer.frame = CGRect(x: 0, y: bounds.height - keyboardOverlap - footerHeight, width: bounds.width, height: footerHeight)

        let fit = CGSize(width: width, height: .greatestFiniteMagnitude)
        largeTitle.frame = CGRect(x: inset.left, y: barHeight + RCSpace.xs, width: width, height: largeTitle.sizeThatFits(fit).height)
        let top = largeTitle.frame.maxY + RCSpace.xxl
        let height = ceil(layoutForm(width: width, wide: isWide))
        contentView.frame = CGRect(x: inset.left, y: top, width: width, height: height)
        let contentSize = CGSize(width: bounds.width, height: ceil(contentView.frame.maxY + RCSpace.xxl))
        if scrollView.contentSize != contentSize { scrollView.contentSize = contentSize }
        let covered = footerHeight + keyboardOverlap
        if scrollView.contentInset.bottom != covered { scrollView.contentInset.bottom = covered }
        let indicators = UIEdgeInsets(top: barHeight, left: 0, bottom: covered, right: 0)
        if scrollView.verticalScrollIndicatorInsets != indicators { scrollView.verticalScrollIndicatorInsets = indicators }
        updateTopBarProgress()
    }

    private func updateTopBarProgress() {
        topBar.setScrollProgress(largeTitle.collapseProgress(in: scrollView, topBarHeight: topBar.bounds.height))
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateTopBarProgress()
    }

    // MARK: Keyboard

    @objc private func keyboardWillChangeFrame(_ notification: Notification) {
        guard isViewLoaded, let window = view.window, let info = notification.userInfo,
              let endFrame = (info[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue else { return }
        let duration = (info[UIResponder.keyboardAnimationDurationUserInfoKey] as? NSNumber)?.doubleValue ?? 0.25
        let curve = (info[UIResponder.keyboardAnimationCurveUserInfoKey] as? NSNumber)?.uintValue ?? 7
        let frame = view.convert(endFrame, from: window.screen.coordinateSpace)
        // Only a keyboard docked to the bottom edge covers content; a floating
        // or undocked iPad keyboard leaves the layout alone.
        let docked = frame.intersects(view.bounds) && frame.maxY >= view.bounds.maxY - 1
        let overlap = docked ? max(0, view.bounds.maxY - frame.minY) : 0
        guard abs(overlap - keyboardOverlap) > 0.5 else { return }
        keyboardOverlap = overlap
        let options = UIView.AnimationOptions(rawValue: curve << 16).union([.beginFromCurrentState, .allowUserInteraction])
        UIView.animate(withDuration: duration, delay: 0, options: options) {
            self.layoutPage()
            if overlap > 0 { self.revealFirstResponder() }
        }
    }

    /// Keeps the focused input above the keyboard and the commit bar.
    private func revealFirstResponder() {
        guard let responder = Self.firstResponder(in: contentView) else { return }
        let rect = responder.convert(responder.bounds, to: scrollView).insetBy(dx: 0, dy: -RCSpace.lg)
        let top = topBar.frame.height
        let visible = scrollView.bounds.height - top - scrollView.contentInset.bottom
        guard visible > 0 else { return }
        var offset = scrollView.contentOffset.y
        if rect.maxY > offset + top + visible { offset = rect.maxY - top - visible }
        if rect.minY < offset + top { offset = rect.minY - top }
        let maximum = max(0, scrollView.contentSize.height + scrollView.contentInset.bottom - scrollView.bounds.height)
        scrollView.contentOffset.y = min(max(0, offset), maximum)
    }

    private static func firstResponder(in view: UIView) -> UIView? {
        if view.isFirstResponder { return view.superview ?? view }
        for subview in view.subviews {
            if let found = firstResponder(in: subview) { return found }
        }
        return nil
    }

    // MARK: Feedback

    func showToast(_ title: String, message: String? = nil, tone: RCToast.Tone) {
        let icon: RCIconGlyph = switch tone {
        case .success: .circleCheck
        case .warning: .triangleAlert
        case .error: .circleAlert
        case .info: .info
        }
        RCToast.show(title, message: message, tone: tone, icon: icon, in: view.window)
    }

    /// Biometrics or passcode before granting access. Cancel aborts quietly.
    func confirmDeviceOwner(reason: String) async -> Bool {
        switch await environment.deviceOwnerAuthentication.authenticate(reason: reason) {
        case .authorized:
            return true
        case .cancelled:
            return false
        case let .failed(message):
            showToast("Not confirmed", message: message, tone: .error)
            return false
        }
    }
}
