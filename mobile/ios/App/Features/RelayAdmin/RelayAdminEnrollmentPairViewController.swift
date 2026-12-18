import RctlClient
import UIKit

/// Pushed form to pair a new device: either download a personalized `.deb`
/// package (when the relay provides packages) or create a one-time enrollment
/// token for the manual workflow.
@MainActor
final class RelayAdminEnrollmentPairViewController: RCViewController, UIScrollViewDelegate {
    private enum Operation: Equatable {
        case creatingToken
        case downloadingPackage
    }

    private let environment: AppEnvironment
    private var admin: RelayAdminModel { environment.relayAdmin }

    // Testable seams; production uses TemporaryShareFiles and navigation push.
    var presentShareSheet: (@MainActor (_ file: TemporaryShareFile, _ sourceView: UIView, _ completion: @escaping @MainActor (Bool) -> Void) -> Void)?
    var onPushTokenReveal: (@MainActor (RelayAdminCreatedEnrollment) -> Void)?

    // MARK: Views

    private let topBar = RCTopBar()
    private let scrollView = AdminScrollView()
    private let largeTitle = RCLargeTitleView(title: "Pair a device", subtitle: " ")
    private let nameField = RCTextField(label: "Device name", placeholder: "Device name", icon: .tabletSmartphone)
    private let optionsSection = RCSection(title: "Options")
    private let lifetimeRow = RCListRow(content: .init(title: "Expires after", trailing: .captionAndChevron("30 minutes")))
    private let architectureRow = RCListRow(content: .init(title: "Jailbreak", trailing: .captionAndChevron("Rootful")))
    private let errorCallout = RCCallout(text: "", icon: .triangleAlert, tone: .danger)
    private let credentialCallout = RCCallout(text: "", icon: .lock, tone: .neutral)
    private let primaryButton = RCButton(title: "Create token", icon: .plus, variant: .accent, size: .large)
    private let tokenOnlyButton = RCButton(title: "Token only", icon: .keyRound, variant: .secondary, size: .large)

    // MARK: State

    private lazy var renderer = RenderScheduler { [weak self] in self?.render() }
    private var ttlSeconds = RelayAdminChoices.defaultEnrollmentLifetime
    private var selectedArchitecture: RelayAdminPackageArchitecture?
    private(set) var renderedState: RelayAdminEnrollmentPairState?
    private var isAuthenticating = false
    private var activeOperation: Operation?
    private var operationGeneration: UInt64 = 0
    nonisolated(unsafe) private var operationTask: Task<Void, Never>?
    nonisolated(unsafe) private var overviewRefreshTask: Task<Void, Never>?
    private var pendingShareFile: TemporaryShareFile?

    deinit {
        operationTask?.cancel()
        overviewRefreshTask?.cancel()
    }
    private var progress: RCProgressHandle?
    private var errorMessage: String?
    private var errorHint: String?
    private var keyboardOverlap: CGFloat = 0

    init(environment: AppEnvironment) {
        self.environment = environment
        selectedArchitecture = environment.relayAdmin.enrollment.preferredPackageArchitecture
        super.init(chrome: .adaptive)
        title = "Pair a device"
    }

    // MARK: Lifecycle

    override var allowsInteractivePop: Bool { !isBusy }

    private var isBusy: Bool { isAuthenticating || activeOperation != nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        scrollView.alwaysBounceVertical = true
        scrollView.keyboardDismissMode = .interactive
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.delegate = self
        view.addSubview(scrollView)

        configureFields()
        configureOptions()
        configureActions()

        errorCallout.isHidden = true
        errorCallout.alpha = 0
        errorCallout.accessibilityIdentifier = "admin-enrollment-pair-error"

        credentialCallout.isHidden = true
        credentialCallout.accessibilityIdentifier = "admin-enrollment-credential-note"

        [largeTitle, nameField, optionsSection, errorCallout, credentialCallout, primaryButton, tokenOnlyButton].forEach(scrollView.addSubview)

        topBar.title = "Pair a device"
        topBar.contentColumnWidth = RCLayout.maxFormWidth
        topBar.showsBackButton = true
        topBar.onBack = { [weak self] in self?.goBack() }
        view.addSubview(topBar)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(keyboardWillChangeFrame(_:)),
            name: UIResponder.keyboardWillChangeFrameNotification,
            object: nil
        )

        renderer.observe(admin.overview)
        renderer.renderNow()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        renderer.resume()
        renderer.setNeedsRender()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        overviewRefreshTask?.cancel()
        overviewRefreshTask = Task { [weak self] in
            guard let self else { return }
            if self.admin.overview.value == nil {
                await self.admin.overview.refresh()
            } else {
                await self.admin.overview.refreshIfStale(maxAge: 60)
            }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if isMovingFromParent {
            cancelInFlightWork()
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        overviewRefreshTask?.cancel()
        overviewRefreshTask = nil
        renderer.suspend()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.preferredContentSizeCategory != previousTraitCollection?.preferredContentSizeCategory {
            view.setNeedsLayout()
        }
    }

    override func accessibilityPerformEscape() -> Bool {
        guard !isBusy else { return false }
        goBack()
        return true
    }

    // MARK: Setup

    private func configureFields() {
        let field = nameField.textField
        field.keyboardType = .default
        field.autocapitalizationType = .words
        field.autocorrectionType = .no
        field.spellCheckingType = .no
        field.returnKeyType = .done
        field.accessibilityLabel = "Device name"
        field.accessibilityHint = "Optional, up to \(RelayAdminChoices.maximumNameLength) characters."
        field.accessibilityIdentifier = "admin-enrollment-device-name"
        field.addTarget(self, action: #selector(fieldDidBeginEditing), for: .editingDidBegin)
        nameField.onChange = { [weak self] value in
            self?.handleNameChange(value)
        }
        nameField.onReturn = { true }
    }

    private func configureOptions() {
        optionsSection.group.separatorInset = 16
        optionsSection.onHeightChange = { [weak self] _ in
            guard let self, self.isViewLoaded, self.view.bounds.width > 0 else { return }
            self.layoutContent()
        }
        lifetimeRow.accessibilityIdentifier = "admin-enrollment-lifetime-row"
        lifetimeRow.accessibilityHintText = "Choose how long the enrollment credential remains valid."
        lifetimeRow.onTap = { [weak self] in self?.presentLifetimeMenu() }

        architectureRow.accessibilityIdentifier = "admin-enrollment-architecture-row"
        architectureRow.accessibilityHintText = "Choose the jailbreak package architecture."
        architectureRow.onTap = { [weak self] in self?.presentArchitectureMenu() }
    }

    private func configureActions() {
        primaryButton.onTap = { [weak self] in self?.handlePrimaryAction() }
        tokenOnlyButton.accessibilityIdentifier = "admin-enrollment-token-only"
        tokenOnlyButton.onTap = { [weak self] in self?.startCreateToken() }
    }

    // MARK: Render

    private func render() {
        let next = RelayAdminEnrollmentPairState(
            status: admin.overview.value,
            isLoadingStatus: admin.overview.state.isLoading,
            statusFailed: admin.overview.state.failure != nil,
            preferredArchitecture: selectedArchitecture,
            ttlSeconds: ttlSeconds
        )
        let animated = renderedState != nil && view.window != nil
        renderedState = next

        largeTitle.subtitle = next.description
        lifetimeRow.configure(.init(title: "Expires after", trailing: .captionAndChevron(next.lifetimeTitle)), animated: animated)

        var optionItems = [RCListGroupView.Item(id: "lifetime", view: lifetimeRow)]
        if let architectureTitle = next.architectureTitle {
            architectureRow.configure(.init(title: "Jailbreak", trailing: .captionAndChevron(architectureTitle)), animated: animated)
            optionItems.append(RCListGroupView.Item(id: "architecture", view: architectureRow))
        }
        if optionsSection.group.targetItemIDs != optionItems.map(\.id) {
            optionsSection.setItems(optionItems, animated: animated)
        }

        if let notice = next.credentialNotice {
            credentialCallout.text = notice
            credentialCallout.isHidden = false
            credentialCallout.accessibilityElementsHidden = false
        } else {
            credentialCallout.isHidden = true
            credentialCallout.accessibilityElementsHidden = true
        }

        primaryButton.title = next.primaryButtonTitle
        primaryButton.icon = next.packageAvailable ? .download : .plus
        primaryButton.accessibilityIdentifier = next.packageAvailable
            ? "admin-enrollment-download-package"
            : "admin-enrollment-create-token"

        tokenOnlyButton.isHidden = !next.showsTokenOnlyButton
        tokenOnlyButton.accessibilityElementsHidden = !next.showsTokenOnlyButton

        renderBusyState()
        guard view.bounds.width > 0 else { return }
        if animated {
            RCMotion.animate(RCMotion.standard) { [weak self] in self?.layoutContent() }
        } else {
            layoutContent()
        }
    }

    private func renderBusyState() {
        let busy = isBusy
        let packageAvailable = renderedState?.packageAvailable == true
        let creatingFromPrimary = activeOperation == .creatingToken && !packageAvailable
        let creatingFromSecondary = activeOperation == .creatingToken && packageAvailable
        let downloading = activeOperation == .downloadingPackage

        primaryButton.setLoading(creatingFromPrimary || downloading, animated: view.window != nil)
        let waiting = renderedState?.waitsForStatus ?? true
        primaryButton.isEnabled = (!busy && !waiting) || creatingFromPrimary || downloading
        tokenOnlyButton.setLoading(creatingFromSecondary, animated: view.window != nil)
        tokenOnlyButton.isEnabled = !busy || creatingFromSecondary

        nameField.isEnabled = !busy
        lifetimeRow.isEnabled = !busy
        architectureRow.isEnabled = !busy
        topBar.backButton.isEnabled = !busy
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

        func place(_ subview: UIView, height: CGFloat? = nil) {
            let measured = height ?? ceil(subview.sizeThatFits(fit).height)
            subview.frame = CGRect(x: x, y: y, width: width, height: measured)
            y += measured
        }

        place(largeTitle)
        y += RCSpace.xxl

        place(nameField)
        y += RCSpace.xl

        place(optionsSection)
        optionsSection.layoutIfNeeded()

        let errorHeight = ceil(errorCallout.sizeThatFits(fit).height)
        if errorMessage != nil {
            y += RCSpace.lg
            place(errorCallout, height: errorHeight)
        } else {
            errorCallout.frame = CGRect(x: x, y: y + RCSpace.lg, width: width, height: errorHeight)
        }

        if !credentialCallout.isHidden {
            y += RCSpace.xl
            place(credentialCallout)
        }

        y += RCSpace.xxl
        let primaryHeight = max(RCButton.Size.large.height, ceil(primaryButton.sizeThatFits(fit).height))
        place(primaryButton, height: primaryHeight)

        if !tokenOnlyButton.isHidden {
            y += RCSpace.md
            let secondaryHeight = max(RCButton.Size.large.height, ceil(tokenOnlyButton.sizeThatFits(fit).height))
            place(tokenOnlyButton, height: secondaryHeight)
        }

        let bottomPadding = max(safe.bottom, RCSpace.lg) + RCSpace.xxxl
        let total = ceil(y + bottomPadding)
        if scrollView.contentSize != CGSize(width: bounds.width, height: total) {
            scrollView.contentSize = CGSize(width: bounds.width, height: total)
        }
        applyScrollInsets()
        updateTopBarProgress()
    }

    private func applyScrollInsets() {
        let safe = view.safeAreaInsets
        let bottom = max(0, keyboardOverlap - safe.bottom)
        if scrollView.contentInset.bottom != bottom {
            scrollView.contentInset.bottom = bottom
        }
        let indicators = UIEdgeInsets(top: topBar.frame.height, left: 0, bottom: max(keyboardOverlap, safe.bottom), right: 0)
        if scrollView.verticalScrollIndicatorInsets != indicators {
            scrollView.verticalScrollIndicatorInsets = indicators
        }
    }

    private func updateTopBarProgress() {
        topBar.setScrollProgress(largeTitle.collapseProgress(in: scrollView, topBarHeight: topBar.bounds.height))
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateTopBarProgress()
    }

    // MARK: Pickers & Inputs

    private func handleNameChange(_ value: String) {
        // Keep IME composition intact; clamp once text is committed.
        if nameField.textField.markedTextRange == nil, RelayAdminChoices.exceedsNameLimit(value) {
            nameField.text = RelayAdminEnrollmentPairState.clampDeviceName(value)
        }
    }

    func selectLifetime(seconds: Int) {
        guard !isBusy, seconds != ttlSeconds else { return }
        ttlSeconds = seconds
        render()
    }

    func selectArchitecture(_ architecture: RelayAdminPackageArchitecture) {
        guard !isBusy else { return }
        selectedArchitecture = architecture
        admin.enrollment.preferredPackageArchitecture = architecture
        render()
    }

    private func presentLifetimeMenu() {
        guard !isBusy else { return }
        view.endEditing(true)
        let items = RelayAdminChoices.enrollmentLifetimes.map { option in
            RCMenuItem(option.title, isChecked: option.seconds == ttlSeconds) { [weak self] in
                self?.selectLifetime(seconds: option.seconds)
            }
        }
        RCMenu.present([RCMenuSection(title: "Expires after", items: items)], from: lifetimeRow, alignment: .trailing)
    }

    private func presentArchitectureMenu() {
        guard !isBusy, let state = renderedState, !state.packageOptions.isEmpty else { return }
        view.endEditing(true)
        let items = state.packageOptions.map { option in
            RCMenuItem(
                RelayAdminEnrollmentPairState.architectureTitle(option.architecture),
                subtitle: option.version.isEmpty ? nil : "Version \(option.version)",
                isChecked: option.architecture == state.selectedPackage?.architecture
            ) { [weak self] in
                self?.selectArchitecture(option.architecture)
            }
        }
        RCMenu.present([RCMenuSection(title: "Jailbreak", items: items)], from: architectureRow, alignment: .trailing)
    }

    // MARK: Submission

    private func handlePrimaryAction() {
        guard renderedState?.waitsForStatus == false else { return }
        if renderedState?.packageAvailable == true {
            startPackageDownload()
        } else {
            startCreateToken()
        }
    }

    func startCreateToken() {
        // The relay this token is confirmed for, captured before the prompt.
        guard !isBusy, let relay = admin.context else { return }
        view.endEditing(true)
        setError(nil, animated: true)

        let deviceName = RelayAdminEnrollmentPairState.clampDeviceName(nameField.text)
        let ttl = ttlSeconds
        let reason = RelayAdminEnrollmentPairState.ownerAuthReason(forPackage: false, deviceName: deviceName)

        operationGeneration &+= 1
        let generation = operationGeneration
        isAuthenticating = true
        renderBusyState()
        operationTask = Task { [weak self] in
            guard let self else { return }
            let authorized = await self.authenticateDeviceOwner(reason: reason)
            guard self.operationGeneration == generation else { return }
            self.isAuthenticating = false
            guard authorized, !Task.isCancelled else {
                self.operationTask = nil
                self.renderBusyState()
                return
            }

            self.activeOperation = .creatingToken
            self.renderBusyState()
            let request = RelayAdminEnrollmentPairState.tokenRequest(deviceName: deviceName, ttlSeconds: ttl)
            do {
                let admin = self.admin
                let created = try await admin.run(on: relay) {
                    try await admin.enrollment.createToken(label: request.label, ttlSeconds: request.ttlSeconds)
                }
                guard self.operationGeneration == generation, !Task.isCancelled else { return }
                self.activeOperation = nil
                self.operationTask = nil
                self.renderBusyState()
                RCHaptics.play(.success)
                self.showTokenReveal(created)
            } catch {
                guard self.operationGeneration == generation else { return }
                self.activeOperation = nil
                self.operationTask = nil
                self.renderBusyState()
                let failure = RelayAdminFailure(error)
                guard !failure.isSilent else { return }
                self.showFailure(failure)
            }
        }
    }

    func startPackageDownload() {
        // The relay this package is confirmed for, captured before the prompt.
        guard !isBusy, let state = renderedState, state.packageAvailable, let relay = admin.context else { return }
        view.endEditing(true)
        setError(nil, animated: true)

        let deviceName = RelayAdminEnrollmentPairState.clampDeviceName(nameField.text)
        let ttl = ttlSeconds
        let architecture = state.selectedPackage?.architecture
        let reason = RelayAdminEnrollmentPairState.ownerAuthReason(forPackage: true, deviceName: deviceName)

        operationGeneration &+= 1
        let generation = operationGeneration
        isAuthenticating = true
        renderBusyState()
        operationTask = Task { [weak self] in
            guard let self else { return }
            let authorized = await self.authenticateDeviceOwner(reason: reason)
            guard self.operationGeneration == generation else { return }
            self.isAuthenticating = false
            guard authorized, !Task.isCancelled else {
                self.operationTask = nil
                self.renderBusyState()
                return
            }

            let tempFile: TemporaryShareFile
            do {
                tempFile = try self.environment.shareFiles.makeFile(named: "rctl-device.deb")
            } catch {
                self.operationTask = nil
                self.renderBusyState()
                self.showFailure(RelayAdminFailure(error))
                return
            }

            self.pendingShareFile = tempFile
            self.activeOperation = .downloadingPackage
            self.renderBusyState()

            let progressMessage: String
            if let label = RelayAdminEnrollmentPairState.normalizedLabel(deviceName) {
                progressMessage = "Downloading a personalized package for “\(label)”…"
            } else {
                progressMessage = "Downloading a personalized package from the relay…"
            }
            self.progress = RCDialog.presentProgress(title: "Building package", message: progressMessage, cancelTitle: "Cancel",
                                                     onCancel: { [weak self] in self?.cancelDownload() }, from: self)

            let request = RelayAdminEnrollmentPairState.packageRequest(
                deviceName: deviceName,
                architecture: architecture,
                ttlSeconds: ttl
            )
            let package: RelayAdminDevicePackage
            do {
                let admin = self.admin
                package = try await admin.run(on: relay) { try await admin.enrollment.downloadPackage(request, to: tempFile) }
            } catch {
                // The store deletes the file on any failure it sees; this also
                // covers an action dropped before reaching it (relay switched).
                self.environment.shareFiles.remove(tempFile)
                self.finishPackageDownload(failure: RelayAdminFailure(error), generation: generation)
                return
            }
            // From here the finished package is this screen's to delete.
            let shareFiles = self.environment.shareFiles
            guard self.operationGeneration == generation, !Task.isCancelled else {
                shareFiles.remove(tempFile)
                return
            }
            do {
                let finalFile = try shareFiles.rename(tempFile, to: package.filename)
                self.pendingShareFile = finalFile
                self.finishPackageDownloadSuccess(file: finalFile, filename: package.filename, generation: generation)
            } catch {
                shareFiles.remove(tempFile)
                self.finishPackageDownload(failure: RelayAdminFailure(error), generation: generation)
            }
        }
    }

    /// Cancel on the progress card. The download task stops and its partial
    /// file goes now; a download that still finishes is discarded by the
    /// generation check.
    func cancelDownload() {
        operationGeneration &+= 1
        operationTask?.cancel()
        operationTask = nil
        if let file = pendingShareFile {
            environment.shareFiles.remove(file)
            pendingShareFile = nil
        }
        activeOperation = nil
        isAuthenticating = false
        renderBusyState()
        progress?.dismiss()
        progress = nil
    }

    private func finishPackageDownloadSuccess(file: TemporaryShareFile, filename: String, generation: UInt64) {
        activeOperation = nil
        operationTask = nil
        renderBusyState()
        let shareFiles = environment.shareFiles
        let card = progress
        progress = nil
        let present: @MainActor () -> Void = { [weak self] in
            // Cancelled or popped while the card was leaving: delete at once.
            guard let self, self.operationGeneration == generation, self.pendingShareFile == file else {
                shareFiles.remove(file)
                return
            }
            self.pendingShareFile = nil
            RCHaptics.play(.success)
            RCToast.show(
                RelayAdminEnrollmentPairState.packageReadyToast(filename: filename),
                tone: .success,
                icon: .circleCheck,
                in: self.view.window
            )
            self.presentDownloadedPackage(file)
        }
        if let card { card.dismiss(completion: present) } else { present() }
    }

    private func finishPackageDownload(failure: RelayAdminFailure, generation: UInt64) {
        guard operationGeneration == generation else { return }
        pendingShareFile = nil
        activeOperation = nil
        operationTask = nil
        renderBusyState()
        let card = progress
        progress = nil
        let presentError: @MainActor () -> Void = { [weak self] in
            guard let self, !failure.isSilent else { return }
            self.showFailure(failure)
        }
        if let card { card.dismiss(completion: presentError) } else { presentError() }
    }

    private func presentDownloadedPackage(_ file: TemporaryShareFile) {
        if let presentShareSheet {
            let shareFiles = environment.shareFiles
            presentShareSheet(file, primaryButton) { [weak self] _ in
                shareFiles.remove(file)
                self?.popAfterPackageShare()
            }
            return
        }
        guard view.window != nil, presentedViewController == nil else {
            environment.shareFiles.remove(file)
            return
        }
        environment.shareFiles.presentShareSheet(for: file, from: self, sourceView: primaryButton) { [weak self] _ in
            self?.popAfterPackageShare()
        }
    }

    private func popAfterPackageShare() {
        guard navigationController?.topViewController === self else { return }
        navigationController?.popViewController(animated: true)
    }

    private func showTokenReveal(_ created: RelayAdminCreatedEnrollment) {
        if let onPushTokenReveal {
            onPushTokenReveal(created)
            return
        }
        let reveal = RelayAdminEnrollmentTokenViewController(created: created)
        (environment.router.navigationController ?? navigationController)?.pushViewController(reveal, animated: true)
    }

    private func authenticateDeviceOwner(reason: String) async -> Bool {
        switch await environment.deviceOwnerAuthentication.authenticate(reason: reason) {
        case .authorized:
            return true
        case .cancelled:
            return false
        case let .failed(message):
            RCHaptics.play(.error)
            RCToast.show("Not confirmed", message: message, tone: .error, icon: .circleAlert, in: view.window)
            return false
        }
    }

    private func showFailure(_ failure: RelayAdminFailure) {
        setError(failure, animated: true)
        if RCMotion.reduceMotion { RCHaptics.play(.warning) }
        errorCallout.shake()
        UIAccessibility.post(notification: .layoutChanged, argument: errorCallout)
    }

    private func setError(_ failure: RelayAdminFailure?, animated: Bool) {
        let message = failure?.message
        let wasVisible = errorMessage != nil
        guard message != errorMessage || failure?.accessibilityHint != errorHint else { return }
        errorMessage = message
        errorHint = failure?.accessibilityHint
        if let message {
            errorCallout.text = message
            errorCallout.accessibilityHint = errorHint
        }
        let visible = message != nil
        guard animated, view.window != nil else {
            errorCallout.isHidden = !visible
            errorCallout.alpha = visible ? 1 : 0
            errorCallout.accessibilityElementsHidden = !visible
            view.setNeedsLayout()
            return
        }
        if visible, !wasVisible {
            layoutContent()
            errorCallout.isHidden = false
            errorCallout.alpha = 0
        }
        errorCallout.accessibilityElementsHidden = !visible
        RCMotion.animate(RCMotion.standard, animations: {
            self.layoutContent()
            self.errorCallout.alpha = visible ? 1 : 0
        }, completion: { [weak self] _ in
            guard let self, self.errorMessage == nil else { return }
            self.errorCallout.isHidden = true
        })
    }

    private func cancelInFlightWork() {
        operationGeneration &+= 1
        operationTask?.cancel()
        operationTask = nil
        if let file = pendingShareFile {
            environment.shareFiles.remove(file)
            pendingShareFile = nil
        }
        progress?.dismiss(animated: false)
        progress = nil
        activeOperation = nil
        isAuthenticating = false
    }

    private func goBack() {
        guard !isBusy else { return }
        navigationController?.popViewController(animated: true)
    }

    // MARK: Keyboard

    @objc private func fieldDidBeginEditing() {
        guard keyboardOverlap > 0 else { return }
        revealNameField(animated: true)
    }

    @objc private func keyboardWillChangeFrame(_ notification: Notification) {
        guard isViewLoaded, let window = view.window, let info = notification.userInfo,
              let endFrame = (info[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue else { return }
        let duration = (info[UIResponder.keyboardAnimationDurationUserInfoKey] as? NSNumber)?.doubleValue ?? 0.25
        let curve = (info[UIResponder.keyboardAnimationCurveUserInfoKey] as? NSNumber)?.uintValue ?? 7
        let frame = view.convert(endFrame, from: window.screen.coordinateSpace)
        let docked = frame.intersects(view.bounds) && frame.maxY >= view.bounds.maxY - 1
        let overlap = docked ? max(0, view.bounds.maxY - frame.minY) : 0
        guard abs(overlap - keyboardOverlap) > 0.5 else {
            if overlap > 0 { revealNameField(animated: true) }
            return
        }
        keyboardOverlap = overlap
        let options = UIView.AnimationOptions(rawValue: curve << 16).union([.beginFromCurrentState, .allowUserInteraction])
        UIView.animate(withDuration: duration, delay: 0, options: options) {
            self.applyScrollInsets()
            if overlap > 0 {
                self.revealNameField(animated: false)
            } else {
                let maximum = max(0, self.scrollView.contentSize.height + self.scrollView.contentInset.bottom - self.scrollView.bounds.height)
                if self.scrollView.contentOffset.y > maximum {
                    self.scrollView.contentOffset.y = maximum
                }
            }
        }
    }

    private func revealNameField(animated: Bool) {
        guard nameField.textField.isFirstResponder else { return }
        let top = topBar.frame.height
        let visibleHeight = scrollView.bounds.height - top - max(keyboardOverlap, view.safeAreaInsets.bottom)
        guard visibleHeight > 0 else { return }
        let target = nameField.frame.insetBy(dx: 0, dy: -RCSpace.lg)
        let current = scrollView.contentOffset.y
        var offset = current
        if target.maxY > offset + top + visibleHeight {
            offset = target.maxY - top - visibleHeight
        }
        if target.minY < offset + top {
            offset = target.minY - top
        }
        let maximum = max(0, scrollView.contentSize.height + scrollView.contentInset.bottom - scrollView.bounds.height)
        offset = min(max(0, offset), maximum)
        guard abs(offset - current) > 0.5 else { return }
        scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: offset), animated: animated)
    }

#if DEBUG
    var deviceNameForTesting: String {
        get { nameField.text }
        set {
            nameField.text = newValue
            handleNameChange(newValue)
        }
    }

    var errorMessageForTesting: String? { errorMessage }
#endif
}
