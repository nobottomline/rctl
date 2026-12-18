import RctlClient
import UIKit

/// Changes one live grant's permissions. The save carries the revision the
/// owner saw (compare-and-swap); when the grant changed elsewhere the screen
/// says so and offers Reload, which re-reads the grant and resets the
/// selection in place instead of asking to close and reopen.
@MainActor
final class RelayAdminGuestEditViewController: RelayAdminGuestFormViewController {
    let grantID: String
    /// The grant as loaded; its revision guards the save.
    private(set) var baseline: RelayAdminGuestGrant
    private(set) var selection: Set<String>
    private var relayConflict = false
    private var isReloading = false
    private var saveTask: Task<Void, Never>?
    private var state: RelayAdminGuestEditState?

    private let factsSection = RCSection(title: "Access")
    private var factRows: [String: RCKeyValueRow] = [:]
    private let connectionNote = RelayAdminGuestNoteView(icon: .shieldCheck, text: RelayAdminGuestCopy.shieldNote)
    private let conflictCallout = RCCallout(text: RelayAdminGuestCopy.conflict, icon: .triangleAlert, tone: .danger)
    let picker = RelayAdminGuestPermissionPicker()

    init(environment: AppEnvironment, grant: RelayAdminGuestGrant) {
        grantID = grant.id
        baseline = grant
        selection = Set(grant.permissions)
        super.init(environment: environment, title: RelayAdminGuestCopy.editTitle, intro: RelayAdminGuestCopy.editIntro,
                   buttonTitle: "Save permissions", buttonIcon: .check)
        footer.button.accessibilityIdentifier = "guest-save-permissions"
    }

    override var observedStores: [any RelayAdminStoring] { [admin.guests, admin.devices] }

    override func viewDidLoad() {
        factsSection.group.separatorInset = RCListRow.insets.left
        factsSection.onHeightChange = { [weak self] _ in self?.setNeedsContentLayout(animated: UIView.inheritedAnimationDuration > 0) }
        conflictCallout.accessibilityIdentifier = "guest-conflict"
        conflictCallout.isHidden = true
        conflictCallout.setAction(title: "Reload") { [weak self] in self?.reload() }
        picker.onChange = { [weak self] next in
            self?.selection = next
            self?.setNeedsRender()
        }
        picker.onHeightChange = { [weak self] in self?.setNeedsContentLayout(animated: UIView.inheritedAnimationDuration > 0) }
        [factsSection, connectionNote, conflictCallout, picker].forEach(contentView.addSubview)
        super.viewDidLoad()
    }

    // MARK: State

    /// Without its device in the list the grant keeps to the basic set, which
    /// every device with guest support serves. Until the list loads nothing is
    /// marked unavailable, and saving waits for it (the relay does not check
    /// device support when permissions change, so the app must).
    private var operationsSupported: Bool {
        guard let devices = admin.devices.value else { return true }
        guard let device = devices.first(where: { $0.id == baseline.deviceID }) else { return false }
        return device.supports(RelayAdminDevice.guestOperationsFeature)
    }

    private var devicesBlocker: RelayAdminGuestFooterState.Blocker? {
        guard admin.devices.value == nil else { return nil }
        return admin.devices.state.failure == nil
            ? .info("Loading device details…")
            : .init(message: "Device details are unavailable. Retrying…")
    }

    override func renderContent(animated: Bool) {
        let next = RelayAdminGuestEditState(baseline: baseline, list: admin.guests.value, selection: selection,
                                            relayConflict: relayConflict, now: Date())
        state = next
        let items = next.facts.map { fact in
            let row = factRows[fact.key] ?? RCKeyValueRow(label: fact.key)
            factRows[fact.key] = row
            row.configure(RCKeyValueRow.Content(label: fact.key, value: fact.value), animated: animated)
            return RCListGroupView.Item(id: fact.key, view: row)
        }
        if factsSection.group.targetItemIDs != items.map(\.id) { factsSection.setItems(items, animated: false) }
        let showsCallout = next.phase != .editing
        conflictCallout.text = next.phase == .ended ? RelayAdminGuestCopy.grantEnded : RelayAdminGuestCopy.conflict
        if next.phase == .ended || isReloading {
            conflictCallout.setAction(title: nil, handler: nil)
        } else {
            conflictCallout.setAction(title: "Reload") { [weak self] in self?.reload() }
        }
        if conflictCallout.isHidden == showsCallout {
            conflictCallout.isHidden = !showsCallout
            if showsCallout, animated { conflictCallout.shake() }
            if showsCallout { announceConflict() }
        }
        picker.isEnabled = !isBusy && !isReloading && next.phase != .ended
        picker.configure(selection: selection, operationsSupported: operationsSupported,
                         deviceName: baseline.deviceName.isEmpty ? "This device" : baseline.deviceName, animated: animated)
        let blocker = isReloading ? .info("Reloading…") : next.blocker ?? devicesBlocker
        let footerState = RelayAdminGuestFooterState(selection: selection, issues: picker.state.issues, blocker: blocker, isBusy: isBusy)
        footer.configure(footerState, isBusy: isBusy, animated: animated)
        topBar.backButton.isEnabled = !isBusy
    }

    // MARK: Layout

    override func layoutContent(width: CGFloat) -> CGFloat {
        let wide = isWide
        let leftWidth = wide ? min(360, floor(width * 0.36)) : width
        let rightX = wide ? leftWidth + RCSpace.xxxl : 0
        let rightWidth = wide ? width - rightX : width
        let fit = { (view: UIView, width: CGFloat) -> CGFloat in ceil(view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height) }
        var y: CGFloat = 0
        func place(_ view: UIView, x: CGFloat = 0, width: CGFloat, spacing: CGFloat) {
            let height = fit(view, width)
            view.frame = CGRect(x: x, y: y, width: width, height: height)
            view.layoutIfNeeded()
            y += height + spacing
        }
        if !conflictCallout.isHidden {
            place(conflictCallout, width: wide ? leftWidth : width, spacing: RCSpace.xl)
        }
        place(factsSection, width: leftWidth, spacing: RCSpace.lg)
        place(connectionNote, width: leftWidth, spacing: wide ? 0 : RCSpace.xxxl)
        let leftBottom = y
        if wide { y = 0 }
        picker.setUsesColumns(wide && rightWidth >= RelayAdminGuestPermissionPicker.columnsMinimumWidth)
        place(picker, x: rightX, width: rightWidth, spacing: 0)
        return max(leftBottom, y)
    }

    // MARK: Actions

    /// Re-reads the grant, then starts over from its current permissions. A
    /// refresh that failed keeps the conflict: the stored grant is the old one.
    func reload() {
        guard !isBusy, !isReloading else { return }
        isReloading = true
        setNeedsRender()
        Task { @MainActor [weak self] in
            guard let self else { return }
            let store = self.admin.guests
            let before = store.loadedAt
            await store.refresh()
            self.isReloading = false
            let refreshed = store.state.failure == nil && store.loadedAt != nil && store.loadedAt != before
            if refreshed, let fresh = store.value?.first(where: { $0.id == self.grantID }) {
                self.baseline = fresh
                self.selection = Set(fresh.permissions)
                self.relayConflict = false
                self.picker.configure(selection: self.selection, operationsSupported: self.operationsSupported,
                                      deviceName: fresh.deviceName, animated: false)
                self.picker.resetPosition()
            } else if !refreshed {
                let message = store.state.failure?.message ?? "Nothing new came back from the relay. Try again."
                self.showToast(AdminToast(title: "Could not reload", message: message, tone: .error))
                self.announceConflict()
            }
            self.setNeedsRender()
        }
    }

    /// The conflict needs the user's action: VoiceOver moves to it and the
    /// form scrolls to it.
    private func announceConflict() {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.conflictCallout.isHidden else { return }
                self.reveal(self.conflictCallout, animated: true)
                UIAccessibility.post(notification: .layoutChanged, argument: self.conflictCallout)
            }
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // Gone while the prompt was up: the prompt goes with the task.
        if isMovingFromParent || navigationController == nil { saveTask?.cancel() }
    }

#if DEBUG
    fileprivate func relayConflictForDebug() {
        relayConflict = true
        setNeedsRender()
    }
#endif

    override func submit() {
        guard !isBusy, !isReloading, devicesBlocker == nil, let state, state.phase == .editing, !state.isUnchanged,
              RelayAdminGuestPermissionRules.issues(selection, operationsSupported: operationsSupported, device: baseline.deviceName).isEmpty
        else { return }
        let grant = baseline
        let permissions = RelayAdminGuestPermissionRules.ordered(selection)
        // The relay this change is confirmed for, captured before the prompt.
        guard saveTask == nil, let relay = admin.context else { return }
        isBusy = true
        saveTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.saveTask = nil }
            guard await self.confirmDeviceOwner(reason: "change permissions for “\(RelayAdminGuestListState.title(of: grant))”"),
                  !Task.isCancelled else {
                self.isBusy = false
                return
            }
            do {
                let admin = self.admin
                let result = try await admin.run(on: relay) { try await admin.guests.updatePermissions(of: grant, to: permissions) }
                self.isBusy = false
                let feedback = RelayAdminGuestFeedback.permissionsSaved(result)
                RCHaptics.play(feedback.tone == .warning ? .warning : .success)
                self.showToast(AdminToast(title: feedback.title, message: feedback.message, tone: feedback.tone.toastTone))
                if self.navigationController?.topViewController === self { self.handleBack() }
            } catch {
                self.isBusy = false
                let failure = RelayAdminFailure(error)
                guard !failure.isSilent else { return }
                RCHaptics.play(.error)
                if failure.isConflict {
                    self.relayConflict = true
                    self.setNeedsRender()
                } else {
                    self.showToast(AdminToast(title: "Could not save permissions", message: failure.message, tone: .error))
                }
            }
        }
    }
}

#if DEBUG
extension RelayAdminGuestEditViewController {
    /// Screenshot hook: the state after the relay refused a stale save.
    func debugMarkConflict() {
        loadViewIfNeeded()
        relayConflictForDebug()
    }
}
#endif

extension RelayAdminGuestFeedback.Tone {
    var toastTone: RCToast.Tone {
        switch self {
        case .success: .success
        case .warning: .warning
        case .info: .info
        }
    }
}
