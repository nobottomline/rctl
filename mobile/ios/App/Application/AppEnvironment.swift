import Combine
import UIKit

/// Scene-wide dependencies. Created once per (single) scene and passed to
/// every screen through its initializer; there are no global singletons.
@MainActor
final class AppEnvironment {
    let appModel: ControllerAppModel
    let localDevices: LocalDevicesModel
    let appearance: RCAppearanceStore
    let lifecycle: AppLifecycle
    /// Relay administration for the selected relay (empty unless allowed).
    let relayAdmin: RelayAdminModel
    /// Biometrics or passcode before sensitive administration actions.
    let deviceOwnerAuthentication: DeviceOwnerAuthenticating
    /// App-private files that exist only while a share sheet uses them.
    let shareFiles: TemporaryShareFiles
    private(set) var router: AppRouter!
    private let presence: PresenceCoordinator
    private let alerts: AppAlertsCoordinator

    init(
        appModel: ControllerAppModel = ControllerAppModel(),
        localDevices: LocalDevicesModel = LocalDevicesModel(),
        appearance: RCAppearanceStore = RCAppearanceStore(),
        lifecycle: AppLifecycle = AppLifecycle(),
        relayAdmin: RelayAdminModel? = nil,
        deviceOwnerAuthentication: DeviceOwnerAuthenticating? = nil,
        shareFiles: TemporaryShareFiles = TemporaryShareFiles()
    ) {
        self.appModel = appModel
        self.localDevices = localDevices
        self.appearance = appearance
        self.lifecycle = lifecycle
        self.relayAdmin = relayAdmin ?? Self.makeRelayAdmin(appModel: appModel, lifecycle: lifecycle)
        self.deviceOwnerAuthentication = deviceOwnerAuthentication ?? Self.makeDeviceOwnerAuthentication()
        self.shareFiles = shareFiles
        presence = PresenceCoordinator(appModel: appModel, lifecycle: lifecycle)
        alerts = AppAlertsCoordinator(appModel: appModel, localDevices: localDevices)
        router = AppRouter(environment: self)
    }

    func start(in window: UIWindow) {
        alerts.window = window
        router.startObservingPairing()
        router.startObservingRelayAdmin()
        Task { await appModel.restore() }
        // Share files from a run that ended mid-share; file I/O stays off the main thread.
        let shareFiles = shareFiles
        Task.detached(priority: .utility) {
            shareFiles.sweep()
            RemoteTemporaryRoots.sweepEarlierRuns()
        }
        DebugLaunch.apply(to: self)
    }

    /// Live administration follows the selected profile and its relay's
    /// capabilities; `--rctl-demo` uses the in-memory relay instead.
    private static func makeRelayAdmin(appModel: ControllerAppModel, lifecycle: AppLifecycle) -> RelayAdminModel {
#if DEBUG
        if DebugLaunch.isDemo {
            return RelayAdminModel(service: DemoRelayAdminService(), context: Just(DemoRelayAdminService.context).eraseToAnyPublisher(),
                                   sceneActive: lifecycle.$isActive.eraseToAnyPublisher())
        }
#endif
        let context = appModel.$profile.combineLatest(appModel.$relayCapabilities)
            .map { profile, capabilities -> RelayAdminContext? in
                guard let profile, profile.controller.scopes.contains(.relayAdmin),
                      capabilities?.supportsRelayAdministration == true else { return nil }
                return RelayAdminContext(profile: profile)
            }
            .eraseToAnyPublisher()
        return RelayAdminModel(service: LiveRelayAdminService(appModel: appModel), context: context,
                               sceneActive: lifecycle.$isActive.eraseToAnyPublisher())
    }

    /// Remote tools build their own (a fresh context per prompt either way).
    static func makeDeviceOwnerAuthentication() -> DeviceOwnerAuthenticating {
#if DEBUG
        switch DebugLaunch.argument("rctl-device-auth") {
        case "allow": return StubDeviceOwnerAuthentication(result: .authorized)
        case "deny": return StubDeviceOwnerAuthentication(result: .failed("This phone could not confirm it is you. Try again."))
        case "cancel": return StubDeviceOwnerAuthentication(result: .cancelled)
        default: break
        }
#endif
        return LocalDeviceOwnerAuthentication()
    }
}

/// Foreground state of the scene, observable by screens and coordinators.
@MainActor
final class AppLifecycle: ObservableObject {
    @Published private(set) var isActive = false

    func setActive(_ active: Bool) {
        guard active != isActive else { return }
        isActive = active
    }
}

/// Keeps the selected relay's presence heartbeat running while the scene is
/// active (including during remote sessions); identity or activity changes
/// restart or cancel it.
@MainActor
private final class PresenceCoordinator {
    private struct Identity: Equatable {
        let relayID: String
        let origin: String
        let controllerID: String
    }

    private weak var appModel: ControllerAppModel?
    nonisolated(unsafe) private var task: Task<Void, Never>?
    private var identity: Identity?
    private var cancellables: Set<AnyCancellable> = []

    init(appModel: ControllerAppModel, lifecycle: AppLifecycle) {
        self.appModel = appModel
        appModel.$profile.combineLatest(lifecycle.$isActive)
            .sink { [weak self] profile, active in
                MainActor.assumeIsolated { self?.update(profile: profile, active: active) }
            }
            .store(in: &cancellables)
    }

    deinit {
        task?.cancel()
    }

    private func update(profile: ControllerProfile?, active: Bool) {
        let next = active ? profile.map { Identity(relayID: $0.relayID, origin: $0.origin, controllerID: $0.controller.id) } : nil
        guard next != identity else { return }
        identity = next
        task?.cancel()
        task = nil
        guard next != nil, let profile else { return }
        task = Task { [weak appModel] in
            await appModel?.maintainPresence(for: profile)
        }
    }
}

/// Presents model-level errors that are not owned by a specific screen.
/// One dialog per source at a time; a newer error that arrives while one is
/// shown is presented after it, and a model error is cleared only if it is
/// still the message the user saw.
@MainActor
private final class AppAlertsCoordinator {
    weak var window: UIWindow? {
        didSet {
            requestErrors.window = window
            localErrors.window = window
            requestErrors.presentIfNeeded()
            localErrors.presentIfNeeded()
        }
    }
    private var cancellables: Set<AnyCancellable> = []
    private let requestErrors: ErrorChannel
    private let localErrors: ErrorChannel

    init(appModel: ControllerAppModel, localDevices: LocalDevicesModel) {
        requestErrors = ErrorChannel(
            title: "Relay error",
            read: { [weak appModel] in appModel?.presentedError },
            clear: { [weak appModel] in appModel?.presentedError = nil }
        )
        localErrors = ErrorChannel(
            title: "Local network",
            read: { [weak localDevices] in localDevices?.errorMessage },
            clear: { [weak localDevices] in localDevices?.errorMessage = nil }
        )
        // `@Published` emits before storing; reading on the next turn sees the settled value.
        appModel.$presentedError
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.requestErrors.presentIfNeeded() } }
            .store(in: &cancellables)
        localDevices.$errorMessage
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.localErrors.presentIfNeeded() } }
            .store(in: &cancellables)
    }
}

@MainActor
private final class ErrorChannel {
    weak var window: UIWindow?
    private let title: String
    private let read: @MainActor () -> String?
    private let clear: @MainActor () -> Void
    /// Message currently on screen (or queued in the dialog queue).
    private var shown: String?

    init(title: String, read: @escaping @MainActor () -> String?, clear: @escaping @MainActor () -> Void) {
        self.title = title
        self.read = read
        self.clear = clear
    }

    func presentIfNeeded() {
        guard shown == nil, let message = read(), let root = window?.rootViewController else { return }
        shown = message
        RCDialog.present(
            title: title,
            message: message,
            icon: .circleAlert,
            tone: .danger,
            actions: [RCDialogAction("OK", style: .primary)],
            from: root,
            onFinish: { [weak self] in self?.didFinish(message) }
        )
    }

    /// Runs once the dialog is gone, whether OK was tapped or the card was torn
    /// down with its presenter, so the channel can never stay blocked.
    private func didFinish(_ message: String) {
        shown = nil
        if read() == message {
            clear()
        } else {
            presentIfNeeded()
        }
    }
}
