import Combine
import Foundation

/// Areas of relay administration. Each has one store and one screen.
enum RelayAdminSection: String, CaseIterable, Hashable, Sendable {
    case overview, devices, enrollment, controllers, guests, sessions, activity, updates
}

/// A loaded value and when it arrived.
struct RelayAdminSnapshot<Value> {
    let value: Value
    let loadedAt: Date
}

extension RelayAdminSnapshot: Equatable where Value: Equatable {}
extension RelayAdminSnapshot: Sendable where Value: Sendable {}

/// One remote resource. Loading and failure keep the last value so screens
/// show stale data with a notice instead of blanking.
enum RelayAdminResource<Value> {
    case idle
    case loading(previous: RelayAdminSnapshot<Value>?)
    case loaded(Value, at: Date)
    case failed(RelayAdminFailure, previous: RelayAdminSnapshot<Value>?)

    var snapshot: RelayAdminSnapshot<Value>? {
        switch self {
        case .idle: nil
        case let .loading(previous), let .failed(_, previous): previous
        case let .loaded(value, at): RelayAdminSnapshot(value: value, loadedAt: at)
        }
    }

    var value: Value? { snapshot?.value }
    var loadedAt: Date? { snapshot?.loadedAt }
    var hasValue: Bool { snapshot != nil }

    var isLoading: Bool {
        if case .loading = self { return true }
        return false
    }

    /// The last load failed. With a value, that value is stale.
    var failure: RelayAdminFailure? {
        if case let .failed(failure, _) = self { return failure }
        return nil
    }
}

extension RelayAdminResource: Equatable where Value: Equatable {}
extension RelayAdminResource: Sendable where Value: Sendable {}

/// Keeps a store polling while a screen showing it is visible. Screens end
/// it when they disappear; dropping it also ends it.
@MainActor
final class RelayAdminPollingToken {
    private var release: (@MainActor () -> Void)?
    private nonisolated let releaseLater: @Sendable () -> Void

    init(release: @escaping @MainActor () -> Void, releaseLater: @escaping @Sendable () -> Void) {
        self.release = release
        self.releaseLater = releaseLater
    }

    func end() {
        release?()
        release = nil
    }

    deinit {
        // Ending is idempotent, so a token already ended costs one no-op hop.
        releaseLater()
    }
}

/// What every store exposes to the coordinator and to screens, independent
/// of its value type.
@MainActor
protocol RelayAdminStoring: ObservableObject, Sendable where ObjectWillChangePublisher == ObservableObjectPublisher {
    var section: RelayAdminSection { get }
    /// Loaded at least once since the last reset (data on screen or stale).
    var hasLoaded: Bool { get }
    var loadedAt: Date? { get }
    var isPolling: Bool { get }
    func refresh() async
    func refreshIfStale(maxAge: TimeInterval) async
    func beginPolling() -> RelayAdminPollingToken
    func reset()
    func setPollingAllowed(_ allowed: Bool)
}

/// Shared machinery of the per-area stores: one resource with stale-value
/// retention, coalesced loads where a newer load supersedes an older one,
/// visibility-scoped polling, a mutation runner that refreshes affected
/// areas, and a reset that drops everything when the relay identity changes.
///
/// Subclasses override `load(using:)` (and `pollingInterval` when it is not
/// constant) and add typed mutations built on `mutate(_:refreshing:_:)`.
@MainActor
class RelayAdminStore<Value: Sendable>: ObservableObject, RelayAdminStoring {
    @Published private(set) var state: RelayAdminResource<Value> = .idle
    /// Keys of running mutations, e.g. `approve:dev-1`. Screens disable and
    /// show progress on the matching control; a second run of a key is refused.
    @Published private(set) var pendingMutations: Set<String> = []

    let section: RelayAdminSection
    let service: RelayAdminService
    weak var coordinator: RelayAdminModel?

    /// Bumped by `reset()`; work that started before it is discarded.
    private(set) var generation: UInt64 = 0
    private var loadSequence: UInt64 = 0
    private var inFlight: InFlightLoad?
    private var pollingTokens: Set<UUID> = []
    private var pollingAllowed = false
    nonisolated(unsafe) private var pollTask: Task<Void, Never>?

    init(section: RelayAdminSection, service: RelayAdminService) {
        self.section = section
        self.service = service
    }

    deinit {
        pollTask?.cancel()
    }

    // MARK: Subclass hooks

    /// Fetches the resource. Runs on the main actor; the service suspends for I/O.
    func load(using service: RelayAdminService) async throws -> Value {
        fatalError("Subclasses provide load(using:)")
    }

    /// Seconds between polls while visible.
    var pollingInterval: TimeInterval { 10 }

    /// Combines a fresh load with the current value (the activity feed keeps
    /// older pages). Default: the fresh value replaces it.
    func merge(_ fresh: Value, into current: Value?) -> Value { fresh }

    /// Lets a subclass change the value in place after a mutation it knows the
    /// result of (for example the next audit page), without a reload. Only
    /// the value changes: a failed last refresh keeps its notice, and a
    /// running one keeps running.
    func replaceValue(_ value: Value) {
        let snapshot = RelayAdminSnapshot(value: value, loadedAt: state.loadedAt ?? Date())
        switch state {
        case let .failed(failure, _): state = .failed(failure, previous: snapshot)
        case .loading: state = .loading(previous: snapshot)
        case .idle, .loaded: state = .loaded(value, at: snapshot.loadedAt)
        }
    }

    // MARK: Reading

    var value: Value? { state.value }
    var hasLoaded: Bool { state.hasValue }
    var loadedAt: Date? { state.loadedAt }
    var isPolling: Bool { pollTask != nil }

    /// Loads now, superseding a load in flight. Shows `.loading` with the
    /// previous value kept.
    func refresh() async {
        await performLoad(coalesce: false, silent: false, background: false)
    }

    /// Loads only when there is no value or it is older than `maxAge`.
    func refreshIfStale(maxAge: TimeInterval) async {
        if let loadedAt = state.loadedAt, Date().timeIntervalSince(loadedAt) < maxAge, state.failure == nil { return }
        await performLoad(coalesce: true, silent: state.hasValue, background: false)
    }

    /// One load in flight.
    private struct InFlightLoad {
        let sequence: UInt64
        let task: Task<Void, Never>
        /// Started by polling and awaited by no other caller, so it ends
        /// when polling stops.
        var isBackground: Bool
        /// The failure on screen before the load began; a load that ends
        /// silently puts it back.
        let failureBefore: RelayAdminFailure?
    }

    private func performLoad(coalesce: Bool, silent: Bool, background: Bool) async {
        // A poll's load cancelled with its polling ends without a value;
        // joining it would leave this caller with nothing.
        if coalesce, let inFlight, !inFlight.task.isCancelled {
            // A caller that waits for a poll's load makes it foreground work.
            if !background { self.inFlight?.isBackground = false }
            await inFlight.task.value
            return
        }
        // A superseded load already showed `.loading`; keep the failure it replaced.
        let failureBefore = state.isLoading ? inFlight?.failureBefore : state.failure
        inFlight?.task.cancel()
        loadSequence &+= 1
        let sequence = loadSequence
        let generation = generation
        let previous = state.snapshot
        if !silent || previous == nil { state = .loading(previous: previous) }
        let task = Task { @MainActor [service] in
            let outcome: Result<Value, Error>
            do { outcome = .success(try await self.load(using: service)) } catch { outcome = .failure(error) }
            guard self.generation == generation, self.loadSequence == sequence else { return }
            // A cancelled load (polling stopped) changes nothing it shows, even
            // when its answer arrived anyway.
            let failure: RelayAdminFailure?
            switch outcome {
            case let .success(value) where !Task.isCancelled:
                self.state = .loaded(self.merge(value, into: self.state.value), at: Date())
                return
            case .success:
                failure = nil
            case let .failure(error):
                failure = Task.isCancelled ? nil : RelayAdminFailure(error)
            }
            if let failure, !failure.isSilent {
                self.state = .failed(failure, previous: self.state.snapshot)
            } else if self.state.isLoading {
                // Nothing new arrived: show exactly what was there before,
                // the failure notice included.
                let snapshot = self.state.snapshot
                self.state = failureBefore.map { .failed($0, previous: snapshot) }
                    ?? snapshot.map { .loaded($0.value, at: $0.loadedAt) } ?? .idle
            }
        }
        inFlight = InFlightLoad(sequence: sequence, task: task, isBackground: background, failureBefore: failureBefore)
        await task.value
        if inFlight?.sequence == sequence { inFlight = nil }
    }

    // MARK: Polling

    func beginPolling() -> RelayAdminPollingToken {
        let id = UUID()
        pollingTokens.insert(id)
        updatePolling()
        return RelayAdminPollingToken(
            release: { [weak self] in self?.endPolling(id) },
            releaseLater: { [weak self] in
                let store = self
                Task { @MainActor in store?.endPolling(id) }
            }
        )
    }

    private func endPolling(_ id: UUID) {
        guard pollingTokens.remove(id) != nil else { return }
        updatePolling()
    }

    func setPollingAllowed(_ allowed: Bool) {
        guard allowed != pollingAllowed else { return }
        pollingAllowed = allowed
        updatePolling()
    }

    /// Re-evaluates the cadence after it changed (e.g. an update started).
    func pollingIntervalDidChange() {
        guard pollTask != nil else { return }
        pollTask?.cancel()
        pollTask = nil
        updatePolling()
    }

    private func updatePolling() {
        let shouldPoll = pollingAllowed && !pollingTokens.isEmpty
        if shouldPoll, pollTask == nil {
            pollTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    guard let delay = self?.nextPollDelay() else { return }
                    if delay > 0 {
                        do { try await Task.sleep(seconds: delay) } catch { return }
                    }
                    guard !Task.isCancelled, let fresh = await self?.poll() else { return }
                    // Without fresh data (any failure, a silent one included)
                    // the delay above is zero again: wait a full interval
                    // instead of spinning on the main actor.
                    if !fresh {
                        guard let interval = self?.pollingInterval else { return }
                        do { try await Task.sleep(seconds: interval) } catch { return }
                    }
                }
            }
        } else if !shouldPoll {
            pollTask?.cancel()
            pollTask = nil
            // An inactive store does no work: a poll's load that no screen
            // waits for stops with polling instead of landing later.
            if let inFlight, inFlight.isBackground { inFlight.task.cancel() }
        }
    }

    /// One poll. True when it stored a newer value.
    private func poll() async -> Bool {
        let before = state.loadedAt
        await performLoad(coalesce: true, silent: state.hasValue, background: true)
        guard let after = state.loadedAt else { return false }
        return before.map { after > $0 } ?? true
    }

    /// Zero when the value is missing or older than one interval, so a screen
    /// that appears shows fresh data without waiting a whole interval.
    private func nextPollDelay() -> TimeInterval {
        guard let loadedAt = state.loadedAt, state.failure == nil else { return 0 }
        return max(0, pollingInterval - Date().timeIntervalSince(loadedAt))
    }

    // MARK: Mutations

    /// Runs one mutation. A second run with the same key while the first is
    /// pending is refused (`RelayAdminFailure.alreadyRunning`, silent). On
    /// success this area and `areas` reload; errors become `RelayAdminFailure`.
    func mutate<Output: Sendable>(
        _ key: String,
        refreshing areas: Set<RelayAdminSection> = [.activity],
        refreshDelay: TimeInterval = 0,
        _ operation: @MainActor (RelayAdminService) async throws -> Output
    ) async throws -> Output {
        guard !pendingMutations.contains(key) else { throw RelayAdminFailure.alreadyRunning }
        // A confirmed action carries its relay; after a switch it is dropped
        // here, before any request, whichever service backs the store.
        if let confirmed = RelayAdminActionScope.confirmedRelay.get(), !confirmed.hasSameIdentity(as: coordinator?.context) {
            throw RelayAdminFailure.relayChanged
        }
        let generation = generation
        pendingMutations.insert(key)
        defer { if self.generation == generation { pendingMutations.remove(key) } }
        do {
            let result = try await operation(service)
            guard self.generation == generation else { throw CancellationError() }
            coordinator?.refresh(areas.union([section]), after: refreshDelay)
            return result
        } catch {
            throw RelayAdminFailure(error)
        }
    }

    func isPending(_ key: String) -> Bool { pendingMutations.contains(key) }

    // MARK: Reset

    /// Drops the value, pending work and mutation state. Polling tokens stay:
    /// visible screens resume polling the next relay when allowed.
    func reset() {
        generation &+= 1
        inFlight?.task.cancel()
        inFlight = nil
        if case .idle = state {} else { state = .idle }
        if !pendingMutations.isEmpty { pendingMutations = [] }
        didReset()
        if pollTask != nil {
            pollTask?.cancel()
            pollTask = nil
            updatePolling()
        }
    }

    /// Subclass hook for extra state (paging flags) cleared by `reset()`.
    func didReset() {}
}

/// A store for one resource described by a closure, for per-item screens
/// such as device details.
@MainActor
final class RelayAdminResourceStore<Value: Sendable>: RelayAdminStore<Value> {
    private let fetch: @MainActor (RelayAdminService) async throws -> Value
    private let interval: TimeInterval

    init(section: RelayAdminSection, service: RelayAdminService, pollingInterval: TimeInterval = 10,
         fetch: @escaping @MainActor (RelayAdminService) async throws -> Value) {
        self.fetch = fetch
        interval = pollingInterval
        super.init(section: section, service: service)
    }

    override func load(using service: RelayAdminService) async throws -> Value {
        try await fetch(service)
    }

    override var pollingInterval: TimeInterval { interval }
}
