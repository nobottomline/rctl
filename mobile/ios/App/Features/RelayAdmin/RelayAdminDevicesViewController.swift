import RctlClient
import UIKit

/// Devices section (stub until the full screen lands): every device with its
/// status; selecting one opens its detail.
@MainActor
final class RelayAdminDevicesViewController: AdminListSectionViewController {
    private lazy var list = addList(title: "All devices") { [weak self] id in self?.open(.relayAdminDevice(id: id)) }

    init(environment: AppEnvironment, presentation: Presentation) {
        super.init(environment: environment, route: .relayAdminSection(.devices), section: .devices,
                   title: RelayAdminSection.devices.title, presentation: presentation)
        _ = list
    }

    override var observedStores: [any RelayAdminStoring] { [admin.devices] }

    override func contentPhase() -> AdminContentPhase {
        .from(admin.devices.state, empty: AdminEmptyState(
            glyph: .tabletSmartphone, title: "No devices yet",
            message: "Download a private package from Enrollment and install it to see the device appear here."
        )) { $0.isEmpty }
    }

    override func staleResourceDate() -> Date? {
        admin.devices.state.failure != nil ? admin.devices.loadedAt : nil
    }

    override func renderContent(animated: Bool) {
        let devices = admin.devices.value ?? []
        list.apply(devices.map { device in
            let (text, tone): (String, RCStatusBadge.Tone) = switch device.status {
            case .pending: ("Pending", .attention)
            case .approved: device.online ? ("Online", .success) : ("Offline", .neutral)
            case .revoked: ("Revoked", .danger)
            case .unrecognized: ("Unknown", .neutral)
            }
            let detail = [device.daemonVersion.map { "rctld \($0)" }, device.compatible ? nil : "incompatible"]
                .compactMap { $0 }.joined(separator: " · ")
            return AdminRowModel(id: device.id, content: RCListRow.Content(
                title: device.name, detail: detail.isEmpty ? RelayAdminFormat.shortID(device.id) : detail,
                glyph: .tabletSmartphone, tileTone: device.status == .approved && device.online ? .accent : .neutral,
                trailing: .badgeAndChevron(text: text, tone: tone, busy: false)
            ), accessibilityIdentifier: "admin-device-\(device.id)")
        }, animated: animated)
    }
}
