import RctlClient
import UIKit

/// Creates a one-time guest link: label, device, lifetime, direct
/// connections and permissions. On success the invitation replaces this
/// form on the stack, so Back from the invitation returns to the list rather
/// than to a filled form that could create a second link by accident.
@MainActor
final class RelayAdminGuestCreateViewController: RelayAdminGuestFormViewController {
    /// The lifetime chosen last, for the rest of this app session.
    private static var sessionLifetime = RelayAdminChoices.defaultGuestLifetime

    private let labelField = RCTextField(label: "Guest label", placeholder: RelayAdminChoices.defaultGuestLabel, icon: .tag)
    private let accessGroup = RCListGroupView()
    private let deviceRow = RCListRow(content: .init(title: "", glyph: .tablet, tileTone: .neutral))
    private let lifetimeRow = RCListRow(content: .init(title: "", glyph: .history, tileTone: .neutral))
    private let directGroup = RCListGroupView()
    private let directRow = RCToggleRow(title: RelayAdminGuestCopy.directTitle, detail: RelayAdminGuestCopy.directHelp)
    private let shieldNote = RelayAdminGuestNoteView(icon: .shieldCheck, text: RelayAdminGuestCopy.shieldNote)
    let picker = RelayAdminGuestPermissionPicker()

    private(set) var selection = RelayAdminGuestPermissionRules.defaultSelection
    private(set) var deviceID: String?
    private(set) var lifetime = RelayAdminGuestCreateViewController.sessionLifetime
    private(set) var allowDirect = false
    private var footerState: RelayAdminGuestFooterState?
    private var createTask: Task<Void, Never>?

    init(environment: AppEnvironment) {
        super.init(environment: environment, title: RelayAdminGuestCopy.createTitle, intro: RelayAdminGuestCopy.createIntro,
                   buttonTitle: "Create link", buttonIcon: .link)
        footer.button.accessibilityIdentifier = "guest-create-submit"
    }

    override var observedStores: [any RelayAdminStoring] { [admin.devices] }

    override func viewDidLoad() {
        labelField.accessibilityIdentifier = "guest-label-field"
        labelField.textField.returnKeyType = .done
        labelField.textField.autocapitalizationType = .sentences
        labelField.onChange = { [weak self] text in
            // Leave an IME composition alone; the committed text is clamped.
            guard let self, self.labelField.textField.markedTextRange == nil else { return }
            let limited = RelayAdminGuestCreateRules.limitedLabel(text)
            if limited != text { self.labelField.text = limited }
        }
        labelField.onReturn = { [weak self] in
            _ = self?.labelField.resignFirstResponder()
            return false
        }
        deviceRow.accessibilityIdentifier = "guest-device-row"
        deviceRow.accessibilityHintText = "Chooses the device the guest can use."
        deviceRow.onTap = { [weak self] in self?.chooseDevice() }
        lifetimeRow.accessibilityIdentifier = "guest-lifetime-row"
        lifetimeRow.accessibilityHintText = "Chooses how long the access lasts."
        lifetimeRow.onTap = { [weak self] in self?.chooseLifetime() }
        accessGroup.setItems([RCListGroupView.Item(id: "device", view: deviceRow), RCListGroupView.Item(id: "lifetime", view: lifetimeRow)], animated: false)
        directRow.accessibilityIdentifier = "guest-direct-toggle"
        directRow.onChange = { [weak self] on in self?.allowDirect = on }
        directGroup.separatorInset = RCListRow.insets.left
        directGroup.setItems([RCListGroupView.Item(id: "direct", view: directRow)], animated: false)
        picker.onChange = { [weak self] next in
            self?.selection = next
            self?.setNeedsRender()
        }
        picker.onHeightChange = { [weak self] in self?.setNeedsContentLayout(animated: UIView.inheritedAnimationDuration > 0) }
        for group in [accessGroup, directGroup] {
            group.onHeightChange = { [weak self] _ in self?.setNeedsContentLayout(animated: UIView.inheritedAnimationDuration > 0) }
        }
        [labelField, accessGroup, directGroup, shieldNote, picker].forEach(contentView.addSubview)
        super.viewDidLoad()
    }

    // MARK: State

    private var eligibleDevices: [RelayAdminDevice] { admin.guests.eligibleDevices }
    private var chosenDevice: RelayAdminDevice? {
        guard let deviceID else { return nil }
        return admin.devices.value?.first { $0.id == deviceID }
    }

    private var operationsSupported: Bool {
        // Before a device is chosen, nothing is marked unavailable.
        chosenDevice.map { $0.supports(RelayAdminDevice.guestOperationsFeature) } ?? true
    }

    override func renderContent(animated: Bool) {
        let eligible = eligibleDevices
        // Preselect once a device exists; a later loss of the chosen device is
        // explained instead of silently retargeting the link.
        if deviceID == nil, admin.devices.value != nil {
            deviceID = RelayAdminGuestCreateRules.device(preferring: nil, among: eligible)?.id
        }
        let device = chosenDevice
        let placeholder = admin.devices.value == nil ? "Loading devices…" : deviceID == nil ? "No device available" : "Device unavailable"
        deviceRow.configure(.init(title: device?.name ?? placeholder,
                                  detail: device.map { "Device · \(RelayAdminGuestCreateRules.deviceDetail($0))" } ?? "Device",
                                  glyph: .tablet, tileTone: .neutral, trailing: eligible.isEmpty ? .none : .chevron,
                                  appearsEnabled: !eligible.isEmpty && !isBusy), animated: animated)
        deviceRow.isEnabled = !isBusy
        lifetimeRow.configure(.init(title: RelayAdminGuestLifetime.title(for: lifetime), detail: "Access lifetime",
                                    glyph: .history, tileTone: .neutral, trailing: .chevron, appearsEnabled: !isBusy), animated: animated)
        lifetimeRow.isEnabled = !isBusy
        directRow.setOn(allowDirect, animated: animated)
        directRow.isEnabled = !isBusy
        labelField.isEnabled = !isBusy
        picker.isEnabled = !isBusy
        picker.configure(selection: selection, operationsSupported: operationsSupported,
                         deviceName: device?.name ?? "This device", animated: animated)
        let blocker = RelayAdminGuestCreateRules.deviceBlocker(chosen: deviceID, eligible: eligible, devicesLoaded: admin.devices.value != nil)
        let state = RelayAdminGuestFooterState(selection: selection, issues: picker.state.issues, blocker: blocker, isBusy: isBusy)
        footerState = state
        footer.configure(state, isBusy: isBusy, animated: animated)
        topBar.backButton.isEnabled = !isBusy
    }

    // MARK: Layout

    override func layoutContent(width: CGFloat) -> CGFloat {
        let wide = isWide
        let leftWidth = wide ? min(360, floor(width * 0.36)) : width
        let gap: CGFloat = wide ? RCSpace.xxxl : 0
        let rightX = wide ? leftWidth + gap : 0
        let rightWidth = wide ? width - rightX : width
        let fit = { (view: UIView, width: CGFloat) -> CGFloat in ceil(view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height) }
        var y: CGFloat = 0
        func place(_ view: UIView, x: CGFloat = 0, width: CGFloat, spacing: CGFloat) {
            let height = fit(view, width)
            view.frame = CGRect(x: x, y: y, width: width, height: height)
            view.layoutIfNeeded()
            y += height + spacing
        }
        place(labelField, width: leftWidth, spacing: RCSpace.xl)
        place(accessGroup, width: leftWidth, spacing: RCSpace.lg)
        place(directGroup, width: leftWidth, spacing: RCSpace.lg)
        place(shieldNote, width: leftWidth, spacing: wide ? 0 : RCSpace.xxxl)
        let leftBottom = y
        if wide { y = 0 }
        picker.setUsesColumns(wide && rightWidth >= RelayAdminGuestPermissionPicker.columnsMinimumWidth)
        place(picker, x: rightX, width: rightWidth, spacing: 0)
        return max(leftBottom, y)
    }

    // MARK: Choices

    private func chooseDevice() {
        let eligible = eligibleDevices
        guard !eligible.isEmpty, !isBusy else { return }
        let items = eligible.map { device in
            RCMenuItem(device.name, subtitle: RelayAdminGuestCreateRules.deviceDetail(device), icon: .tablet,
                       isChecked: device.id == deviceID) { [weak self] in
                self?.deviceID = device.id
                self?.setNeedsRender()
            }
        }
        RCMenu.present([RCMenuSection(title: "Device", items: items)], from: deviceRow, direction: .automatic, alignment: .leading)
    }

    private func chooseLifetime() {
        guard !isBusy else { return }
        let items = RelayAdminGuestLifetime.options.map { option in
            RCMenuItem(option.title, isChecked: option.seconds == lifetime) { [weak self] in
                self?.lifetime = option.seconds
                Self.sessionLifetime = option.seconds
                self?.setNeedsRender()
            }
        }
        RCMenu.present([RCMenuSection(title: "Access lifetime", items: items)], from: lifetimeRow, direction: .automatic, alignment: .leading)
    }

    // MARK: Create

    override func submit() {
        guard !isBusy, let deviceID, let device = chosenDevice, footerState?.canSubmit == true else { return }
        let request = RelayAdminGuestCreateRules.request(device: deviceID, label: labelField.text, permissions: selection,
                                                         lifetime: lifetime, allowDirect: allowDirect)
        // The relay this link is confirmed for, captured before the prompt.
        guard createTask == nil, let relay = admin.context else { return }
        view.endEditing(true)
        // Busy from the first tap, so a second tap cannot raise a second prompt.
        isBusy = true
        createTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.createTask = nil }
            guard await self.confirmDeviceOwner(reason: "create a guest link for “\(device.name)”"), !Task.isCancelled else {
                self.isBusy = false
                return
            }
            do {
                let admin = self.admin
                let invitation = try await admin.run(on: relay) { try await admin.guests.create(request) }
                RCHaptics.play(.success)
                let label = request.label.isEmpty ? RelayAdminChoices.defaultGuestLabel : request.label
                self.showInvitation(invitation, label: label, device: device.name)
            } catch {
                self.isBusy = false
                let failure = RelayAdminFailure(error)
                guard !failure.isSilent else { return }
                RCHaptics.play(.error)
                self.showToast(AdminToast(title: "Could not create the link", message: failure.message, tone: .error))
            }
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // Gone while the prompt was up: the prompt goes with the task.
        if isMovingFromParent || navigationController == nil { createTask?.cancel() }
    }

    private func showInvitation(_ invitation: RelayAdminGuestInvitation, label: String, device: String) {
        let screen = RelayAdminGuestInvitationViewController(environment: environment, invitation: invitation, label: label, device: device)
        guard let navigationController, let index = navigationController.viewControllers.firstIndex(of: self) else { return }
        var stack = navigationController.viewControllers
        stack[index] = screen
        navigationController.setViewControllers(stack, animated: true)
    }

#if DEBUG
    /// Screenshot hooks: a filled form without typing.
    func applyDebugState(label: String?, query: String?) {
        loadViewIfNeeded()
        if let label { labelField.text = label }
        if let query {
            picker.searchField.text = query
            picker.searchField.onChange?(query)
        }
    }
#endif
}
