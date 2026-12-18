import RctlClient
import UIKit

/// Pair a controller: name, access preset or hand-picked device permissions,
/// and code lifetime. Creating the code asks for the device owner, then this
/// screen is replaced by the pairing code, so Back returns to Controllers.
@MainActor
final class RelayAdminPairingFormViewController: AdminPageViewController {
    private var draft = RelayAdminPairingDraft()
    /// From the device-owner prompt until the code exists or creation failed.
    private var isCreating = false
    private var failure: RelayAdminFailure?
    private var createTask: Task<Void, Never>?

    private let nameField = RCTextField(label: "Controller name", placeholder: RelayAdminChoices.defaultPairingName, icon: .tag)
    private let accessHeader = RCSectionHeader(title: "Access")
    private let presets = RCSegmentedControl(items: RelayAdminPairingDraft.Preset.allCases.map { RCSegmentedControl.Item(title: $0.title) })
    private let ownerNote = RCCallout(text: RelayAdminScopeCatalog.ownerNote, icon: .shieldAlert, tone: .accent)
    private let scopesSection = RCSection(title: "Permissions", footnote: RelayAdminPairingDraft.relayAdminNote)
    private let validation = RCCallout(text: "", icon: .circleAlert, tone: .danger)
    private let lifetimeHeader = RCSectionHeader(title: "Code lifetime")
    private let lifetimes = RCSegmentedControl(items: RelayAdminChoices.pairingLifetimes.map { RCSegmentedControl.Item(title: $0.title) },
                                               selectedIndex: 1)
    private let errorCallout = RCCallout(text: "", icon: .circleAlert, tone: .danger)
    private let createButton = RCButton(title: "Create code", icon: .qrCode, variant: .accent, size: .large)
    private var rows: [ControllerScope: RCCheckRow] = [:]

    init(environment: AppEnvironment) {
        super.init(environment: environment, title: "Pair a controller", subtitle: "Create a short-lived, one-time pairing code.")
    }

    override var columnMaxWidth: CGFloat { RCLayout.maxFormWidth }
    override var allowsInteractivePop: Bool { !isCreating }

    override func viewDidLoad() {
        super.viewDidLoad()
        nameField.text = draft.name
        nameField.textField.autocapitalizationType = .words
        nameField.textField.returnKeyType = .done
        nameField.textField.accessibilityIdentifier = "admin-pairing-name"
        nameField.onChange = { [weak self] text in self?.nameChanged(text) }
        nameField.onReturn = { true }
        presets.accessibilityIdentifier = "admin-pairing-preset"
        presets.onChange = { [weak self] index in self?.selectPreset(index) }
        ownerNote.accessibilityIdentifier = "admin-pairing-owner-note"
        scopesSection.group.separatorInset = RCCheckRow.textLeadingInset
        scopesSection.onHeightChange = { [weak self] _ in self?.setNeedsContentLayout(animated: UIView.inheritedAnimationDuration > 0) }
        scopesSection.setItems(ControllerScope.deviceScopes.map { scope in
            let row = RCCheckRow(title: RelayAdminScopeCatalog.label(for: scope))
            row.accessibilityIdentifier = "admin-pairing-scope-\(scope.rawValue)"
            row.onToggle = { [weak self] _ in self?.toggle(scope) }
            rows[scope] = row
            return RCListGroupView.Item(id: scope.rawValue, view: row)
        }, animated: false)
        validation.accessibilityIdentifier = "admin-pairing-validation"
        lifetimes.accessibilityIdentifier = "admin-pairing-lifetime"
        lifetimes.onChange = { [weak self] index in self?.selectLifetime(index) }
        errorCallout.accessibilityIdentifier = "admin-pairing-error"
        createButton.accessibilityIdentifier = "admin-pairing-create"
        createButton.onTap = { [weak self] in self?.create() }
        accessHeader.accessibilityTraits = .header
        lifetimeHeader.accessibilityTraits = .header
        [nameField, accessHeader, presets, ownerNote, scopesSection, validation, lifetimeHeader, lifetimes, errorCallout, createButton]
            .forEach(contentView.addSubview)
    }

    override func viewToRevealAboveKeyboard() -> UIView? {
        nameField.textField.isFirstResponder ? nameField : nil
    }

    // MARK: State

    override func renderContent(animated: Bool) {
        if presets.selectedIndex != draft.preset.rawValue { presets.setSelectedIndex(draft.preset.rawValue, animated: animated) }
        if lifetimes.selectedIndex != draft.lifetimeIndex { lifetimes.setSelectedIndex(draft.lifetimeIndex, animated: animated) }
        ownerNote.isHidden = !draft.showsOwnerNote
        for choice in draft.choices {
            rows[choice.scope]?.configure(RCCheckRow.Content(
                title: choice.label, trailingCaption: choice.isElevated ? RelayAdminScopeChoice.elevatedCaption : nil,
                isChecked: choice.isSelected, availability: isCreating ? .disabled : .enabled), animated: animated)
        }
        validation.text = draft.validationMessage ?? ""
        validation.isHidden = draft.validationMessage == nil
        errorCallout.isHidden = failure == nil
        if let failure {
            errorCallout.text = failure.message
            errorCallout.accessibilityHint = failure.accessibilityHint
        }
        createButton.isEnabled = draft.canCreate && !isCreating
        nameField.isEnabled = !isCreating
        presets.isEnabled = !isCreating
        lifetimes.isEnabled = !isCreating
        topBar.backButton.isEnabled = !isCreating
    }

    private func nameChanged(_ text: String) {
        // Leave an IME composition alone; the committed text is clamped.
        guard nameField.textField.markedTextRange == nil else { return }
        draft.setName(text)
        if nameField.text != draft.name { nameField.text = draft.name }
    }

    private func selectPreset(_ index: Int) {
        guard let preset = RelayAdminPairingDraft.Preset(rawValue: index) else { return }
        draft.select(preset)
        failure = nil
        setNeedsRender()
    }

    private func toggle(_ scope: ControllerScope) {
        draft.toggle(scope)
        failure = nil
        setNeedsRender()
    }

    private func selectLifetime(_ index: Int) {
        guard RelayAdminChoices.pairingLifetimes.indices.contains(index) else { return }
        draft.ttlSeconds = RelayAdminChoices.pairingLifetimes[index].seconds
    }

    // MARK: Create

    override func handleBack() {
        guard !isCreating else { return }
        super.handleBack()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // Left while the prompt was up: the prompt goes with the task. A code
        // created meanwhile is closed below, since nobody can see it.
        if isMovingFromParent || navigationController == nil { createTask?.cancel() }
    }

    private func create() {
        guard draft.canCreate, !isCreating, createTask == nil else {
            if !draft.canCreate { validation.shake() }
            return
        }
        // The relay this code is confirmed for, captured before the prompt.
        guard let relay = admin.context else { return }
        view.endEditing(true)
        // Ending editing commits an IME composition without an editing-changed
        // event, so take the name from the field itself.
        draft.setName(nameField.text)
        if nameField.text != draft.name { nameField.text = draft.name }
        let request = draft
        isCreating = true
        failure = nil
        setNeedsRender()
        createTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.createTask = nil }
            guard await self.confirmDeviceOwner(reason: "create a pairing code for “\(request.resolvedName)”"), !Task.isCancelled else {
                self.isCreating = false
                self.setNeedsRender()
                return
            }
            await self.createCode(request, on: relay)
        }
    }

    private func createCode(_ request: RelayAdminPairingDraft, on relay: RelayAdminContext) async {
        let admin = admin
        let store = admin.controllers
        createButton.setLoading(true, animated: true)
        // Controllers that exist before the code, so the code screen can
        // recognize the one that claims it.
        let known = Set((store.value ?? []).map(\.id))
        do {
            let pairing = try await admin.run(on: relay) {
                try await store.createPairing(name: request.resolvedName, scopes: request.orderedScopes, ttlSeconds: request.ttlSeconds)
            }
            isCreating = false
            createButton.setLoading(false, animated: false)
            guard !Task.isCancelled, let navigationController, let index = navigationController.viewControllers.firstIndex(of: self) else {
                // Closed while the code was being created: nobody can see it, so close it now.
                Task { try? await admin.run(on: relay) { try await store.closePairing(id: pairing.pairingID) } }
                return
            }
            let code = RelayAdminPairingCodeViewController(environment: environment, pairing: pairing, relay: relay,
                                                           scopes: request.orderedScopes, knownControllerIDs: known)
            var stack = navigationController.viewControllers
            stack[index] = code
            navigationController.setViewControllers(stack, animated: true)
        } catch {
            isCreating = false
            createButton.setLoading(false, animated: true)
            let failure = RelayAdminFailure(error)
            if !failure.isSilent {
                self.failure = failure
                RCHaptics.play(.error)
            }
            setNeedsRender()
        }
    }

    // MARK: Layout

    override func layoutContent(width: CGFloat) -> CGFloat {
        var y: CGFloat = 0
        let rtl = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        func place(_ view: UIView, gap: CGFloat, maxWidth: CGFloat? = nil) {
            guard !view.isHidden else { return }
            if y > 0 { y += gap }
            let w = min(width, maxWidth ?? width)
            let height = ceil(view.sizeThatFits(CGSize(width: w, height: .greatestFiniteMagnitude)).height)
            view.frame = CGRect(x: rtl ? width - w : 0, y: y, width: w, height: height)
            view.layoutIfNeeded()
            y += height
        }
        place(nameField, gap: 0)
        place(accessHeader, gap: RCSpace.xxl)
        place(presets, gap: RCSpace.sm)
        place(ownerNote, gap: RCSpace.md)
        place(scopesSection, gap: RCSpace.lg)
        place(validation, gap: RCSpace.md)
        place(lifetimeHeader, gap: RCSpace.xxl)
        place(lifetimes, gap: RCSpace.sm)
        place(errorCallout, gap: RCSpace.xl)
        place(createButton, gap: RCSpace.xxl)
        return y
    }
}
