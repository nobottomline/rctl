import Combine
import RctlRealtime
import UIKit

/// Every secondary screen is a push onto one navigation stack rooted at
/// Devices, so the system back gesture always returns.
enum AppRoute: Equatable {
    case pairRelay
    case scanPairingCode
    /// Add (nil) or edit a saved local device.
    case localDevice(editing: LocalDeviceProfile?)
    /// Save a discovered device, optionally replacing a saved entry's address.
    case discoveredDevice(LocalDeviceProfile, replacing: LocalDeviceProfile?)
    case localControl(LocalDeviceProfile)
    case relayControl(deviceID: String)
    /// Relay administration hub, optionally opened on an area (wide layouts
    /// show it beside the sidebar).
    case relayAdmin(section: RelayAdminSection?)
    /// One administration area as its own screen (compact layouts).
    case relayAdminSection(RelayAdminSection)
    case relayAdminDevice(id: String)
    case relayAdminController(id: String)
    case relayAdminSession(id: String)
    // Secret-bearing transient screens (pairing code, token, invitation) are
    // presented by their section, never routed: secrets do not live in routes.
#if DEBUG
    /// Design-system gallery for visual review (`--rctl-route=gallery`).
    case gallery
#endif

    var isPairing: Bool {
        self == .pairRelay || self == .scanPairingCode
    }

    var isRelayAdmin: Bool {
        switch self {
        case .relayAdmin, .relayAdminSection, .relayAdminDevice, .relayAdminController, .relayAdminSession: true
        default: false
        }
    }
}

/// Screens know the route they were created for; the router uses it to
/// reconcile the stack (e.g. pop pairing screens after a successful claim).
@MainActor
protocol AppRoutable: UIViewController {
    var route: AppRoute { get }
}

@MainActor
final class AppRouter {
    private unowned let environment: AppEnvironment
    private(set) weak var navigationController: RCNavigationController?
    private var cancellables: Set<AnyCancellable> = []

    init(environment: AppEnvironment) {
        self.environment = environment
    }

    func makeRootNavigationController() -> RCNavigationController {
        let root = DevicesViewController(environment: environment)
        let navigation = RCNavigationController(rootViewController: root)
        navigationController = navigation
        return navigation
    }

    var routes: [AppRoute] {
        navigationController?.viewControllers.compactMap { ($0 as? AppRoutable)?.route } ?? []
    }

    func push(_ route: AppRoute, animated: Bool = true) {
        guard let navigationController else { return }
        // Ignore double taps that would push the same screen twice.
        if let top = navigationController.topViewController as? AppRoutable, top.route == route { return }
        navigationController.pushViewController(makeViewController(for: route), animated: animated)
    }

    /// Relay administration on `section`: the hub alone where the hub shows
    /// areas beside its sidebar, otherwise the hub with the area above it.
    func relayAdminRoutes(section: RelayAdminSection?) -> [AppRoute] {
        guard let section else { return [.relayAdmin(section: nil)] }
        let view = navigationController?.view
        let regular = view.map { $0.traitCollection.horizontalSizeClass == .regular && $0.bounds.width >= RelayAdminViewController.regularMinimumWidth } ?? false
        return regular ? [.relayAdmin(section: section)] : [.relayAdmin(section: section), .relayAdminSection(section)]
    }

    /// Replaces everything above Devices with `routes`.
    func setStack(_ routes: [AppRoute], animated: Bool = true) {
        guard let navigationController, let root = navigationController.viewControllers.first else { return }
        navigationController.setViewControllers([root] + routes.map(makeViewController(for:)), animated: animated)
    }

    func pop(animated: Bool = true) {
        navigationController?.popViewController(animated: animated)
    }

    func popToRoot(animated: Bool = true) {
        navigationController?.popToRootViewController(animated: animated)
    }

    /// Pairing finished somewhere in the flow: return to the device list.
    /// Only a change of the selected relay identity counts; authorization
    /// updates to the current profile (renames, permissions from the heartbeat)
    /// must not close a pairing screen the user is working in.
    func startObservingPairing() {
        environment.appModel.$profile
            .map { profile in profile.map { "\($0.relayID)\n\($0.origin)\n\($0.controller.id)" } }
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] identity in
                MainActor.assumeIsolated {
                    guard let self, identity != nil, self.routes.contains(where: \.isPairing) else { return }
                    self.popToRoot()
                }
            }
            .store(in: &cancellables)
    }

    /// Administration screens close as soon as this phone may no longer
    /// administer the relay they belong to (relay switched, `relay.admin`
    /// removed, feature gone). Secrets presented by those screens close with them.
    func startObservingRelayAdmin() {
        environment.relayAdmin.$context
            .map { $0.map { "\($0.relayID)\n\($0.origin)\n\($0.controllerID)" } }
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.closeRelayAdministration() }
            }
            .store(in: &cancellables)
    }

    func closeRelayAdministration() {
        // Package files outlive no administration screen, shown or not.
        environment.shareFiles.removeAll()
        guard let navigationController,
              let first = navigationController.viewControllers.firstIndex(where: { ($0 as? AppRoutable)?.route.isRelayAdmin == true }),
              first > 0 else { return }
        // Dismissing from the presenter removes the whole chain: a secret
        // screen and the dialog or share sheet it presented. Dismissing the
        // top controller would only close what the secret screen presented.
        if navigationController.presentedViewController != nil {
            navigationController.dismiss(animated: false)
        }
        navigationController.popToViewController(navigationController.viewControllers[first - 1], animated: true)
        if !environment.relayAdmin.isAvailable {
            RCToast.show("Relay administration closed", message: "This phone can no longer administer that relay.",
                         tone: .info, icon: .shieldAlert, in: navigationController.view.window)
        }
    }

    func makeViewController(for route: AppRoute) -> UIViewController {
        switch route {
        case .pairRelay:
            return PairingViewController(environment: environment)
        case .scanPairingCode:
            return ScannerViewController(environment: environment)
        case let .localDevice(editing):
            return LocalDeviceEditorViewController(environment: environment, editing: editing, suggested: nil)
        case let .discoveredDevice(suggested, replacing):
            return LocalDeviceEditorViewController(environment: environment, editing: replacing, suggested: suggested)
        case let .localControl(device):
            return RemoteSessionViewController(environment: environment, target: .local(device))
        case let .relayControl(deviceID):
            return RemoteSessionViewController(environment: environment, target: .relay(deviceID: deviceID))
        case let .relayAdmin(section):
            return RelayAdminViewController(environment: environment, section: section)
        case let .relayAdminSection(section):
            return RelayAdminScreens.make(section, environment: environment, presentation: .pushed)
        case let .relayAdminDevice(id):
            return RelayAdminDeviceDetailViewController(environment: environment, deviceID: id)
        case let .relayAdminController(id):
            return RelayAdminControllerDetailViewController(environment: environment, controllerID: id)
        case let .relayAdminSession(id):
            return RelayAdminSessionDetailViewController(environment: environment, sessionID: id)
#if DEBUG
        case .gallery:
            return DesignGalleryViewController(environment: environment)
#endif
        }
    }
}
