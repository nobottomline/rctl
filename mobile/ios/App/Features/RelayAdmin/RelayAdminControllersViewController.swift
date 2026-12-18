import RctlClient
import UIKit

/// Controllers section (stub until the full screen lands): authorized and
/// revoked controllers; selecting one opens its detail.
@MainActor
final class RelayAdminControllersViewController: AdminListSectionViewController {
    private lazy var authorizedList = addList(title: "Authorized") { [weak self] id in self?.open(.relayAdminController(id: id)) }
    private lazy var revokedList = addList(title: "Revoked") { [weak self] id in self?.open(.relayAdminController(id: id)) }

    init(environment: AppEnvironment, presentation: Presentation) {
        super.init(environment: environment, route: .relayAdminSection(.controllers), section: .controllers,
                   title: RelayAdminSection.controllers.title, presentation: presentation)
        _ = authorizedList
        _ = revokedList
    }

    override var observedStores: [any RelayAdminStoring] { [admin.controllers] }

    override func contentPhase() -> AdminContentPhase {
        .from(admin.controllers.state, empty: AdminEmptyState(
            glyph: .smartphone, title: "No controllers", message: "No native controllers are paired with this relay."
        )) { $0.isEmpty }
    }

    override func staleResourceDate() -> Date? {
        admin.controllers.state.failure != nil ? admin.controllers.loadedAt : nil
    }

    override func renderContent(animated: Bool) {
        let store = admin.controllers
        func row(_ controller: RelayAdminController) -> AdminRowModel {
            let isThisPhone = store.isCurrentController(controller.id)
            let title = isThisPhone ? "\(controller.name) (this phone)" : controller.name
            let presence: (String, RCStatusBadge.Tone) = if !controller.isActive { ("Revoked", .danger) }
                else { switch controller.presence { case .online: ("Online", .success); case .offline: ("Offline", .neutral); default: ("Unknown", .neutral) } }
            return AdminRowModel(id: controller.id, content: RCListRow.Content(
                title: title, detail: RelayAdminFormat.controllerDevice(controller),
                glyph: RelayAdminFormat.isTablet(controller) ? .tablet : .smartphone,
                tileTone: controller.isActive ? .accent : .neutral,
                trailing: .badgeAndChevron(text: presence.0, tone: presence.1, busy: false)
            ), accessibilityIdentifier: "admin-controller-\(controller.id)")
        }
        revokedList.section.isHidden = store.revoked.isEmpty
        authorizedList.apply(store.authorized.map(row), animated: animated)
        revokedList.apply(store.revoked.map(row), animated: animated)
    }
}
