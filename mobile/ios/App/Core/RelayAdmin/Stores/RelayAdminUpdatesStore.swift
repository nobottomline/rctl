import Foundation
import RctlClient

/// The relay server's own updates, managed by the setup wizard's supervisor.
/// The relay may restart during an install; polling keeps going and failures
/// keep the last status, so the screen rides out the restart.
@MainActor
final class RelayAdminUpdatesStore: RelayAdminStore<RelayAdminHostUpdates> {
    private(set) var lastBusy = false

    init(service: RelayAdminService) {
        super.init(section: .updates, service: service)
    }

    override func load(using service: RelayAdminService) async throws -> RelayAdminHostUpdates {
        try await service.hostUpdates()
    }

    /// 5 s while a check/install runs or the relay is restarting, 30 s otherwise.
    override var pollingInterval: TimeInterval { (isBusy || isReconnecting) ? 5 : 30 }

    /// A job is running or a request is pending: controls that start another stay disabled.
    var isBusy: Bool {
        !pendingMutations.isEmpty || value?.phase.isBusy == true
    }

    /// The latest poll failed for a managed relay (e.g. while restarting during install).
    var isReconnecting: Bool {
        state.failure != nil && !isNotManaged
    }

    /// Supervisor not installed (`host_updates_not_managed`): the screen explains instead of retrying.
    var isNotManaged: Bool {
        state.failure?.code == "host_updates_not_managed"
    }

    override func merge(_ fresh: RelayAdminHostUpdates, into current: RelayAdminHostUpdates?) -> RelayAdminHostUpdates {
        let busy = fresh.phase.isBusy
        if busy != lastBusy {
            lastBusy = busy
            // Faster polling while busy; schedule after this load is stored.
            Task { @MainActor [weak self] in self?.pollingIntervalDidChange() }
        }
        return fresh
    }

    func check() async throws -> RelayAdminHostUpdates {
        let result = try await mutate("check", refreshing: [.activity]) { try await $0.checkHostUpdates() }
        replaceValue(result)
        // This restart already follows the result; the next merge must not repeat it.
        lastBusy = result.phase.isBusy
        pollingIntervalDidChange()
        return result
    }

    func install(version: String) async throws -> RelayAdminHostUpdates {
        let result = try await mutate("install", refreshing: [.activity, .overview]) { try await $0.installHostUpdate(version: version) }
        replaceValue(result)
        lastBusy = result.phase.isBusy
        pollingIntervalDidChange()
        return result
    }

    func setPolicy(automatic: Bool, hourUTC: Int) async throws -> RelayAdminHostUpdates {
        let policy = RelayAdminHostUpdates.Policy(automatic: automatic, hourUTC: min(23, max(0, hourUTC)))
        let result = try await mutate("policy", refreshing: [.activity]) { try await $0.setHostUpdatePolicy(policy) }
        replaceValue(result)
        return result
    }

    override func didReset() {
        lastBusy = false
    }
}
