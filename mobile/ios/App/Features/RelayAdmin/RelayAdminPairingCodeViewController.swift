import Combine
import RctlClient
import UIKit

/// A one-time pairing code for another phone or tablet to scan. The code is
/// a secret: it never enters a route, a log or the shared pasteboard, and the
/// screen is covered while the app is inactive. Every way out (Done, Back,
/// the edge swipe, the VoiceOver escape) closes the code on the relay unless
/// the relay already said it is closed: neither a controller that looks like
/// the claimant nor the phone's clock is proof. After a relay switch or loss
/// of administration no request may reach that relay, so the code expires on
/// its own.
/// The screen stays awake while the code is active, and switches to a calm
/// confirmation when the new controller appears.
@MainActor
final class RelayAdminPairingCodeViewController: AdminPageViewController {
    private let pairing: ControllerPairingPayload
    /// The QR payload, dropped when the screen goes away for good.
    private var payload: Data?
    /// The relay the code was created on; closing it is bound to that relay.
    private let relay: RelayAdminContext
    private let scopes: [ControllerScope]
    private let knownControllerIDs: Set<String>
    /// For recognizing the claimant on screen only; see the type comment.
    private let createdAt = Date()

    private var pairedName: String?
    /// The relay answered a close: the code is gone there (closed, claimed or expired).
    private var isClosedOnRelay = false
    private var isClosing = false
    private var shield: SecretSnapshotShield?
    private var ticker: Timer?
    private var tickCount = 0
    private var previousIdleTimerDisabled: Bool?
    private var isViewVisible = false
    private var isSceneActive = false
    private var lifecycleObservation: AnyCancellable?
    private var state: RelayAdminPairingCodeState?
    private var renderedQRSide: CGFloat = 0

    private let plate = UIView()
    private let qrView = UIImageView()
    private let confirmation = RelayAdminPairingConfirmationView()
    private let expiredCallout = RCCallout(text: RelayAdminPairingCodeState.expiredMessage, icon: .history, tone: .danger)
    private let details = RCSection(title: "Details")
    private let relayRow = RCKeyValueRow(label: "Relay", valueIsMonospaced: true)
    private let expiresRow = RCKeyValueRow(label: "Expires")
    private let identityRow = RCKeyValueRow(label: "Relay identity", valueIsMonospaced: true)
    private let protocolRow = RCKeyValueRow(label: "Protocol")
    private let copyButton = RCButton(title: "Copy code", icon: .copy, variant: .secondary, size: .large)
    private let doneButton = RCButton(title: "Done", variant: .primary, size: .large)
    private lazy var edgeSwipe: UIScreenEdgePanGestureRecognizer = {
        let recognizer = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(edgeSwiped(_:)))
        return recognizer
    }()

    init(environment: AppEnvironment, pairing: ControllerPairingPayload, relay: RelayAdminContext, scopes: [ControllerScope],
         knownControllerIDs: Set<String>) {
        self.pairing = pairing
        payload = try? RelayAdminPairingCodeState.payload(pairing)
        self.relay = relay
        self.scopes = scopes
        self.knownControllerIDs = knownControllerIDs
        super.init(environment: environment, title: "Scan to pair", subtitle: RelayAdminPairingCodeState.instructions)
    }

    override var observedStores: [any RelayAdminStoring] { [admin.controllers] }
    override var pollingStores: [any RelayAdminStoring] { [admin.controllers] }

    /// Until the relay confirmed the close, an edge swipe runs the same close
    /// as Back (see `edgeSwiped`) so the screen can stay when closing fails.
    override var allowsInteractivePop: Bool { isClosedOnRelay && !isClosing }

    /// Counting down and scannable.
    private var isActive: Bool { !isClosedOnRelay && state?.phase == .active }

    override func viewDidLoad() {
        super.viewDidLoad()
        shield = SecretSnapshotShield(protecting: view)
        plate.backgroundColor = .white
        plate.layer.cornerRadius = RCRadius.lg
        plate.layer.cornerCurve = .continuous
        plate.isAccessibilityElement = true
        plate.accessibilityLabel = "Pairing code"
        plate.accessibilityTraits = .image
        plate.accessibilityIdentifier = "admin-pairing-qr"
        qrView.contentMode = .center
        qrView.layer.magnificationFilter = .nearest
        plate.addSubview(qrView)
        confirmation.accessibilityIdentifier = "admin-pairing-paired"
        confirmation.isHidden = true
        expiredCallout.accessibilityIdentifier = "admin-pairing-expired"
        details.group.separatorInset = 12
        details.onHeightChange = { [weak self] _ in self?.setNeedsContentLayout(animated: UIView.inheritedAnimationDuration > 0) }
        expiresRow.accessibilityIdentifier = "admin-pairing-expires"
        details.setItems([relayRow, expiresRow, identityRow, protocolRow].enumerated().map {
            RCListGroupView.Item(id: String($0.offset), view: $0.element)
        }, animated: false)
        copyButton.accessibilityIdentifier = "admin-pairing-copy"
        copyButton.onTap = { [weak self] in self?.copyCode() }
        doneButton.accessibilityIdentifier = "admin-pairing-done"
        doneButton.onTap = { [weak self] in self?.finish() }
        edgeSwipe.edges = view.effectiveUserInterfaceLayoutDirection == .rightToLeft ? .right : .left
        view.addGestureRecognizer(edgeSwipe)
        [plate, confirmation, expiredCallout, details, copyButton, doneButton].forEach(contentView.addSubview)

        isSceneActive = environment.lifecycle.isActive
        lifecycleObservation = environment.lifecycle.$isActive
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] active in
                MainActor.assumeIsolated { self?.sceneActivityChanged(active) }
            }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        isViewVisible = true
        acquireIdleTimerIfNeeded()
        startTicker()
    }

    override func accessibilityPerformEscape() -> Bool {
        guard !isClosing else { return false }
        finish()
        return true
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        isViewVisible = false
        restoreIdleTimer()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        stopTicker()
        guard navigationController == nil || isMovingFromParent else { return }
        // Gone for good (stack replaced, administration closed): close a code
        // nobody can see any more, and drop it from memory. Errors cannot be
        // shown here. After a relay switch or loss of administration the
        // binding refuses to send anything, and the code expires on its own.
        lifecycleObservation = nil
        shield?.invalidate()
        payload = nil
        qrView.image = nil
        if !isClosedOnRelay {
            isClosedOnRelay = true
            let admin = admin
            let relay = relay
            let id = pairing.pairingID
            Task { try? await admin.run(on: relay) { try await admin.controllers.closePairing(id: id) } }
        }
    }

    private func sceneActivityChanged(_ active: Bool) {
        isSceneActive = active
        if active {
            guard isViewVisible else { return }
            renderer.renderNow()
            acquireIdleTimerIfNeeded()
            startTicker()
        } else {
            // Idle means idle: pause countdown/polling and release screen wake lock while inactive.
            stopTicker()
            restoreIdleTimer()
        }
    }

    private func acquireIdleTimerIfNeeded() {
        // Awake only while the scene is active and someone may still be scanning.
        if isSceneActive, isActive, previousIdleTimerDisabled == nil {
            previousIdleTimerDisabled = UIApplication.shared.isIdleTimerDisabled
            UIApplication.shared.isIdleTimerDisabled = true
        }
    }

    private func restoreIdleTimer() {
        guard let previous = previousIdleTimerDisabled else { return }
        UIApplication.shared.isIdleTimerDisabled = previous
        previousIdleTimerDisabled = nil
    }

    // MARK: Clock

    private func startTicker() {
        guard isSceneActive, ticker == nil, !isClosedOnRelay, state?.phase ?? .active == .active else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            MainActor.assumeIsolated {
                self.tickCount += 1
                self.setNeedsRender()
                // Faster than the list's polling, so the confirmation follows a claim closely.
                if self.tickCount % 3 == 0, self.isActive {
                    Task { await self.admin.controllers.refreshIfStale(maxAge: 2.5) }
                }
            }
        }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    private func stopTicker() {
        ticker?.invalidate()
        ticker = nil
    }

    // MARK: Render

    override func renderContent(animated: Bool) {
        let now = Date()
        if pairedName == nil, !isClosing, let controllers = admin.controllers.value,
           let claimed = RelayAdminPairingCodeState.claimedController(in: controllers, knownIDs: knownControllerIDs,
                                                                      createdAt: createdAt, scopes: scopes) {
            pairedName = claimed.name
            RCHaptics.play(.success)
            UIAccessibility.post(notification: .announcement, argument: "Paired with \(claimed.name)")
        }
        let next = RelayAdminPairingCodeState(pairing: pairing, pairedName: pairedName, now: now)
        let previous = state
        state = next
        if next.phase != .active {
            // Nothing counts down any more, and nobody needs the screen awake.
            ticker?.invalidate()
            ticker = nil
            restoreIdleTimer()
        }

        relayRow.configure(RCKeyValueRow.Content(label: "Relay", value: next.relay, valueIsMonospaced: true), animated: false)
        expiresRow.configure(RCKeyValueRow.Content(label: "Expires", value: next.expires, tone: next.isExpired ? .danger : .primary), animated: false)
        identityRow.configure(RCKeyValueRow.Content(label: "Relay identity", value: next.relayIdentity, valueIsMonospaced: true), animated: false)
        protocolRow.configure(RCKeyValueRow.Content(label: "Protocol", value: next.protocolVersion), animated: false)

        let paired: String? = if case let .paired(name) = next.phase { name } else { nil }
        confirmation.isHidden = paired == nil
        if let paired { confirmation.configure(name: paired) }
        plate.isHidden = paired != nil
        expiredCallout.isHidden = !next.isExpired
        copyButton.isHidden = paired != nil
        copyButton.isEnabled = next.canCopy && !isClosing
        doneButton.isEnabled = !isClosing
        topBar.backButton.isEnabled = !isClosing
        // The system back swipe takes over once nothing needs closing.
        edgeSwipe.isEnabled = !isClosedOnRelay
        plate.accessibilityValue = next.isExpired ? RelayAdminPairingCodeState.expiredMessage : "Expires \(next.expires)"

        let dimmed: CGFloat = next.isExpired ? 0.18 : 1
        if qrView.alpha != dimmed {
            if animated { RCMotion.animate(duration: RCMotion.quickDuration) { self.qrView.alpha = dimmed } } else { qrView.alpha = dimmed }
        }
        if previous?.phase != next.phase, animated, paired != nil {
            confirmation.alpha = 0
            RCMotion.animate(duration: 0.24) { self.confirmation.alpha = 1 }
        }
    }

    private func renderQRIfNeeded(side: CGFloat) {
        guard side > 0, abs(side - renderedQRSide) > 0.5, let payload else { return }
        renderedQRSide = side
        qrView.image = QRCodeRenderer.image(for: payload, side: side)
    }

    // MARK: Commands

    private func copyCode() {
        guard state?.canCopy == true, let payload else { return }
        SecretPasteboard.copy(String(decoding: payload, as: UTF8.self))
        RCHaptics.play(.success)
        showToast(AdminToast(title: "Pairing data copied", message: "Available on this phone for two minutes."))
    }

    override func handleBack() {
        finish()
    }

    @objc private func edgeSwiped(_ recognizer: UIScreenEdgePanGestureRecognizer) {
        guard recognizer.state == .began, !isClosedOnRelay else { return }
        finish()
    }

    /// Done, Back, the edge swipe and the VoiceOver escape: the code is
    /// closed on the relay first, also when it looks claimed or expired here.
    /// The relay's 404 for a claimed or expired code counts as closed; any
    /// other failure keeps the screen so the code is not left open unseen.
    private func finish() {
        guard !isClosing else { return }
        guard !isClosedOnRelay else {
            pop()
            return
        }
        isClosing = true
        doneButton.setLoading(true, animated: true)
        setNeedsRender()
        let admin = admin
        let relay = relay
        let id = pairing.pairingID
        Task { @MainActor [weak self] in
            do {
                try await admin.run(on: relay) { try await admin.controllers.closePairing(id: id) }
                guard let self else { return }
                isClosedOnRelay = true
                isClosing = false
                pop()
            } catch {
                guard let self else { return }
                isClosing = false
                doneButton.setLoading(false, animated: true)
                let failure = RelayAdminFailure(error)
                if failure.isSilent {
                    // Administration was reset (relay switched); the router closes this screen.
                    isClosedOnRelay = true
                } else {
                    RCHaptics.play(.error)
                    showToast(AdminToast(title: "Could not close pairing", message: failure.message, tone: .error))
                }
                setNeedsRender()
            }
        }
    }

    private func pop() {
        restoreIdleTimer()
        guard navigationController?.topViewController === self else { return }
        environment.router.pop()
    }

#if DEBUG
    var holdsCodeForTesting: Bool { payload != nil || qrView.image != nil }
    var isTickerRunningForTesting: Bool { ticker != nil }
    var isViewVisibleForTesting: Bool { isViewVisible }
#endif

    // MARK: Layout

    override func layoutContent(width: CGFloat) -> CGFloat {
        let rtl = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        func mirrored(_ rect: CGRect) -> CGRect {
            rtl ? CGRect(x: width - rect.maxX, y: rect.minY, width: rect.width, height: rect.height) : rect
        }
        func height(_ view: UIView, _ width: CGFloat) -> CGFloat {
            ceil(view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
        }
        // Side by side when the column has room for a scannable code and the facts.
        let sideBySide = width >= 560
        let plateSide = sideBySide ? min(280, floor(width * 0.46)) : min(width, 320)
        renderQRIfNeeded(side: plateSide)
        let plateX = sideBySide ? 0 : floor((width - plateSide) / 2)
        let plateFrame = CGRect(x: plateX, y: 0, width: plateSide, height: plateSide)
        plate.frame = mirrored(plateFrame)
        qrView.frame = plate.bounds
        let confirmationHeight = max(height(confirmation, sideBySide ? plateSide : width), sideBySide ? plateSide : 0)
        confirmation.frame = mirrored(CGRect(x: 0, y: 0, width: sideBySide ? plateSide : width, height: confirmationHeight))
        let mediaBottom = confirmation.isHidden ? plateFrame.maxY : confirmation.frame.maxY

        var x: CGFloat = 0
        var columnWidth = width
        var y = mediaBottom + RCSpace.xl
        if sideBySide {
            x = plateSide + RCSpace.xxl
            columnWidth = width - x
            y = 0
        }
        func place(_ view: UIView, gap: CGFloat) {
            guard !view.isHidden else { return }
            let h = height(view, columnWidth)
            view.frame = mirrored(CGRect(x: x, y: y, width: columnWidth, height: h))
            view.layoutIfNeeded()
            y += h + gap
        }
        place(expiredCallout, gap: RCSpace.lg)
        place(details, gap: RCSpace.xl)
        place(copyButton, gap: RCSpace.md)
        place(doneButton, gap: 0)
        return max(y, mediaBottom)
    }
}

/// Shown instead of the code once a controller claimed it.
@MainActor
private final class RelayAdminPairingConfirmationView: RCView {
    private let tile = RCIconTile(glyph: .badgeCheck, tone: .success, side: 56)
    private let titleLabel = RCLabel("Paired", style: .title2, alignment: .center)
    private let messageLabel = RCLabel(style: .callout, color: RCColor.textSecondary, lines: 0, alignment: .center)

    override func setUp() {
        isAccessibilityElement = true
        accessibilityTraits = .staticText
        [tile, titleLabel, messageLabel].forEach {
            $0.isAccessibilityElement = false
            addSubview($0)
        }
    }

    func configure(name: String) {
        messageLabel.text = "“\(name)” can now use this relay with the permissions you chose."
        accessibilityLabel = "Paired"
        accessibilityValue = messageLabel.text
        setNeedsLayout()
    }

    private func heights(width: CGFloat) -> (title: CGFloat, message: CGFloat) {
        let fit = CGSize(width: width, height: .greatestFiniteMagnitude)
        return (ceil(titleLabel.sizeThatFits(fit).height), ceil(messageLabel.sizeThatFits(fit).height))
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let measured = heights(width: size.width)
        return CGSize(width: size.width, height: RCSpace.xl + tile.side + RCSpace.lg + measured.title + RCSpace.xs + measured.message + RCSpace.xl)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let measured = heights(width: bounds.width)
        let total = tile.side + RCSpace.lg + measured.title + RCSpace.xs + measured.message
        var y = max(RCSpace.xl, floor((bounds.height - total) / 2))
        tile.frame = CGRect(x: floor((bounds.width - tile.side) / 2), y: y, width: tile.side, height: tile.side)
        y = tile.frame.maxY + RCSpace.lg
        titleLabel.frame = CGRect(x: 0, y: y, width: bounds.width, height: measured.title)
        messageLabel.frame = CGRect(x: 0, y: titleLabel.frame.maxY + RCSpace.xs, width: bounds.width, height: measured.message)
    }
}
