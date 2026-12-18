import Combine
import Foundation
import RctlClient

/// The relay this phone may administer right now.
struct RelayAdminContext: Equatable, Sendable {
    let relayID: String
    let origin: String
    let controllerID: String
    /// Display values; changing them is not a different relay.
    var controllerName: String
    var host: String

    init(relayID: String, origin: String, controllerID: String, controllerName: String) {
        self.relayID = relayID
        self.origin = origin
        self.controllerID = controllerID
        self.controllerName = controllerName
        host = URLComponents(string: origin)?.host ?? origin
    }

    init(profile: ControllerProfile) {
        self.init(relayID: profile.relayID, origin: profile.origin,
                  controllerID: profile.controller.id, controllerName: profile.controller.name)
    }

    func hasSameIdentity(as other: RelayAdminContext?) -> Bool {
        guard let other else { return false }
        return relayID == other.relayID && origin == other.origin && controllerID == other.controllerID
    }
}

/// The relay an administration action was confirmed for.
/// `RelayAdminModel.run(on:)` binds it for the action's task; the stores and
/// the live service refuse to send that action to any other relay, so a relay
/// switch while a confirmation or the system prompt is up cancels it.
enum RelayAdminActionScope {
    static let confirmedRelay = TaskLocal<RelayAdminContext?>(wrappedValue: nil)
}

/// Relay administration state for the selected relay, owned by
/// `AppEnvironment`. One store per area; screens observe the stores they
/// show and hold polling tokens while visible.
///
/// Bound to a context stream: a different relay identity, or losing
/// administration (relay feature gone, `relay.admin` removed, profile
/// deleted), resets every store and cancels its work. Polling runs only while
/// administration is available and the scene is active.
@MainActor
final class RelayAdminModel: ObservableObject {
    @Published private(set) var context: RelayAdminContext?

    let service: RelayAdminService
    let overview: RelayAdminOverviewStore
    let devices: RelayAdminDevicesStore
    let enrollment: RelayAdminEnrollmentStore
    let controllers: RelayAdminControllersStore
    let guests: RelayAdminGuestAccessStore
    let sessions: RelayAdminSessionsStore
    let activity: RelayAdminActivityStore
    let updates: RelayAdminUpdatesStore

    private var isSceneActive = false
    private var cancellables: Set<AnyCancellable> = []
    nonisolated(unsafe) private var delayedRefreshes: [RelayAdminSection: Task<Void, Never>] = [:]
    /// Per-item stores (device details) created by screens; reset with the rest.
    private var itemStores: [WeakItemStore] = []

    deinit {
        for task in delayedRefreshes.values {
            task.cancel()
        }
    }

    init(service: RelayAdminService,
         context: AnyPublisher<RelayAdminContext?, Never>,
         sceneActive: AnyPublisher<Bool, Never>) {
        self.service = service
        overview = RelayAdminOverviewStore(service: service)
        devices = RelayAdminDevicesStore(service: service)
        enrollment = RelayAdminEnrollmentStore(service: service)
        controllers = RelayAdminControllersStore(service: service)
        guests = RelayAdminGuestAccessStore(service: service)
        sessions = RelayAdminSessionsStore(service: service)
        activity = RelayAdminActivityStore(service: service)
        updates = RelayAdminUpdatesStore(service: service)
        for store in allStores { store.attach(to: self) }

        context
            .removeDuplicates()
            .sink { [weak self] next in MainActor.assumeIsolated { self?.apply(next) } }
            .store(in: &cancellables)
        sceneActive
            .removeDuplicates()
            .sink { [weak self] active in
                MainActor.assumeIsolated {
                    self?.isSceneActive = active
                    self?.updatePollingAllowance()
                }
            }
            .store(in: &cancellables)
    }

    var isAvailable: Bool { context != nil }

    private var allStores: [any RelayAdminAreaStore] {
        [overview, devices, enrollment, controllers, guests, sessions, activity, updates]
    }

    func store(for section: RelayAdminSection) -> any RelayAdminStoring {
        switch section {
        case .overview: overview
        case .devices: devices
        case .enrollment: enrollment
        case .controllers: controllers
        case .guests: guests
        case .sessions: sessions
        case .activity: activity
        case .updates: updates
        }
    }

    /// Reloads `sections` that have been loaded before (or are being shown).
    /// Areas nobody looked at stay untouched instead of costing requests.
    func refresh(_ sections: Set<RelayAdminSection>, after delay: TimeInterval = 0) {
        guard isAvailable else { return }
        for section in sections {
            let store = store(for: section)
            guard store.hasLoaded || store.isPolling else { continue }
            delayedRefreshes[section]?.cancel()
            delayedRefreshes[section] = Task { @MainActor [weak self] in
                if delay > 0 {
                    do { try await Task.sleep(seconds: delay) } catch { return }
                }
                // A superseded or reset refresh must neither clear the entry
                // of the one that replaced it nor load for another relay.
                guard !Task.isCancelled, let self, self.isAvailable else { return }
                self.delayedRefreshes[section] = nil
                await store.refresh()
            }
        }
    }

    /// Reloads every area a screen has used, e.g. after pull to refresh on the hub.
    func refreshLoaded() async {
        // Loads overlap with structured concurrency so parent cancellation propagates cleanly.
        let loadedStores: [any RelayAdminStoring] = allStores.filter(\.hasLoaded)
        await withTaskGroup(of: Void.self) { group in
            for store in loadedStores {
                group.addTask {
                    await store.refresh()
                }
            }
        }
    }

    // MARK: Item stores

    func register(_ store: any RelayAdminStoring) {
        itemStores.removeAll { $0.store == nil }
        itemStores.append(WeakItemStore(store: store))
        store.setPollingAllowed(isAvailable && isSceneActive)
    }

    // MARK: Context

    private func apply(_ next: RelayAdminContext?) {
        let previous = context
        if !(next?.hasSameIdentity(as: previous) ?? false) {
            // Another relay, or no administration: nothing from before may
            // survive. Polling stops before the reset, so the reset does not
            // start a poll for the old relay only to cancel it again.
            for task in delayedRefreshes.values { task.cancel() }
            delayedRefreshes = [:]
            setPollingAllowance(false)
            for store in allStores { store.reset() }
            for item in itemStores { item.store?.reset() }
        }
        if next != previous { context = next }
        updatePollingAllowance()
    }

    private func updatePollingAllowance() {
        setPollingAllowance(isAvailable && isSceneActive)
    }

    private func setPollingAllowance(_ allowed: Bool) {
        for store in allStores { store.setPollingAllowed(allowed) }
        for item in itemStores { item.store?.setPollingAllowed(allowed) }
    }

    private struct WeakItemStore {
        weak var object: AnyObject?
        init(store: any RelayAdminStoring) { object = store }
        var store: (any RelayAdminStoring)? { object as? any RelayAdminStoring }
    }
}

/// A per-area store the model coordinates.
@MainActor
protocol RelayAdminAreaStore: RelayAdminStoring {
    func attach(to model: RelayAdminModel)
}

extension RelayAdminStore: RelayAdminAreaStore {
    func attach(to model: RelayAdminModel) {
        coordinator = model
    }
}

extension RelayAdminModel {
    /// Runs a confirmed action for `relay`, the relay the user was looking at
    /// when the confirmation or device-owner prompt began (capture `context`
    /// before either). If another relay is selected by now nothing is sent and
    /// the call ends silently; otherwise the stores and the live service
    /// refuse to send it anywhere else while it runs.
    func run<Output: Sendable>(on relay: RelayAdminContext, _ operation: () async throws -> Output) async throws -> Output {
        guard relay.hasSameIdentity(as: context) else { throw RelayAdminFailure.relayChanged }
        return try await RelayAdminActionScope.confirmedRelay.withValue(relay) { try await operation() }
    }
}
