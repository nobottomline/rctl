import RctlClient
import UIKit

/// Changes one controller's device permissions. `relay.admin` stays exactly
/// as the relay has it (only the browser admin may change it) and is shown
/// read-only when the controller holds it. Saving needs the device owner and
/// the record's revision; a change made elsewhere turns the screen stale until
/// it is reloaded, so a save never overwrites what someone else just set.
@MainActor
final class RelayAdminControllerPermissionsViewController: AdminPageViewController {
    let controllerID: String
    private var snapshot: RelayAdminController
    private var selection: Set<ControllerScope>
    private var conflict = false
    private var revokedOnRelay = false
    /// From the device-owner prompt until the relay answered.
    private var isSaving = false
    private var isReloading = false
    private var saveError: (message: String, hint: String?)?
    private var saveTask: Task<Void, Never>?

    private let notice = RCEmptyStateView(icon: .shieldAlert, title: "Permissions unavailable", message: "")
    private let staleCallout = RCCallout(text: RelayAdminPermissionsEditorState.staleMessage, icon: .history, tone: .danger)
    private let errorCallout = RCCallout(text: "", icon: .circleAlert, tone: .danger)
    private let validationCallout = RCCallout(text: RelayAdminPermissionsEditorState.emptyMessage, icon: .info, tone: .neutral)
    private let deviceSection = RCSection(title: "Device access")
    private let relaySection = RCSection(title: "Relay")
    private let relayAdminRow = RCCheckRow(content: RCCheckRow.Content(
        title: RelayAdminScopeCatalog.label(for: .relayAdmin), detail: RelayAdminScopeCatalog.relayAdminNote,
        isChecked: true, availability: .disabled, disabledHint: RelayAdminScopeCatalog.relayAdminNote))
    private let saveButton = RCButton(title: "Save permissions", icon: .shieldCheck, variant: .accent, size: .large)
    private var rows: [ControllerScope: RCCheckRow] = [:]
    private var state: RelayAdminPermissionsEditorState?

    init(environment: AppEnvironment, controller: RelayAdminController) {
        controllerID = controller.id
        snapshot = controller
        selection = RelayAdminPermissionsEditorState.deviceScopes(of: controller)
        super.init(environment: environment, title: RelayAdminPermissionsEditorState.title,
                   subtitle: RelayAdminPermissionsEditorState.subtitle(name: controller.name))
    }

    override var observedStores: [any RelayAdminStoring] { [admin.controllers] }
    override var pollingStores: [any RelayAdminStoring] { [admin.controllers] }
    override var columnMaxWidth: CGFloat { RCLayout.maxFormWidth }
    override var allowsInteractivePop: Bool { !isSaving }

    override func viewDidLoad() {
        super.viewDidLoad()
        staleCallout.accessibilityIdentifier = "admin-permissions-stale"
        staleCallout.setAction(title: "Reload permissions") { [weak self] in self?.reload() }
        errorCallout.accessibilityIdentifier = "admin-permissions-error"
        validationCallout.accessibilityIdentifier = "admin-permissions-validation"
        notice.accessibilityIdentifier = "admin-permissions-unavailable"
        deviceSection.group.separatorInset = RCCheckRow.textLeadingInset
        relaySection.group.separatorInset = RCCheckRow.textLeadingInset
        relayAdminRow.accessibilityIdentifier = "admin-permission-relay.admin"
        relaySection.setItems([RCListGroupView.Item(id: "relay.admin", view: relayAdminRow)], animated: false)
        for section in [deviceSection, relaySection] {
            section.onHeightChange = { [weak self] _ in self?.setNeedsContentLayout(animated: UIView.inheritedAnimationDuration > 0) }
        }
        deviceSection.setItems(ControllerScope.deviceScopes.map { scope in
            let row = RCCheckRow(title: RelayAdminScopeCatalog.label(for: scope))
            row.accessibilityIdentifier = "admin-permission-\(scope.rawValue)"
            row.onToggle = { [weak self] checked in self?.toggle(scope, checked: checked) }
            rows[scope] = row
            return RCListGroupView.Item(id: scope.rawValue, view: row)
        }, animated: false)
        saveButton.accessibilityIdentifier = "admin-permissions-save"
        saveButton.onTap = { [weak self] in self?.save() }
        [notice, staleCallout, errorCallout, validationCallout, deviceSection, relaySection, saveButton].forEach(contentView.addSubview)
    }

    // MARK: State

    private var live: RelayAdminController? {
        // Until the list loads again (pull to refresh, relay switch) the record opened with stands.
        admin.controllers.hasLoaded ? admin.controllers.controller(id: controllerID) : snapshot
    }

    override func renderContent(animated: Bool) {
        let next = RelayAdminPermissionsEditorState(snapshot: snapshot, live: live, selection: selection, conflict: conflict,
                                                    revokedOnRelay: revokedOnRelay, isSaving: isSaving)
        state = next
        if let name = live?.name { largeTitle.subtitle = RelayAdminPermissionsEditorState.subtitle(name: name) }
        let unavailable: String? = if case let .unavailable(message) = next.availability { message } else { nil }
        notice.isHidden = unavailable == nil
        if let unavailable {
            notice.update(title: "Permissions unavailable", message: unavailable)
        }
        let editing = unavailable == nil
        staleCallout.isHidden = !editing || next.availability != .stale
        errorCallout.isHidden = !editing || saveError == nil
        if let saveError {
            errorCallout.text = saveError.message
            errorCallout.accessibilityHint = saveError.hint
        }
        validationCallout.isHidden = !editing || next.validationMessage == nil
        deviceSection.isHidden = !editing
        relaySection.isHidden = !editing || !next.showsRelayAdmin
        saveButton.isHidden = !editing
        // Rows that cannot change now are disabled for VoiceOver too, not just untappable.
        let rowsEditable = next.availability == .editable && !isSaving && !isReloading
        for choice in next.choices {
            guard let row = rows[choice.scope] else { continue }
            row.configure(RCCheckRow.Content(title: choice.label,
                                             trailingCaption: choice.isElevated ? RelayAdminScopeChoice.elevatedCaption : nil,
                                             isChecked: choice.isSelected, availability: rowsEditable ? .enabled : .disabled), animated: animated)
        }
        saveButton.isEnabled = next.canSave && !isReloading
        topBar.backButton.isEnabled = !isSaving
    }

    private func toggle(_ scope: ControllerScope, checked: Bool) {
        if checked { selection.insert(scope) } else { selection.remove(scope) }
        saveError = nil
        setNeedsRender()
    }

    /// Starts again from the relay's current record. A reload that brought
    /// nothing new (the refresh failed) keeps the conflict: stale data must
    /// not quietly become the base of the next save.
    private func reload() {
        guard !isReloading, !isSaving else { return }
        isReloading = true
        setNeedsRender()
        Task { @MainActor [weak self] in
            guard let self else { return }
            let store = admin.controllers
            let before = store.loadedAt
            await store.refresh()
            isReloading = false
            let fresh = store.state.failure == nil && store.loadedAt != nil && store.loadedAt != before
            guard fresh else {
                let failure = store.state.failure
                saveError = (RelayAdminPermissionsEditorState.reloadFailedMessage(failure?.message), failure?.accessibilityHint)
                setNeedsRender()
                announce(errorCallout)
                return
            }
            guard let current = store.controller(id: controllerID) else {
                setNeedsRender()
                return
            }
            snapshot = current
            selection = RelayAdminPermissionsEditorState.deviceScopes(of: current)
            conflict = false
            revokedOnRelay = !current.isActive
            saveError = nil
            setNeedsRender()
        }
    }

    /// Moves VoiceOver to a callout that just appeared and scrolls it into view.
    private func announce(_ callout: UIView) {
        DispatchQueue.main.async { [weak self, weak callout] in
            MainActor.assumeIsolated {
                guard let self, let callout, !callout.isHidden else { return }
                self.reveal(callout, animated: true)
                UIAccessibility.post(notification: .layoutChanged, argument: callout)
            }
        }
    }

    // MARK: Save

    override func handleBack() {
        guard !isSaving else { return }
        super.handleBack()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // Gone while the prompt was up: the prompt goes with the task.
        if isMovingFromParent || navigationController == nil { saveTask?.cancel() }
    }

    private func save() {
        guard let state, state.canSave, !isSaving, saveTask == nil else { return }
        // The relay this change is confirmed for, captured before the prompt.
        guard let relay = admin.context else { return }
        let target = snapshot
        let scopes = ControllerScope.deviceScopes.filter(selection.contains)
        isSaving = true
        saveError = nil
        setNeedsRender()
        saveTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.saveTask = nil }
            guard await confirmDeviceOwner(reason: "change permissions for “\(target.name)”"), !Task.isCancelled else {
                isSaving = false
                setNeedsRender()
                return
            }
            saveButton.setLoading(true, animated: true)
            do {
                let admin = admin
                let result = try await admin.run(on: relay) { try await admin.controllers.updatePermissions(of: target, deviceScopes: scopes) }
                isSaving = false
                let toast = RelayAdminControllerCopy.permissionsSaved(result)
                RCHaptics.play(toast.tone == .warning ? .warning : .success)
                showToast(toast)
                if navigationController?.topViewController === self { environment.router.pop() }
            } catch {
                isSaving = false
                saveButton.setLoading(false, animated: true)
                handle(RelayAdminFailure(error))
            }
            setNeedsRender()
        }
    }

    private func handle(_ failure: RelayAdminFailure) {
        guard !failure.isSilent else { return }
        RCHaptics.play(.error)
        switch RelayAdminPermissionsEditorState.outcome(for: failure) {
        case .conflict:
            conflict = true
            announce(staleCallout)
        case .revoked:
            revokedOnRelay = true
        case .interrupted:
            saveError = (RelayAdminPermissionsEditorState.interruptedMessage, failure.accessibilityHint)
        case let .failed(message):
            saveError = (message, failure.accessibilityHint)
        }
    }

    // MARK: Layout

    override func layoutContent(width: CGFloat) -> CGFloat {
        var y: CGFloat = 0
        func place(_ view: UIView, gap: CGFloat) {
            guard !view.isHidden else { return }
            if y > 0 { y += gap }
            let height = ceil(view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
            view.frame = CGRect(x: 0, y: y, width: width, height: height)
            view.layoutIfNeeded()
            y += height
        }
        place(notice, gap: 0)
        place(staleCallout, gap: RCSpace.lg)
        place(errorCallout, gap: RCSpace.lg)
        place(deviceSection, gap: RCSpace.xl)
        place(validationCallout, gap: RCSpace.lg)
        place(relaySection, gap: RCSpace.xxl)
        place(saveButton, gap: RCSpace.xxl)
        return y
    }
}
