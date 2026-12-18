import RctlClient
import UIKit

/// One controller: its access and the profile it reported.
@MainActor
final class RelayAdminControllerDetailViewController: AdminDetailViewController {
    let controllerID: String
    private lazy var access = addGroup("Access")
    private lazy var device = addGroup("Device")

    init(environment: AppEnvironment, controllerID: String) {
        self.controllerID = controllerID
        let name = environment.relayAdmin.controllers.controller(id: controllerID)?.name ?? "Controller"
        super.init(environment: environment, route: .relayAdminController(id: controllerID), section: nil, title: name, presentation: .pushed)
        _ = access
        _ = device
    }

    override var observedStores: [any RelayAdminStoring] { [admin.controllers] }

    override func contentPhase() -> AdminContentPhase {
        if admin.controllers.hasLoaded, admin.controllers.controller(id: controllerID) == nil {
            return .empty(AdminEmptyState(glyph: .smartphone, title: "Controller removed", message: "This controller is no longer on the relay."))
        }
        return .from(admin.controllers.state)
    }

    override func renderContent(animated: Bool) {
        guard let controller = admin.controllers.controller(id: controllerID) else { return }
        setScreenTitle(controller.name)
        let now = Date()
        access.apply([
            ("Status", controller.isActive ? "Authorized" : "Revoked"),
            ("Paired", RelayAdminFormat.absolute(controller.createdAt)),
            ("Last request", controller.lastSeenAt.map { RelayAdminFormat.relative($0, now: now) } ?? "never"),
            ("Permissions", controller.scopes.map(RelayAdminScopeCatalog.label(for:)).joined(separator: ", ")),
        ], animated: animated)
        device.apply([
            ("Device", RelayAdminFormat.controllerDevice(controller)),
            ("Key fingerprint", controller.keyFingerprint.map { "SHA-256 \(RelayAdminFormat.shortID($0, head: 12, tail: 8))" } ?? RelayAdminFormat.missing),
        ], animated: animated)
    }
}
