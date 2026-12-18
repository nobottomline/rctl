import RctlClient
import UIKit

/// Chooses whether a device accepts direct LAN connections ("LAN + Relay")
/// or only relay connections ("Relay only").
///
/// The sheet reads the current mode, preselects it, and applies a change
/// after device-owner authentication. While the change is saving it cannot
/// be closed: the device restarts its listener and the result must be seen.
/// An unchanged choice closes without a request.
@MainActor
final class RelayAdminDeviceLocalAccessViewController: UIViewController, RCSheetScrollable {
    private let device: RelayAdminDevice
    private let detail: RelayAdminDeviceDetail
    /// The screen that opened the sheet. Administration closing can take it
    /// away while a prompt or request is running.
    private weak var host: AdminSectionViewController?
    private let admin: RelayAdminModel
    private let onApplied: (() -> Void)?
    private lazy var renderer = RenderScheduler { [weak self] in self?.render() }

    private let scrollView = UIScrollView()
    private let titleLabel = RCLabel(style: .title2, lines: 0)
    private let messageLabel = RCLabel(style: .subheadline, color: RCColor.textSecondary, lines: 0)
    private let lanCard = RelayAdminDeviceOptionCard(title: RelayAdminLocalAccessChoice.lanAndRelay.title,
                                                     detail: RelayAdminLocalAccessChoice.lanAndRelay.detail)
    private let relayCard = RelayAdminDeviceOptionCard(title: RelayAdminLocalAccessChoice.relayOnly.title,
                                                       detail: RelayAdminLocalAccessChoice.relayOnly.detail)
    private let warning = RCCallout(text: RelayAdminLocalAccessCopy.relayOnlyWarning, icon: .triangleAlert, tone: .accent)
    private let notice = RCCallout(text: "", icon: .info, tone: .neutral)
    private let failure = RCCallout(text: "", icon: .circleAlert, tone: .danger)
    private let cancelButton = RCButton(title: "Cancel", variant: .secondary, size: .large)
    private let applyButton = RCButton(title: "Apply mode", variant: .primary, size: .large)

    /// The user's pick; until then the current mode is shown selected.
    private var picked: RelayAdminLocalAccessChoice?
    private var failureText: String?
    private var isSaving = false
    /// The device-owner prompt is up: Apply, Cancel and the cards wait.
    private var isAuthenticating = false
    /// A failed Apply may still have reached the device; the mode is read
    /// again before Apply is offered.
    private var isRereading = false
    /// A failed apply may still have reached the device; until a later read
    /// succeeds the stored mode is not trusted, so Apply always sends.
    private var modeUncertain = false
    private var finished = false
    private var applyTask: Task<Void, Never>?

    private var isBusy: Bool { isSaving || isAuthenticating }

    private static let padding: CGFloat = RCSpace.xxl
    private static let topPadding: CGFloat = RCSpace.xxxl

    init(device: RelayAdminDevice, detail: RelayAdminDeviceDetail, host: AdminSectionViewController, onApplied: (() -> Void)?) {
        self.device = device
        self.detail = detail
        self.host = host
        admin = host.admin
        self.onApplied = onApplied
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    var sheetScrollView: UIScrollView? { scrollView }

    private var current: RelayAdminLocalAccessChoice? {
        guard !modeUncertain else { return nil }
        return detail.localAccess.value.map { RelayAdminLocalAccessChoice(enabled: $0.enabled) }
    }

    private var selected: RelayAdminLocalAccessChoice? { picked ?? current }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = RCColor.surface
        view.accessibilityIdentifier = "admin-device-local-access-sheet"
        scrollView.alwaysBounceVertical = false
        scrollView.contentInsetAdjustmentBehavior = .never
        view.addSubview(scrollView)

        titleLabel.text = RelayAdminLocalAccessCopy.title
        titleLabel.accessibilityTraits = .header
        messageLabel.text = RelayAdminLocalAccessCopy.message(name: device.name)
        lanCard.accessibilityIdentifier = "admin-local-access-lan"
        relayCard.accessibilityIdentifier = "admin-local-access-relay-only"
        lanCard.onSelect = { [weak self] in self?.pick(.lanAndRelay) }
        relayCard.onSelect = { [weak self] in self?.pick(.relayOnly) }
        warning.accessibilityIdentifier = "admin-local-access-warning"
        failure.accessibilityIdentifier = "admin-local-access-error"
        cancelButton.accessibilityIdentifier = "admin-local-access-cancel"
        applyButton.accessibilityIdentifier = "admin-local-access-apply"
        cancelButton.onTap = { [weak self] in self?.close() }
        applyButton.onTap = { [weak self] in self?.apply() }
        [titleLabel, messageLabel, lanCard, relayCard, warning, notice, failure, cancelButton, applyButton].forEach(scrollView.addSubview)
        view.accessibilityElements = [titleLabel, messageLabel, lanCard, relayCard, warning, notice, failure, cancelButton, applyButton]

        // A sheet reopened after a failed read does not trust the value it
        // remembers until a read succeeds.
        modeUncertain = detail.localAccess.state.failure != nil
        renderer.observe(detail.localAccess)
        renderer.renderNow()
        if !detail.localAccess.hasLoaded || detail.localAccess.state.failure != nil {
            Task { @MainActor [weak self, detail] in
                await detail.localAccess.refresh()
                if case .loaded = detail.localAccess.state { self?.modeUncertain = false }
                self?.render()
            }
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        renderer.resume()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        renderer.suspend()
        if isBeingDismissed || presentingViewController == nil {
            // Closed from outside (administration ended): a pending prompt is
            // dismissed with its task and nothing is sent.
            finished = true
            applyTask?.cancel()
            applyTask = nil
        }
    }

    /// Measures the content before presentation so the sheet opens at its final height.
    func prepareFittingSize(width: CGFloat) {
        loadViewIfNeeded()
        render()
        preferredContentSize = CGSize(width: width, height: layoutContent(width: width))
    }

    // MARK: State

    private func pick(_ choice: RelayAdminLocalAccessChoice) {
        guard !isBusy, picked != choice || current == nil else { return }
        picked = choice
        failureText = nil
        render()
        UIAccessibility.post(notification: .layoutChanged, argument: choice == .relayOnly ? warning : nil)
    }

    private func render() {
        let selection = selected
        lanCard.isChosen = selection == .lanAndRelay
        relayCard.isChosen = selection == .relayOnly
        lanCard.isEnabled = !isBusy
        relayCard.isEnabled = !isBusy
        setVisible(warning, selection == .relayOnly, below: notice.isHidden ? relayCard : notice)
        let loading = detail.localAccess.state.isLoading && !detail.localAccess.hasLoaded
        if loading || isRereading {
            notice.text = "Reading the current mode…"
            notice.isHidden = false
        } else if modeUncertain || (detail.localAccess.state.failure != nil && !detail.localAccess.hasLoaded) {
            notice.text = RelayAdminLocalAccessCopy.currentUnknown
            notice.isHidden = false
        } else {
            notice.isHidden = true
        }
        if let failureText { failure.text = failureText }
        setVisible(failure, failureText != nil, below: warning.isHidden ? relayCard : warning)
        cancelButton.isEnabled = !isBusy
        applyButton.isEnabled = selection != nil && !isRereading && !isAuthenticating
        applyButton.setLoading(isSaving, animated: view.window != nil)
        guard isViewLoaded, view.bounds.width > 0 else { return }
        // A new height resizes the sheet, which lays this view out inside
        // its own spring; otherwise the content moves in place.
        let height = layoutContent(width: view.bounds.width, apply: false)
        if abs(preferredContentSize.height - height) > 0.5 {
            preferredContentSize = CGSize(width: view.bounds.width, height: height)
        } else if view.window != nil {
            view.setNeedsLayout()
            RCMotion.animate(RCMotion.standard) { self.view.layoutIfNeeded() }
        }
    }

    /// A callout that appears fades in where it will rest instead of
    /// flying in from a stale frame while the sheet grows.
    private func setVisible(_ callout: UIView, _ visible: Bool, below anchor: UIView) {
        guard callout.isHidden == visible else { return }
        callout.isHidden = !visible
        guard visible, view.window != nil, anchor.bounds.width > 0 else { return }
        UIView.performWithoutAnimation {
            let height = ceil(callout.sizeThatFits(CGSize(width: anchor.bounds.width, height: .greatestFiniteMagnitude)).height)
            callout.frame = CGRect(x: anchor.frame.minX, y: anchor.frame.maxY + RCSpace.md, width: anchor.bounds.width, height: height)
            callout.alpha = 0
        }
        RCMotion.animate(duration: RCMotion.quickDuration, delay: 0.05) { callout.alpha = 1 }
    }

    // MARK: Actions

    private func close() {
        guard !isBusy else { return }
        finished = true
        RCSheet.dismiss(self)
    }

    private func apply() {
        guard !isBusy, !isRereading, applyTask == nil, let choice = selected else { return }
        guard RelayAdminLocalAccessCopy.applyChangesMode(current: current, selected: choice) else {
            close()
            return
        }
        // The relay this change is confirmed for, captured before the prompt.
        guard let host, let relay = admin.context else { return }
        isAuthenticating = true
        failureText = nil
        render()
        applyTask = Task { @MainActor [weak self, weak host] in
            let confirmed = await host?.confirmDeviceOwner(reason: RelayAdminLocalAccessCopy.reasonForChange(name: self?.device.name ?? "")) ?? false
            guard let self else { return }
            self.isAuthenticating = false
            guard confirmed, !Task.isCancelled, !self.finished else {
                self.applyTask = nil
                self.render()
                return
            }
            await self.save(choice, on: relay)
            self.applyTask = nil
        }
    }

    private func save(_ choice: RelayAdminLocalAccessChoice, on relay: RelayAdminContext) async {
        isSaving = true
        render()
        do {
            let admin = admin
            let access = try await admin.run(on: relay) { try await admin.devices.setLocalAccess(id: device.id, enabled: choice.enabled) }
            isSaving = false
            finished = true
            RCHaptics.play(.success)
            // The answer is the new mode; the device then restarts its
            // listener, so it is read again once it is back.
            detail.localAccess.replaceValue(access)
            rereadLocalAccess(on: relay, after: RelayAdminDevicesStore.localAccessSettleDelay)
            let host = host
            let onApplied = onApplied
            RCSheet.dismiss(self) {
                host?.showToast(RelayAdminLocalAccessCopy.toast(for: choice))
                onApplied?()
            }
        } catch {
            isSaving = false
            let failure = RelayAdminFailure(error)
            guard !failure.isSilent else {
                render()
                return
            }
            RCHaptics.play(.error)
            failureText = failure.message
            self.failure.accessibilityHint = failure.accessibilityHint
            // The request may have reached the device before it failed: show
            // the mode it reports now before offering Apply again.
            picked = nil
            isRereading = true
            modeUncertain = true
            render()
            UIAccessibility.post(notification: .announcement, argument: failureText)
            let detail = detail
            Task { @MainActor [weak self] in
                await detail.localAccess.refresh()
                guard let self else { return }
                self.isRereading = false
                // Only a completed successful read settles what the device runs now.
                if case .loaded = detail.localAccess.state { self.modeUncertain = false }
                self.render()
            }
        }
    }

    /// Reads the mode again after `delay`, only while `relay` is still the
    /// selected relay (the detail store would otherwise ask another relay).
    private func rereadLocalAccess(on relay: RelayAdminContext, after delay: TimeInterval) {
        let detail = detail
        Task { @MainActor [weak admin] in
            try? await Task.sleep(seconds: delay)
            guard let admin, relay.hasSameIdentity(as: admin.context) else { return }
            await detail.localAccess.refresh()
        }
    }

    // MARK: Layout

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        scrollView.frame = view.bounds
        let height = layoutContent(width: view.bounds.width)
        scrollView.contentSize = CGSize(width: view.bounds.width, height: height + view.safeAreaInsets.bottom)
        if abs(preferredContentSize.height - height) > 0.5 {
            // Dynamic Type or width changes; resize on the next turn, outside this layout pass.
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, abs(self.preferredContentSize.height - height) > 0.5 else { return }
                    self.preferredContentSize = CGSize(width: self.view.bounds.width, height: height)
                }
            }
        }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.preferredContentSizeCategory != previousTraitCollection?.preferredContentSizeCategory {
            view.setNeedsLayout()
        }
    }

    /// Lays out (or with `apply: false` only measures) the content for
    /// `width` and returns its height.
    @discardableResult
    private func layoutContent(width: CGFloat, apply: Bool = true) -> CGFloat {
        let safe = isViewLoaded ? view.safeAreaInsets : .zero
        let left = Self.padding + safe.left
        let right = Self.padding + safe.right
        let column = max(0, width - left - right)
        let fit = CGSize(width: column, height: .greatestFiniteMagnitude)
        func place(_ view: UIView, at y: inout CGFloat, gap: CGFloat) {
            guard !view.isHidden else { return }
            let height = ceil(view.sizeThatFits(fit).height)
            if apply { view.frame = CGRect(x: left, y: y, width: column, height: height) }
            y += height + gap
        }
        var y = Self.topPadding
        place(titleLabel, at: &y, gap: RCSpace.sm)
        place(messageLabel, at: &y, gap: RCSpace.xl)
        place(lanCard, at: &y, gap: RCSpace.md)
        place(relayCard, at: &y, gap: RCSpace.lg)
        place(notice, at: &y, gap: RCSpace.md)
        place(warning, at: &y, gap: RCSpace.md)
        place(failure, at: &y, gap: RCSpace.md)
        y += RCSpace.sm

        // Side by side when both titles fit; stacked at large text sizes.
        let gap = RCSpace.md
        let half = (column - gap) / 2
        let halfFit = CGSize(width: half, height: .greatestFiniteMagnitude)
        let stacked = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
            || applyButton.sizeThatFits(halfFit).height > RCButton.Size.large.height + 0.5
            || cancelButton.sizeThatFits(halfFit).height > RCButton.Size.large.height + 0.5
        if stacked {
            let applyHeight = max(RCButton.Size.large.height, ceil(applyButton.sizeThatFits(fit).height))
            if apply { applyButton.frame = CGRect(x: left, y: y, width: column, height: applyHeight) }
            y += applyHeight + RCSpace.sm
            let cancelHeight = max(RCButton.Size.large.height, ceil(cancelButton.sizeThatFits(fit).height))
            if apply { cancelButton.frame = CGRect(x: left, y: y, width: column, height: cancelHeight) }
            y += cancelHeight
        } else {
            let rtl = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
            let height = RCButton.Size.large.height
            if apply {
                cancelButton.frame = CGRect(x: rtl ? left + half + gap : left, y: y, width: half, height: height)
                applyButton.frame = CGRect(x: rtl ? left : left + half + gap, y: y, width: half, height: height)
            }
            y += height
        }
        return ceil(y + RCSpace.xxl)
    }
}

extension RelayAdminLocalAccessCopy {
    static func reasonForChange(name: String) -> String { RelayAdminDeviceCopy.localAccessReason(name: name) }
}
