import RctlClient
import UIKit

/// Pushed screen that shows a freshly created enrollment token once.
/// Protected by `SecretSnapshotShield`; clears the token from memory and views
/// when closed, and never revokes on close.
@MainActor
final class RelayAdminEnrollmentTokenViewController: RCViewController, UIScrollViewDelegate {
    private let titleText: String
    private let expiryNote: String
    private let copyToastTitle: String
    private var created: RelayAdminCreatedEnrollment?
    private(set) var snapshotShield: SecretSnapshotShield?

    /// Injectable for tests so secret copies never mutate the shared simulator pasteboard.
    var pasteboard: SecretPasteboardWriting = UIPasteboard.general
    /// Testable seam for Share; production presents `UIActivityViewController`.
    /// Shows the configured share sheet; tests capture it instead.
    var presentShareSheet: (@MainActor (_ sheet: UIActivityViewController, _ sourceView: UIView) -> Void)?

    // MARK: Views

    private let topBar = RCTopBar()
    private let scrollView = AdminScrollView()
    private let largeTitle = RCLargeTitleView(title: "Token created")
    private let envBlock = EnrollmentEnvBlockView()
    private let copyButton = RCButton(title: "Copy", icon: .copy, variant: .secondary, size: .medium)
    private let shareButton = RCButton(title: "Share", icon: .share, variant: .secondary, size: .medium)
    private let noteCallout = RCCallout(text: "", icon: .shieldAlert, tone: .accent)
    private let doneButton = RCButton(title: "Done", variant: .primary, size: .large)

    private var copyFeedbackGeneration = 0
    private var didTrimPairForm = false

    private static let copyFeedbackDuration: TimeInterval = 1.8

    init(created: RelayAdminCreatedEnrollment) {
        self.created = created
        let state = RelayAdminEnrollmentTokenState(created: created)
        titleText = state.title
        expiryNote = state.expiryNote
        copyToastTitle = state.copyToastTitle
        super.init(chrome: .adaptive)
        title = titleText
    }

    // MARK: Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        snapshotShield = SecretSnapshotShield(protecting: view)

        scrollView.alwaysBounceVertical = true
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.delegate = self
        view.addSubview(scrollView)

        largeTitle.title = titleText
        if let created {
            envBlock.configure(relayURL: created.relayURL, token: created.token)
        }

        copyButton.accessibilityIdentifier = "admin-enrollment-token-copy"
        copyButton.onTap = { [weak self] in self?.copyConfig() }

        shareButton.accessibilityIdentifier = "admin-enrollment-token-share"
        shareButton.onTap = { [weak self] in self?.shareConfig() }

        noteCallout.text = expiryNote
        noteCallout.accessibilityIdentifier = "admin-enrollment-token-note"

        doneButton.accessibilityIdentifier = "admin-enrollment-token-done"
        doneButton.onTap = { [weak self] in self?.close() }

        [largeTitle, envBlock, copyButton, shareButton, noteCallout, doneButton].forEach(scrollView.addSubview)

        topBar.title = titleText
        topBar.contentColumnWidth = RCLayout.maxFormWidth
        topBar.showsBackButton = true
        topBar.onBack = { [weak self] in self?.close() }
        view.addSubview(topBar)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        trimPairFormFromStackIfNeeded()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent || isBeingDismissed {
            clearSecret()
        }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.preferredContentSizeCategory != previousTraitCollection?.preferredContentSizeCategory {
            view.setNeedsLayout()
        }
    }

    override func accessibilityPerformEscape() -> Bool {
        close()
        return true
    }

    // MARK: Actions

    func copyConfig() {
        guard let created else { return }
        SecretPasteboard.copy(created.relayEnvironment, to: pasteboard)
        RCHaptics.play(.success)
        showCopiedFeedback()
        RCToast.show(copyToastTitle, tone: .success, icon: .circleCheck, in: view.window)
    }

    func shareConfig() {
        guard let created else { return }
        // No system Copy: the shared pasteboard syncs and never expires.
        let sheet = SecretShareSheet.make(items: [created.relayEnvironment])
        if let presentShareSheet {
            presentShareSheet(sheet, shareButton)
            return
        }
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = shareButton
            popover.sourceRect = shareButton.bounds
        }
        present(sheet, animated: true)
    }

    func close() {
        // Closing does not revoke the enrollment token.
        clearSecret()
        guard let navigationController else { return }
        let stack = navigationController.viewControllers
        if let selfIndex = stack.firstIndex(of: self), selfIndex > 1,
           stack[selfIndex - 1] is RelayAdminEnrollmentPairViewController {
            navigationController.popToViewController(stack[selfIndex - 2], animated: true)
        } else {
            navigationController.popViewController(animated: true)
        }
    }

    /// Drops the secret from memory and clears the view and snapshot shield.
    func clearSecret() {
        copyFeedbackGeneration += 1
        created = nil
        envBlock.clearSecret()
        snapshotShield?.invalidate()
        snapshotShield = nil
    }

    private func showCopiedFeedback() {
        copyFeedbackGeneration += 1
        let generation = copyFeedbackGeneration
        copyButton.title = "Copied"
        copyButton.icon = .check
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.copyFeedbackDuration) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.copyFeedbackGeneration == generation else { return }
                self.copyButton.title = "Copy"
                self.copyButton.icon = .copy
            }
        }
    }

    /// Removes the completed Pair a device form right below this screen once
    /// the push finishes, so Done, Back and edge swipe return straight to Enrollment.
    private func trimPairFormFromStackIfNeeded() {
        guard !didTrimPairForm, let navigationController else { return }
        if let coordinator = navigationController.transitionCoordinator {
            coordinator.animate(alongsideTransition: nil) { [weak self] _ in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.trimPairFormFromStackIfNeeded() }
                }
            }
            return
        }
        let stack = navigationController.viewControllers
        guard let selfIndex = stack.firstIndex(of: self), selfIndex > 0,
              stack[selfIndex - 1] is RelayAdminEnrollmentPairViewController else { return }
        didTrimPairForm = true
        var updated = stack
        updated.remove(at: selfIndex - 1)
        navigationController.setViewControllers(updated, animated: false)
    }

    // MARK: Layout

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutContent()
    }

    private func layoutContent() {
        let bounds = view.bounds
        let safe = view.safeAreaInsets
        scrollView.frame = bounds
        let barHeight = topBar.preferredHeight(safeAreaTop: safe.top)
        topBar.frame = CGRect(x: 0, y: 0, width: bounds.width, height: barHeight)

        let inset = RCLayout.columnInset(width: bounds.width, safeArea: safe, maxWidth: RCLayout.maxFormWidth)
        let x = inset.left
        let width = max(0, bounds.width - inset.left - inset.right)
        let fit = CGSize(width: width, height: .greatestFiniteMagnitude)
        var y = barHeight + RCSpace.xs

        let titleHeight = ceil(largeTitle.sizeThatFits(fit).height)
        largeTitle.frame = CGRect(x: x, y: y, width: width, height: titleHeight)
        y = largeTitle.frame.maxY + RCSpace.xl

        let envHeight = ceil(envBlock.sizeThatFits(fit).height)
        envBlock.frame = CGRect(x: x, y: y, width: width, height: envHeight)
        y = envBlock.frame.maxY + RCSpace.md

        let halfWidth = floor((width - RCSpace.md) / 2)
        let copyNatural = copyButton.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude))
        let shareNatural = shareButton.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude))
        let sideBySide = !traitCollection.preferredContentSizeCategory.isAccessibilityCategory
            && copyNatural.width <= halfWidth
            && shareNatural.width <= halfWidth

        if sideBySide {
            let buttonHeight = max(RCButton.Size.medium.height, ceil(max(copyNatural.height, shareNatural.height)))
            let rtl = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
            let firstX = rtl ? x + width - halfWidth : x
            let secondX = rtl ? x : x + halfWidth + RCSpace.md
            copyButton.frame = CGRect(x: firstX, y: y, width: halfWidth, height: buttonHeight)
            shareButton.frame = CGRect(x: secondX, y: y, width: width - halfWidth - RCSpace.md, height: buttonHeight)
            y += buttonHeight
        } else {
            let copyHeight = max(RCButton.Size.medium.height, ceil(copyButton.sizeThatFits(fit).height))
            copyButton.frame = CGRect(x: x, y: y, width: width, height: copyHeight)
            y = copyButton.frame.maxY + RCSpace.sm
            let shareHeight = max(RCButton.Size.medium.height, ceil(shareButton.sizeThatFits(fit).height))
            shareButton.frame = CGRect(x: x, y: y, width: width, height: shareHeight)
            y = shareButton.frame.maxY
        }

        y += RCSpace.xl
        let noteHeight = ceil(noteCallout.sizeThatFits(fit).height)
        noteCallout.frame = CGRect(x: x, y: y, width: width, height: noteHeight)
        y = noteCallout.frame.maxY + RCSpace.xxl

        let doneHeight = max(RCButton.Size.large.height, ceil(doneButton.sizeThatFits(fit).height))
        doneButton.frame = CGRect(x: x, y: y, width: width, height: doneHeight)
        y = doneButton.frame.maxY

        let total = ceil(y + max(safe.bottom, RCSpace.lg) + RCSpace.xxxl)
        if scrollView.contentSize != CGSize(width: bounds.width, height: total) {
            scrollView.contentSize = CGSize(width: bounds.width, height: total)
        }
        scrollView.verticalScrollIndicatorInsets = UIEdgeInsets(top: barHeight, left: 0, bottom: safe.bottom, right: 0)
        updateTopBarProgress()
    }

    private func updateTopBarProgress() {
        topBar.setScrollProgress(largeTitle.collapseProgress(in: scrollView, topBarHeight: topBar.bounds.height))
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateTopBarProgress()
    }

#if DEBUG
    var hasSecretInMemoryForTesting: Bool { created != nil }
    var envTextForTesting: String { envBlock.textView.text ?? "" }
    var envTextViewForTesting: AdminSecretTextView? { envBlock.textView }
    var copyButtonTitleForTesting: String? { copyButton.title }
#endif
}
