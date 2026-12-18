import RctlClient
import UIKit

/// Base for the Controllers area's pushed screens that are not routes: the
/// Pair controller form, the pairing code and the permissions editor. Secrets
/// and drafts never live in routes, so these screens are pushed directly; the
/// router still closes them with the rest of administration because they sit
/// above an administration route on the stack.
///
/// Provides the top bar with Back, a collapsing large title with subtitle, a
/// scroll view, frame layout in a readable column, keyboard avoidance,
/// store observation and polling while visible.
@MainActor
class RelayAdminControllerPageViewController: RCViewController, UIScrollViewDelegate {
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
    private(set) var isVisible = false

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
    /// Readable column width: forms use the narrow one.
    var columnMaxWidth: CGFloat { RCLayout.maxContentWidth }

    func renderContent(animated: Bool) {}

    /// Lays out `contentView`'s subviews for `width` and returns the height used.
    func layoutContent(width: CGFloat) -> CGFloat { 0 }

    /// Back button. Subclasses that must finish something first override it.
    func handleBack() {
        environment.router.pop()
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
        topBar.contentColumnWidth = columnMaxWidth
        topBar.onBack = { [weak self] in self?.handleBack() }
        view.addSubview(topBar)
        for store in observedStores { renderer.observe(store) }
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
        isVisible = true
        if pollingTokens.isEmpty { pollingTokens = pollingStores.map { $0.beginPolling() } }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        isVisible = false
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        pollingTokens.forEach { $0.end() }
        pollingTokens = []
        renderer.suspend()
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

    /// Re-runs layout after content changed height (inside a spring when animated).
    func setNeedsContentLayout(animated: Bool) {
        guard isViewLoaded, view.bounds.width > 0 else { return }
        if animated, view.window != nil {
            RCMotion.animate(RCMotion.standard) { [weak self] in self?.layoutPage() }
        } else {
            layoutPage()
        }
    }

    // MARK: Layout

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let bounds = view.bounds
        scrollView.frame = bounds
        topBar.frame = CGRect(x: 0, y: 0, width: bounds.width, height: topBar.preferredHeight(safeAreaTop: view.safeAreaInsets.top))
        layoutPage()
    }

    /// The content column's leading edge and width in the scroll view.
    var columnFrame: (x: CGFloat, width: CGFloat) {
        let inset = RCLayout.columnInset(width: view.bounds.width, safeArea: view.safeAreaInsets, maxWidth: columnMaxWidth)
        return (inset.left, max(0, view.bounds.width - inset.left - inset.right))
    }

    private func layoutPage() {
        let bounds = view.bounds
        let safe = view.safeAreaInsets
        let column = columnFrame
        let fit = CGSize(width: column.width, height: .greatestFiniteMagnitude)
        let top = topBar.preferredHeight(safeAreaTop: safe.top)
        largeTitle.frame = CGRect(x: column.x, y: top + RCSpace.xs, width: column.width, height: largeTitle.sizeThatFits(fit).height)
        let contentTop = largeTitle.frame.maxY + RCSpace.xl
        contentView.frame.origin = CGPoint(x: column.x, y: contentTop)
        contentView.frame.size.width = column.width
        let height = ceil(layoutContent(width: column.width))
        contentView.frame.size.height = height
        let bottom = max(safe.bottom, keyboardOverlap)
        let total = ceil(contentTop + height + bottom + RCSpace.xxxl)
        if scrollView.contentSize != CGSize(width: bounds.width, height: total) {
            scrollView.contentSize = CGSize(width: bounds.width, height: total)
        }
        scrollView.verticalScrollIndicatorInsets = UIEdgeInsets(top: top, left: 0, bottom: bottom, right: 0)
        updateTopBarProgress()
    }

    // MARK: Scrolling

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateTopBarProgress()
    }

    private func updateTopBarProgress() {
        topBar.setScrollProgress(largeTitle.collapseProgress(in: scrollView, topBarHeight: topBar.bounds.height))
    }

    /// Scrolls `view` (inside `contentView`) into the visible area above the keyboard.
    func reveal(_ target: UIView, animated: Bool) {
        let rect = target.convert(target.bounds, to: scrollView).insetBy(dx: 0, dy: -RCSpace.lg)
        let top = topBar.frame.height
        let visible = scrollView.bounds.height - top - max(keyboardOverlap, view.safeAreaInsets.bottom)
        guard visible > 0 else { return }
        var offset = scrollView.contentOffset.y
        if rect.maxY > offset + top + visible { offset = rect.maxY - top - visible }
        if rect.minY < offset + top { offset = rect.minY - top }
        let maximum = max(0, scrollView.contentSize.height - scrollView.bounds.height)
        offset = min(max(0, offset), maximum)
        guard abs(offset - scrollView.contentOffset.y) > 0.5 else { return }
        scrollView.setContentOffset(CGPoint(x: 0, y: offset), animated: animated)
    }

    /// The control that should stay visible while the keyboard is up.
    func viewToRevealAboveKeyboard() -> UIView? { nil }

    @objc private func keyboardWillChangeFrame(_ notification: Notification) {
        guard isViewLoaded, let window = view.window, let info = notification.userInfo,
              let endFrame = (info[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue else { return }
        let frame = view.convert(endFrame, from: window.screen.coordinateSpace)
        // A floating or undocked iPad keyboard covers nothing at the bottom edge.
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

/// A short, centered empty or unavailable message inside a page.
@MainActor
final class RelayAdminControllerNoticeView: RCView {
    private let icon = RCIconView(.circleAlert, pointSize: 28)
    private let titleLabel = RCLabel(style: .headline, alignment: .center)
    private let messageLabel = RCLabel(style: .callout, color: RCColor.textSecondary, lines: 0, alignment: .center)

    override func setUp() {
        isAccessibilityElement = true
        accessibilityTraits = .staticText
        [icon, titleLabel, messageLabel].forEach {
            $0.isAccessibilityElement = false
            addSubview($0)
        }
    }

    func configure(glyph: RCIconGlyph, title: String, message: String) {
        icon.glyph = glyph
        titleLabel.text = title
        messageLabel.text = message
        accessibilityLabel = title
        accessibilityValue = message
        setNeedsLayout()
    }

    override func updateAppearance() {
        icon.tintColor = RCColor.textTertiary
    }

    private func heights(width: CGFloat) -> (title: CGFloat, message: CGFloat) {
        let fit = CGSize(width: width, height: .greatestFiniteMagnitude)
        return (ceil(titleLabel.sizeThatFits(fit).height), ceil(messageLabel.sizeThatFits(fit).height))
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let measured = heights(width: size.width)
        return CGSize(width: size.width, height: RCSpace.xl + icon.pointSize + RCSpace.md + measured.title + RCSpace.xs + measured.message + RCSpace.xl)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let measured = heights(width: bounds.width)
        let side = icon.pointSize
        icon.frame = RCLayout.pixelAligned(CGRect(x: (bounds.width - side) / 2, y: RCSpace.xl, width: side, height: side))
        titleLabel.frame = CGRect(x: 0, y: icon.frame.maxY + RCSpace.md, width: bounds.width, height: measured.title)
        messageLabel.frame = CGRect(x: 0, y: titleLabel.frame.maxY + RCSpace.xs, width: bounds.width, height: measured.message)
    }
}
