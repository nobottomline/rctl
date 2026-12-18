import UIKit

/// The two permission forms (create a link, change a link) on the shared
/// page frame. What is theirs: the commit bar pinned to the bottom, a wide
/// page on iPad so details and permissions sit side by side and the picker
/// can show its categories column, and holding Back while a request runs.
///
/// They are pushed by the guest section (never routed); the router closes
/// them with the rest of administration when access is lost.
@MainActor
class RelayAdminGuestFormViewController: AdminPageViewController {
    let footer: RelayAdminGuestFooterBar
#if DEBUG
    private var didApplyDebugScroll = false
#endif

    /// A request is running: Back, the swipe and the controls wait for it.
    var isBusy = false {
        didSet { if isBusy != oldValue { setNeedsRender() } }
    }

    /// Widest page; beyond it the form centers. Wider than the section
    /// column so the picker's categories column fits beside the details.
    static let maximumWideWidth: CGFloat = 1_040
    /// Narrowest window that gets two columns (an iPad in portrait or a wide split).
    static let wideMinimumWidth: CGFloat = 760

    init(environment: AppEnvironment, title: String, intro: String, buttonTitle: String, buttonIcon: RCIconGlyph?) {
        footer = RelayAdminGuestFooterBar(buttonTitle: buttonTitle, icon: buttonIcon)
        super.init(environment: environment, title: title, subtitle: intro)
    }

    // MARK: Hooks

    /// The commit bar's button.
    func submit() {}

    // MARK: Page

    /// Details beside permissions.
    var isWide: Bool {
        isViewLoaded && traitCollection.horizontalSizeClass == .regular && view.bounds.width >= Self.wideMinimumWidth
    }

    override var columnMaxWidth: CGFloat { isWide ? Self.maximumWideWidth : RCLayout.maxFormWidth }
    override var titleSpacing: CGFloat { RCSpace.xxl }
    override var pollingStores: [any RelayAdminStoring] { observedStores }
    override var allowsInteractivePop: Bool { !isBusy }

    override func viewDidLoad() {
        footer.button.onTap = { [weak self] in self?.submit() }
        view.addSubview(footer)
        super.viewDidLoad()
        // The bar stays above the scrolling content and below the top bar.
        view.insertSubview(footer, belowSubview: topBar)
    }

    override func layoutPinnedBar(columnInsets: (left: CGFloat, right: CGFloat), keyboardOverlap: CGFloat) -> CGFloat {
        let bounds = view.bounds
        footer.columnInsets = columnInsets
        footer.bottomInset = keyboardOverlap > 0 ? 0 : view.safeAreaInsets.bottom
        let height = footer.sizeThatFits(CGSize(width: bounds.width, height: .greatestFiniteMagnitude)).height
        footer.frame = CGRect(x: 0, y: bounds.height - keyboardOverlap - height, width: bounds.width, height: height)
        return height
    }

    override func handleBack() {
        guard !isBusy else { return }
        super.handleBack()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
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
}
