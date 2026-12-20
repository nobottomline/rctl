import RctlClient
import UIKit

/// Runs device actions for a screen (the Devices list and the device
/// detail): confirmation naming the device, device-owner authentication
/// where the contract requires it, the store mutation, and a toast. Nothing
/// is retried automatically.
@MainActor
struct RelayAdminDeviceActions {
    /// Weak: a menu action or a VoiceOver action can outlive its screen.
    weak var host: AdminSectionViewController?

    /// Approving lets a device onto the relay, so it asks for the owner first.
    /// Only a connected device can take its credential; the latest list is
    /// checked again after the prompts, which can take a while.
    @discardableResult
    func approve(_ device: RelayAdminDevice) async -> Bool {
        guard let host else { return false }
        let devices = host.admin.devices
        let name = device.name
        guard RelayAdminDeviceRules.canApprove(devices.device(id: device.id) ?? device) else {
            host.showToast(AdminToast(title: "\(name) is offline", message: RelayAdminDeviceCopy.approvalNeedsConnection, tone: .info))
            return false
        }
        let approved = await host.perform(confirmation: RelayAdminDeviceCopy.approveConfirmation(name: name),
                                          ownerReason: RelayAdminDeviceCopy.approveReason(name: name),
                                          success: { _ in RelayAdminDeviceCopy.approvedToast(name: name) }) { [devices] () async throws -> Void in
            guard RelayAdminDeviceRules.canApprove(devices.device(id: device.id) ?? device) else {
                throw RelayAdminFailure(message: RelayAdminDeviceCopy.approvalNeedsConnection)
            }
            try await devices.approve(id: device.id)
        } != nil
        if approved {
            let appModel = host.environment.appModel
            Task { await appModel.refreshDevices(silent: true) }
        }
        return approved
    }

    /// Revocation only confirms: an emergency revoke is never slowed down.
    @discardableResult
    func revoke(_ device: RelayAdminDevice) async -> Bool {
        guard let host else { return false }
        let devices = host.admin.devices
        let name = device.name
        return await host.perform(confirmation: RelayAdminDeviceCopy.revokeConfirmation(name: name),
                                  success: { _ in RelayAdminDeviceCopy.revokedToast(name: name) }) { [devices] in
            try await devices.revoke(id: device.id)
        } != nil
    }

    @discardableResult
    func delete(_ device: RelayAdminDevice) async -> Bool {
        guard let host else { return false }
        let devices = host.admin.devices
        let name = device.name
        return await host.perform(confirmation: RelayAdminDeviceCopy.deleteConfirmation(name: name),
                                  success: { _ in RelayAdminDeviceCopy.deletedToast(name: name) }) { [devices] in
            try await devices.delete(id: device.id)
        } != nil
    }

    func update(_ device: RelayAdminDevice) async -> RelayAdminDeviceUpdateJob? {
        guard let host else { return nil }
        let devices = host.admin.devices
        let name = device.name
        return await host.perform(confirmation: RelayAdminDeviceCopy.updateConfirmation(name: name),
                                  ownerReason: RelayAdminDeviceCopy.updateReason(name: name),
                                  success: { _ in RelayAdminDeviceCopy.updateStartedToast(name: name) }) { [devices] in
            try await devices.startUpdate(id: device.id)
        }
    }

    @discardableResult
    func respring(_ device: RelayAdminDevice) async -> Bool {
        guard let host else { return false }
        let devices = host.admin.devices
        let name = device.name
        return await host.perform(confirmation: RelayAdminDeviceCopy.respringConfirmation(name: name),
                                  ownerReason: RelayAdminDeviceCopy.respringReason(name: name),
                                  success: { _ in RelayAdminDeviceCopy.respringToast(name: name) }) { [devices] in
            try await devices.respring(id: device.id)
        } != nil
    }

    /// The identifier is not a secret, but it still stays on this phone and
    /// expires like every other administration copy.
    func copyID(_ device: RelayAdminDevice, to pasteboard: SecretPasteboardWriting = UIPasteboard.general) {
        SecretPasteboard.copy(device.id, to: pasteboard)
        RCHaptics.play(.success)
        host?.showToast(RelayAdminDeviceCopy.copiedIDToast)
    }

    /// Opens the Local network access sheet. `detail` supplies the current
    /// mode; the sheet makes its own reads when the caller has none.
    func presentLocalAccess(_ device: RelayAdminDevice, detail: RelayAdminDeviceDetail? = nil, onApplied: (() -> Void)? = nil) {
        guard let host else { return }
        let devices = host.admin.devices
        let sheet = RelayAdminDeviceLocalAccessViewController(
            device: device,
            detail: detail ?? devices.detail(for: device.id),
            host: host,
            onApplied: onApplied
        )
        sheet.prepareFittingSize(width: min(host.view.bounds.width, 540))
        RCSheet.present(sheet, from: host, detents: [.fitting], isDismissible: false)
    }

    // MARK: Menus

    /// The row menu: every available action, destructive ones last.
    func menu(for device: RelayAdminDevice, status: RelayAdminStatus?, onDetails: @escaping @MainActor () -> Void) -> [RCMenuSection] {
        let actions = RelayAdminDeviceAction.available(for: device, status: status)
        let busy = host?.admin.devices.hasPendingMutation(id: device.id) ?? false
        func item(_ action: RelayAdminDeviceAction) -> RCMenuItem {
            let reason = action.unavailableReason(for: device)
            return RCMenuItem(action.title, subtitle: reason, icon: Self.glyph(for: action), role: action.isDestructive ? .destructive : .normal,
                              isEnabled: reason == nil && (!busy || action == .details || action == .copyID)) {
                performOnCurrent(action, id: device.id, onDetails: onDetails)
            }
        }
        return [
            RCMenuSection(title: device.name, items: actions.filter { !$0.isDestructive }.map(item)),
            RCMenuSection(items: actions.filter(\.isDestructive).map(item)),
        ].filter { !$0.items.isEmpty }
    }

    /// The same actions as VoiceOver custom actions on the row. Activating
    /// the row already opens details, so that one is left out.
    func accessibilityActions(for device: RelayAdminDevice, status: RelayAdminStatus?, onDetails: @escaping @MainActor () -> Void) -> [UIAccessibilityCustomAction] {
        let busy = host?.admin.devices.hasPendingMutation(id: device.id) ?? false
        let id = device.id
        return RelayAdminDeviceAction.available(for: device, status: status)
            .filter { $0 != .details && $0.unavailableReason(for: device) == nil && (!busy || $0 == .copyID) }
            .map { action in
                UIAccessibilityCustomAction(name: action.title.replacingOccurrences(of: "…", with: "")) { _ in
                    MainActor.assumeIsolated { performOnCurrent(action, id: id, onDetails: onDetails) }
                }
            }
    }

    /// Menus and VoiceOver actions are built at one render and run later:
    /// they act on the device as the list has it now, or not at all.
    @discardableResult
    private func performOnCurrent(_ action: RelayAdminDeviceAction, id: String, onDetails: @escaping @MainActor () -> Void) -> Bool {
        guard let device = host?.admin.devices.device(id: id) else { return false }
        perform(action, on: device, onDetails: onDetails)
        return true
    }

    func perform(_ action: RelayAdminDeviceAction, on device: RelayAdminDevice, onDetails: @escaping @MainActor () -> Void) {
        switch action {
        case .details: onDetails()
        case .approve: Task { await approve(device) }
        case .revoke: Task { await revoke(device) }
        case .localAccess: presentLocalAccess(device)
        case .update: Task { _ = await update(device) }
        case .copyID: copyID(device)
        case .delete: Task { await delete(device) }
        }
    }

    static func glyph(for action: RelayAdminDeviceAction) -> RCIconGlyph {
        switch action {
        case .details: .info
        case .approve: .badgeCheck
        case .revoke: .octagonX
        case .localAccess: .wifi
        case .update: .download
        case .copyID: .copy
        case .delete: .trash2
        }
    }

    static func glyph(for action: RelayAdminDeviceDetailAction) -> RCIconGlyph {
        switch action {
        case .openRemote: .screenShare
        case .approve: .badgeCheck
        case .localAccess: .wifi
        case .update: .download
        case .respring: .rotateCcw
        case .revoke: .octagonX
        case .delete: .trash2
        }
    }
}
