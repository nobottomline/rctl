import Combine
import RctlClient
import UIKit

/// Shows a new guest link once: the full URL, Share, a local-only expiring
/// Copy, and a QR code for handing it over in person. Closing never revokes
/// the access (the list does that). The link lives only in this screen: it
/// is not routed or restored, the snapshot shield covers it while the scene
/// is inactive, and it is dropped when the screen closes.
@MainActor
final class RelayAdminGuestInvitationViewController: RCViewController, UIScrollViewDelegate {
    private let environment: AppEnvironment
    private var invitation: RelayAdminGuestInvitation?
    private let label: String
    private let device: String

    private let topBar = RCTopBar()
    private let scrollView = UIScrollView()
    private let largeTitle = RCLargeTitleView(title: RelayAdminGuestCopy.invitationTitle, subtitle: RelayAdminGuestCopy.invitationIntro)
    private let guestCard = RCSurfaceView(style: .card, cornerRadius: RCRadius.lg)
    private let guestTile = RCIconTile(glyph: .circleCheck, tone: .success, side: RCListRow.tileSide)
    private let guestLabel = RCLabel(style: .bodyStrong, lines: 2)
    private let guestDetail = RCLabel(style: .footnote, color: RCColor.textTertiary, lines: 0)
    private let linkBlock = RelayAdminGuestLinkBlock()
    // Placeholder glyph until the design system ships a share glyph.
    private let shareButton = RCButton(title: "Share link", icon: .share, variant: .accent, size: .large)
    private let copyButton = RCButton(title: "Copy link", icon: .copy, variant: .secondary, size: .medium)
    private let qrButton = RCButton(title: "Show QR code", icon: .qrCode, variant: .secondary, size: .medium)
    private let claimNote = RelayAdminGuestNoteView(icon: .history)
    private let expiryNote = RelayAdminGuestNoteView(icon: .shieldCheck)
    private let onceNote = RelayAdminGuestNoteView(icon: .eyeOff, text: RelayAdminGuestCopy.shownOnce)
    private let doneButton = RCButton(title: "Done", variant: .secondary, size: .small)
    private var shield: SecretSnapshotShield?
    nonisolated(unsafe) private var ticker: Task<Void, Never>?
    nonisolated(unsafe) private var copiedReset: Task<Void, Never>?
    private var isViewVisible = false
    private var isSceneActive = false
    private var lifecycleObservation: AnyCancellable?

    deinit {
        ticker?.cancel()
        copiedReset?.cancel()
    }

    /// How long "Copied" stays on the button.
    static let copiedDuration: TimeInterval = 2

    init(environment: AppEnvironment, invitation: RelayAdminGuestInvitation, label: String, device: String) {
        self.environment = environment
        self.invitation = invitation
        self.label = label
        self.device = device
        super.init(chrome: .adaptive)
        title = RelayAdminGuestCopy.invitationTitle
    }

    /// The link while the screen shows it (tests).
    var invitationURL: String? { invitation?.invitationURL }

    // MARK: Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        shield = SecretSnapshotShield(protecting: view)
        scrollView.alwaysBounceVertical = true
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.delegate = self
        view.addSubview(scrollView)

        guestLabel.text = label
        guestDetail.text = "\(device) · \(RelayAdminGuestCopy.invitationShareHint.lowercasedFirst)"
        guestCard.isAccessibilityElement = true
        guestCard.accessibilityLabel = label
        guestCard.accessibilityValue = guestDetail.text
        for view in [guestTile, guestLabel, guestDetail] as [UIView] {
            view.isAccessibilityElement = false
            guestCard.contentView.addSubview(view)
        }
        linkBlock.text = invitation?.invitationURL
        shareButton.accessibilityIdentifier = "guest-invitation-share"
        shareButton.onTap = { [weak self] in self?.share() }
        copyButton.accessibilityIdentifier = "guest-invitation-copy"
        copyButton.onTap = { [weak self] in self?.copy() }
        qrButton.accessibilityIdentifier = "guest-invitation-qr"
        qrButton.onTap = { [weak self] in self?.showQRCode() }
        onceNote.accessibilityIdentifier = "guest-invitation-once"
        [largeTitle, guestCard, linkBlock, shareButton, copyButton, qrButton, claimNote, expiryNote, onceNote].forEach(scrollView.addSubview)

        doneButton.accessibilityIdentifier = "guest-invitation-done"
        doneButton.onTap = { [weak self] in self?.close() }
        topBar.title = title
        topBar.showsBackButton = false
        topBar.trailingViews = [doneButton]
        view.addSubview(topBar)
        isSceneActive = environment.lifecycle.isActive
        lifecycleObservation = environment.lifecycle.$isActive
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] active in
                MainActor.assumeIsolated { self?.sceneActivityChanged(active) }
            }
        renderNotes()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        isViewVisible = true
        startTicker()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        isViewVisible = false
        stopTicker()
        if isMovingFromParent || navigationController == nil {
            lifecycleObservation = nil
            discardSecret()
        }
    }

    private func sceneActivityChanged(_ active: Bool) {
        isSceneActive = active
        if active {
            guard isViewVisible else { return }
            renderNotes()
            startTicker()
        } else {
            stopTicker()
        }
    }

    private func startTicker() {
        guard isSceneActive, invitation != nil else { return }
        ticker?.cancel()
        ticker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(seconds: 15) } catch { return }
                self?.renderNotes()
            }
        }
    }

    private func stopTicker() {
        ticker?.cancel()
        ticker = nil
    }

#if DEBUG
    var isTickerRunningForTesting: Bool { ticker != nil }
    var isViewVisibleForTesting: Bool { isViewVisible }
#endif

    override func accessibilityPerformEscape() -> Bool {
        close()
        return true
    }

    /// Drops the link from memory and the view, and ends the shield.
    private func discardSecret() {
        copiedReset?.cancel()
        invitation = nil
        linkBlock.text = nil
        shield?.invalidate()
        shield = nil
    }

    private func close() {
        navigationController?.popViewController(animated: true)
    }

    private func renderNotes() {
        guard let invitation else { return }
        let state = RelayAdminGuestInvitationState(invitation: invitation, now: Date())
        claimNote.text = state.claim
        expiryNote.text = state.expiry
        view.setNeedsLayout()
    }

    // MARK: Actions

    private func share() {
        guard let link = invitation?.invitationURL else { return }
        let item: Any = URL(string: link) ?? link
        // No system Copy (Universal Clipboard, no expiry); Copy link covers it.
        let sheet = SecretShareSheet.make(items: [item])
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = shareButton
            popover.sourceRect = shareButton.bounds
        }
        present(sheet, animated: true)
    }

    private func copy() {
        guard let link = invitation?.invitationURL else { return }
        SecretPasteboard.copy(link)
        RCHaptics.play(.success)
        copyButton.title = "Copied"
        copyButton.icon = .check
        UIAccessibility.post(notification: .announcement, argument: "Link copied. It stays on this phone and clears in two minutes.")
        copiedReset?.cancel()
        copiedReset = Task { @MainActor [weak self] in
            do { try await Task.sleep(seconds: Self.copiedDuration) } catch { return }
            self?.copyButton.title = "Copy link"
            self?.copyButton.icon = .copy
        }
    }

    func showQRCode() {
        guard let link = invitation?.invitationURL else { return }
        let sheet = RelayAdminGuestQRCodeSheet(link: link, label: label)
        sheet.prepareFittingSize(width: min(view.bounds.width, 540))
        RCSheet.present(sheet, from: self, detents: [.fitting])
    }

    // MARK: Layout

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let bounds = view.bounds
        let safe = view.safeAreaInsets
        let inset = RCLayout.columnInset(width: bounds.width, safeArea: safe, maxWidth: RCLayout.maxFormWidth)
        let width = max(0, bounds.width - inset.left - inset.right)
        let x = inset.left
        scrollView.frame = bounds
        let barHeight = topBar.preferredHeight(safeAreaTop: safe.top)
        topBar.contentColumnWidth = RCLayout.maxFormWidth
        topBar.frame = CGRect(x: 0, y: 0, width: bounds.width, height: barHeight)

        func height(_ view: UIView, _ width: CGFloat) -> CGFloat {
            ceil(view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
        }
        var y = barHeight + RCSpace.xs
        largeTitle.frame = CGRect(x: x, y: y, width: width, height: height(largeTitle, width))
        y = largeTitle.frame.maxY + RCSpace.xxl

        let cardInsets = RCListRow.insets
        let textX = cardInsets.left + RCListRow.tileSide + RCSpace.md
        let textWidth = max(0, width - textX - cardInsets.right)
        let labelHeight = height(guestLabel, textWidth)
        let detailHeight = height(guestDetail, textWidth)
        let textHeight = labelHeight + 2 + detailHeight
        let cardHeight = max(RCListRow.tileSide, textHeight) + cardInsets.top + cardInsets.bottom
        guestCard.frame = CGRect(x: x, y: y, width: width, height: cardHeight)
        let rtl = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        func mirrored(_ rect: CGRect) -> CGRect {
            rtl ? CGRect(x: width - rect.maxX, y: rect.minY, width: rect.width, height: rect.height) : rect
        }
        guestTile.frame = mirrored(CGRect(x: cardInsets.left, y: (cardHeight - RCListRow.tileSide) / 2, width: RCListRow.tileSide, height: RCListRow.tileSide))
        let textTop = (cardHeight - textHeight) / 2
        guestLabel.frame = mirrored(CGRect(x: textX, y: textTop, width: textWidth, height: labelHeight))
        guestDetail.frame = mirrored(CGRect(x: textX, y: textTop + labelHeight + 2, width: textWidth, height: detailHeight))
        y = guestCard.frame.maxY + RCSpace.lg

        linkBlock.frame = CGRect(x: x, y: y, width: width, height: height(linkBlock, width))
        y = linkBlock.frame.maxY + RCSpace.xl

        let shareHeight = max(RCButton.Size.large.height, height(shareButton, width))
        shareButton.frame = CGRect(x: x, y: y, width: width, height: shareHeight)
        y = shareButton.frame.maxY + RCSpace.md

        let half = floor((width - RCSpace.md) / 2)
        let unbounded = CGSize(width: CGFloat.greatestFiniteMagnitude, height: RCButton.Size.medium.height)
        let fitsHalf = copyButton.sizeThatFits(unbounded).width <= half && qrButton.sizeThatFits(unbounded).width <= half
        let sideBySide = !traitCollection.preferredContentSizeCategory.isAccessibilityCategory && fitsHalf
        if sideBySide {
            let rowHeight = max(RCButton.Size.medium.height, height(copyButton, half), height(qrButton, half))
            copyButton.frame = mirrored(CGRect(x: 0, y: 0, width: half, height: rowHeight)).offsetBy(dx: x, dy: y)
            qrButton.frame = mirrored(CGRect(x: width - half, y: 0, width: half, height: rowHeight)).offsetBy(dx: x, dy: y)
            y += rowHeight
        } else {
            let copyHeight = max(RCButton.Size.medium.height, height(copyButton, width))
            copyButton.frame = CGRect(x: x, y: y, width: width, height: copyHeight)
            y = copyButton.frame.maxY + RCSpace.md
            let qrHeight = max(RCButton.Size.medium.height, height(qrButton, width))
            qrButton.frame = CGRect(x: x, y: y, width: width, height: qrHeight)
            y = qrButton.frame.maxY
        }
        y += RCSpace.xxl
        for note in [claimNote, expiryNote, onceNote] {
            note.frame = CGRect(x: x, y: y, width: width, height: height(note, width))
            y = note.frame.maxY + RCSpace.md
        }
        let contentHeight = ceil(y + max(safe.bottom, RCSpace.lg) + RCSpace.xl)
        if scrollView.contentSize.height != contentHeight { scrollView.contentSize = CGSize(width: bounds.width, height: contentHeight) }
        scrollView.verticalScrollIndicatorInsets = UIEdgeInsets(top: barHeight, left: 0, bottom: safe.bottom, right: 0)
        topBar.setScrollProgress(largeTitle.collapseProgress(in: scrollView, topBarHeight: barHeight))
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        topBar.setScrollProgress(largeTitle.collapseProgress(in: scrollView, topBarHeight: topBar.bounds.height))
    }
}

// MARK: - QR code

/// The invitation as a large QR code on a white plate, for a guest standing
/// next to the owner. Presented in a sheet over the invitation, whose shield
/// covers the whole window while the scene is inactive.
@MainActor
final class RelayAdminGuestQRCodeSheet: UIViewController, RCSheetScrollable {
    private let link: String
    private let label: String
    private let scrollView = UIScrollView()
    private let titleLabel = RCLabel(RelayAdminGuestCopy.qrTitle, style: .title2, lines: 0, alignment: .center)
    private let messageLabel = RCLabel(RelayAdminGuestCopy.qrMessage, style: .callout, color: RCColor.textSecondary, lines: 0, alignment: .center)
    private let plate = UIView()
    private let imageView = UIImageView()
    private let caption = RCLabel(style: .footnoteStrong, color: RCColor.textSecondary, lines: 2, alignment: .center)
    private let doneButton = RCButton(title: "Done", variant: .primary, size: .large)
    private static let codeSide: CGFloat = 248

    init(link: String, label: String) {
        self.link = link
        self.label = label
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    var sheetScrollView: UIScrollView? { scrollView }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = RCColor.surface
        scrollView.alwaysBounceVertical = false
        scrollView.contentInsetAdjustmentBehavior = .never
        view.addSubview(scrollView)
        titleLabel.accessibilityTraits = .header
        plate.backgroundColor = .white
        plate.applyCornerRadius(RCRadius.lg)
        imageView.image = QRCodeRenderer.image(for: Data(link.utf8), side: Self.codeSide)
        imageView.layer.magnificationFilter = .nearest
        imageView.isAccessibilityElement = true
        imageView.accessibilityLabel = "QR code for the invitation link"
        imageView.accessibilityIdentifier = "guest-invitation-qr-code"
        plate.addSubview(imageView)
        caption.text = label
        doneButton.accessibilityIdentifier = "guest-qr-done"
        doneButton.onTap = { [weak self] in
            guard let self else { return }
            RCSheet.dismiss(self)
        }
        [titleLabel, messageLabel, plate, caption, doneButton].forEach(scrollView.addSubview)
    }

    /// Measures the content before presentation so the sheet opens at its final height.
    func prepareFittingSize(width: CGFloat) {
        loadViewIfNeeded()
        preferredContentSize = CGSize(width: width, height: layout(width: width).height)
    }

    private func layout(width: CGFloat) -> (frames: [CGRect], height: CGFloat) {
        let inset = RCLayout.columnInset(width: width, safeArea: .zero, maxWidth: RCLayout.maxFormWidth)
        let inner = max(0, width - inset.left - inset.right)
        func height(_ view: UIView) -> CGFloat { ceil(view.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height) }
        var y = RCSpace.xxl
        let title = CGRect(x: inset.left, y: y, width: inner, height: height(titleLabel))
        y = title.maxY + RCSpace.sm
        let message = CGRect(x: inset.left, y: y, width: inner, height: height(messageLabel))
        y = message.maxY + RCSpace.xl
        let plateSide = min(inner, Self.codeSide + RCSpace.lg * 2)
        let plateFrame = CGRect(x: (width - plateSide) / 2, y: y, width: plateSide, height: plateSide)
        y = plateFrame.maxY + RCSpace.md
        let captionFrame = CGRect(x: inset.left, y: y, width: inner, height: height(caption))
        y = captionFrame.maxY + RCSpace.xl
        let done = CGRect(x: inset.left, y: y, width: inner, height: max(RCButton.Size.large.height, height(doneButton)))
        y = done.maxY + RCSpace.lg
        return ([title, message, plateFrame, captionFrame, done], y)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        scrollView.frame = view.bounds
        let result = layout(width: view.bounds.width)
        let views: [UIView] = [titleLabel, messageLabel, plate, caption, doneButton]
        for (view, frame) in zip(views, result.frames) { view.frame = RCLayout.pixelAligned(frame) }
        let imageSide = max(0, plate.bounds.width - RCSpace.lg * 2)
        imageView.frame = CGRect(x: RCSpace.lg, y: RCSpace.lg, width: imageSide, height: imageSide)
        // The sheet adds the bottom safe area to a fitting height; the scroll
        // extent includes it so Done clears the home indicator.
        scrollView.contentSize = CGSize(width: view.bounds.width, height: result.height + view.safeAreaInsets.bottom)
        if abs(preferredContentSize.height - result.height) > 0.5 {
            preferredContentSize = CGSize(width: view.bounds.width, height: result.height)
            RCSheet.contentSizeDidChange(for: self, animated: false)
        }
    }
}

private extension String {
    /// "Share privately…" → "share privately…".
    var lowercasedFirst: String {
        guard let first else { return self }
        return first.lowercased() + dropFirst()
    }
}
