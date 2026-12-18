import RctlClient
import UIKit

/// Controller commands shared by the list and the detail screen, so both
/// confirm, authenticate and report the same way.
@MainActor
final class RelayAdminControllerActions {
    private weak var host: AdminSectionViewController?

    init(host: AdminSectionViewController) {
        self.host = host
    }

    private var store: RelayAdminControllersStore? { host?.admin.controllers }

    func run(_ action: RelayAdminControllerAction, for controller: RelayAdminController) {
        guard let host else { return }
        switch action {
        case .viewDetails:
            host.open(.relayAdminController(id: controller.id))
        case .editPermissions:
            guard RelayAdminControllerAction.canEditPermissions(controller) else { return }
            Self.push(RelayAdminControllerPermissionsViewController(environment: host.environment, controller: controller), from: host)
        case .rename:
            presentRename(controller)
        case .revoke:
            Task { await revoke(controller) }
        case .disconnectThisPhone:
            Task { await disconnectThisPhone(controller) }
        case .delete:
            Task { await delete(controller) }
        }
    }

    /// Menu items for a row or the detail's More button.
    func menu(for controller: RelayAdminController, actions: [RelayAdminControllerAction]) -> [RCMenuSection] {
        let item = { [weak self] (action: RelayAdminControllerAction) -> RCMenuItem in
            RCMenuItem(action.title, icon: Self.glyph(action), role: action.isDestructive ? .destructive : .normal) {
                self?.run(action, for: controller)
            }
        }
        let regular = actions.filter { !$0.isDestructive }.map(item)
        let destructive = actions.filter(\.isDestructive).map(item)
        return [RCMenuSection(items: regular), RCMenuSection(items: destructive)].filter { !$0.items.isEmpty }
    }

    static func glyph(_ action: RelayAdminControllerAction) -> RCIconGlyph {
        switch action {
        case .viewDetails: .info
        case .editPermissions: .shieldCheck
        case .rename: .pencil
        case .revoke: .logOut
        case .disconnectThisPhone: .unplug
        case .delete: .trash2
        }
    }

    /// Pushes a screen that is not a route (drafts and secrets stay out of routes).
    static func push(_ controller: UIViewController, from host: UIViewController) {
        let navigation = (host as? AdminSectionViewController)?.environment.router.navigationController ?? host.navigationController
        navigation?.pushViewController(controller, animated: true)
    }

    // MARK: Commands

    func presentRename(_ controller: RelayAdminController) {
        guard let host, let store else { return }
        let id = controller.id
        let sheet = RelayAdminControllerRenameSheet(name: controller.name) { [weak store] name in
            guard let store else { return nil }
            do {
                _ = try await store.rename(id: id, to: name)
                return nil
            } catch {
                let failure = RelayAdminFailure(error)
                return failure.isSilent ? nil : failure
            }
        }
        sheet.onRenamed = { [weak host] in host?.showToast(RelayAdminControllerCopy.renamed) }
        RCSheet.present(sheet, from: host)
    }

    func revoke(_ controller: RelayAdminController) async {
        guard let host, let store else { return }
        let name = controller.name
        await host.perform(confirmation: RelayAdminControllerCopy.revokeConfirmation(name: name),
                           success: { _ in RelayAdminControllerCopy.revoked(name: name) }) {
            try await store.revoke(id: controller.id)
        }
    }

    /// True when the record was deleted.
    @discardableResult
    func delete(_ controller: RelayAdminController) async -> Bool {
        guard let host, let store else { return false }
        let name = controller.name
        return await host.perform(confirmation: RelayAdminControllerCopy.deleteConfirmation(name: name),
                           success: { _ in RelayAdminControllerCopy.deleted(name: name) }) {
            try await store.delete(id: controller.id)
        } != nil
    }

    func clearHistory(count: Int) async {
        guard let host, let store, count > 0 else { return }
        await host.perform(confirmation: RelayAdminControllerCopy.clearHistoryConfirmation(count: count),
                           success: { removed in RelayAdminControllerCopy.historyCleared(count: removed) }) {
            try await store.clearHistory()
        }
    }

    /// This phone's own record leaves through the app's existing self-revoke:
    /// the relay revokes this controller, then the profile and keys are
    /// removed. The admin revoke route would leave a dead profile behind.
    func disconnectThisPhone(_ controller: RelayAdminController) async {
        guard let host else { return }
        let appModel = host.environment.appModel
        guard let profile = appModel.profile, let context = host.admin.context,
              RelayAdminContext(profile: profile).hasSameIdentity(as: context), profile.controller.id == controller.id else {
            host.showToast(AdminToast(title: "Not available", message: Self.disconnectUnavailableMessage, tone: .info))
            return
        }
        guard await host.confirm(RelayAdminControllerCopy.disconnectConfirmation(name: controller.name)) else { return }
        // Only the relay the user confirmed; never a profile selected since.
        guard let current = appModel.profile, RelayAdminContext(profile: current).hasSameIdentity(as: context) else { return }
        await appModel.deleteRelay()
        if let failure = appModel.relayDeletionFailure, host.viewIfLoaded?.window != nil {
            presentDeletionFailure(failure, from: host)
        }
    }

    static var disconnectUnavailableMessage: String {
#if DEBUG
        if DebugLaunch.isDemo { return "The demo relay cannot disconnect this phone." }
#endif
        return "This phone is no longer signed in to this relay as that controller."
    }

    /// The relay did not acknowledge the revocation: the same choice the
    /// device list offers, Keep or Delete anyway.
    private func presentDeletionFailure(_ failure: ControllerAppModel.RelayDeletionFailure, from host: AdminSectionViewController) {
        let appModel = host.environment.appModel
        RCDialog.present(
            title: failure.alreadyRevoked ? "Access already revoked" : "Relay did not confirm",
            message: failure.message,
            icon: .triangleAlert,
            tone: .danger,
            actions: [
                RCDialogAction("Keep", style: .cancel) {
                    if appModel.relayDeletionFailure == failure { appModel.relayDeletionFailure = nil }
                },
                RCDialogAction("Delete anyway", style: .destructive) {
                    // A stale dialog must not delete a profile whose failure was cleared or replaced.
                    guard appModel.relayDeletionFailure == failure else { return }
                    appModel.forceDeleteRelay()
                },
            ],
            from: host
        )
    }
}

/// Rename a controller: one field, Return submits, the relay's 80-character limit.
@MainActor
final class RelayAdminControllerRenameSheet: UIViewController {
    private let titleLabel = RCLabel("Rename controller", style: .title2, lines: 0)
    private let field = RCTextField(label: "Name", placeholder: "Controller name", icon: .tag)
    private let renameButton = RCButton(title: "Rename", variant: .primary, size: .large)
    private let submit: (String) async -> RelayAdminFailure?
    private var isSaving = false
    /// Called after the sheet closed with a confirmed rename.
    var onRenamed: (() -> Void)?

    private static let insets = UIEdgeInsets(top: 32, left: 24, bottom: 16, right: 24)

    init(name: String, submit: @escaping (String) async -> RelayAdminFailure?) {
        self.submit = submit
        super.init(nibName: nil, bundle: nil)
        field.text = String(name.prefix(RelayAdminChoices.maximumNameLength))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        titleLabel.accessibilityTraits = .header
        field.textField.returnKeyType = .done
        field.textField.autocapitalizationType = .words
        field.textField.accessibilityIdentifier = "admin-controller-rename-field"
        field.onChange = { [weak self] text in self?.textChanged(text) }
        field.onReturn = { [weak self] in
            self?.save()
            return false
        }
        renameButton.accessibilityIdentifier = "admin-controller-rename-save"
        renameButton.onTap = { [weak self] in self?.save() }
        [titleLabel, field, renameButton].forEach(view.addSubview)
        updateButton()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        field.textField.becomeFirstResponder()
    }

    private var trimmed: String { field.text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func textChanged(_ text: String) {
        if text.count > RelayAdminChoices.maximumNameLength {
            field.text = String(text.prefix(RelayAdminChoices.maximumNameLength))
        }
        if field.errorMessage != nil { field.errorMessage = nil }
        updateButton()
        view.setNeedsLayout()
    }

    private func updateButton() {
        renameButton.isEnabled = !trimmed.isEmpty && !isSaving
    }

    private func save() {
        guard !isSaving, !trimmed.isEmpty else {
            if trimmed.isEmpty { field.shake() }
            return
        }
        isSaving = true
        renameButton.setLoading(true, animated: true)
        field.isEnabled = false
        updateButton()
        let name = trimmed
        Task { @MainActor [weak self] in
            guard let self else { return }
            let failure = await submit(name)
            isSaving = false
            renameButton.setLoading(false, animated: true)
            field.isEnabled = true
            updateButton()
            if let failure {
                field.errorMessage = failure.message
                field.accessibilityHint = failure.accessibilityHint
                field.shake()
                view.setNeedsLayout()
                return
            }
            RCHaptics.play(.success)
            let renamed = onRenamed
            RCSheet.dismiss(self) { renamed?() }
        }
    }

    // MARK: Layout

    private var views: [(UIView, CGFloat)] {
        [(titleLabel, RCSpace.lg), (field, RCSpace.xl), (renameButton, 0)]
    }

    private func height(for width: CGFloat) -> CGFloat {
        let inner = min(width, RCLayout.maxFormWidth) - Self.insets.left - Self.insets.right
        let fit = CGSize(width: inner, height: .greatestFiniteMagnitude)
        return ceil(Self.insets.top + views.map { $0.0.sizeThatFits(fit).height + $0.1 }.reduce(0, +) + Self.insets.bottom)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let width = view.bounds.width
        let column = min(width, RCLayout.maxFormWidth)
        let inner = column - Self.insets.left - Self.insets.right
        let x = (width - column) / 2 + Self.insets.left
        var y = Self.insets.top
        for (subview, spacing) in views {
            let height = subview.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height
            subview.frame = CGRect(x: x, y: y, width: inner, height: height)
            y += height + spacing
        }
        let preferred = CGSize(width: 0, height: height(for: width))
        if width > 0, preferredContentSize != preferred { preferredContentSize = preferred }
    }
}
