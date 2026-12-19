import Combine
import Foundation
import RctlRealtime
import UIKit

/// Session-bound state and actions for the System workspace (Packages, Tweaks,
/// Dylibs). Each tab maintains its own sequence counter, busy flag, and error
/// state so parallel refreshes never overwrite newer data or hide failures.
@MainActor
final class RemoteSystemModel: ObservableObject {
    let services: RemoteDeviceServices
    private let service: any RemoteSystemServicing

    static let maxPackageMetaCacheEntries = 64

    @Published var selectedTab: RemoteSystemTab = .packages { didSet { if selectedTab != oldValue { cachedVisibleRows = nil } } }
    @Published var searchQuery: String = "" { didSet { if searchQuery != oldValue { cachedVisibleRows = nil } } }
    @Published var packageFilter: RemotePackageFilter = .user { didSet { if packageFilter != oldValue { cachedVisibleRows = nil } } }
    @Published var packageSort: RemotePackageSort = .name { didSet { if packageSort != oldValue { cachedVisibleRows = nil } } }
    @Published var tweakFilter: RemoteTweakFilter = .all { didSet { if tweakFilter != oldValue { cachedVisibleRows = nil } } }
    @Published var dylibFilter: RemoteDylibFilter = .all { didSet { if dylibFilter != oldValue { cachedVisibleRows = nil } } }

    @Published private(set) var packages: [DevicePackage]? { didSet { cachedVisibleRows = nil } }
    @Published private(set) var tweaks: [DeviceTweak]? { didSet { cachedVisibleRows = nil } }
    @Published private(set) var dylibList: DeviceDylibList? { didSet { cachedVisibleRows = nil } }

    @Published private(set) var busyTabs: Set<RemoteSystemTab> = []
    @Published private(set) var tabErrors: [RemoteSystemTab: String] = [:]
    @Published private(set) var packageMetaCache: [String: DevicePackageMeta] = [:]
    @Published private(set) var needsRespring = false
    @Published private(set) var isStopped = false
    @Published private(set) var featureContext: RemoteFeatureContext

    private var sequences: [RemoteSystemTab: Int] = [.packages: 0, .tweaks: 0, .dylibs: 0]
    // Only mutated on @MainActor; cancelled on deinit when no other references exist.
    nonisolated(unsafe) private var activeTasks: [UUID: Task<Void, Never>] = [:]
    private var cachedVisibleRows: [RemoteSystemRow]?
    private var metaCacheOrder: [String] = []
    private var featureObserver: AnyCancellable?
    private var backgroundObserver: AnyCancellable?
    private var foregroundObserver: AnyCancellable?

    init(services: RemoteDeviceServices, service: (any RemoteSystemServicing)? = nil) {
        self.services = services
        self.service = service ?? RemoteToolServiceFactory(services: services).system()
        featureContext = services.featureContext

        featureObserver = services.$featureContext.sink { [weak self] next in
            guard let self, next != self.featureContext else { return }
            self.featureContext = next
        }
        backgroundObserver = NotificationCenter.default
            .publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.cancelInFlightWork() }
            }
        foregroundObserver = NotificationCenter.default
            .publisher(for: UIApplication.willEnterForegroundNotification)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.resumeFromBackground() }
            }
        services.onInvalidate { [weak self] in
            self?.stop()
        }
    }

    deinit {
        activeTasks.values.forEach { $0.cancel() }
    }

    var deviceName: String { services.deviceName }

    func availability(of capability: RemoteCapability) -> RemoteFeatureAvailability {
        isStopped ? .unavailable(.notConnected) : services.availability(of: capability)
    }

    func count(for tab: RemoteSystemTab) -> Int? {
        switch tab {
        case .packages: packages?.count
        case .tweaks: tweaks?.count
        case .dylibs: dylibList?.dylibs.count
        }
    }

    func isLoaded(_ tab: RemoteSystemTab) -> Bool {
        count(for: tab) != nil
    }

    func isBusy(_ tab: RemoteSystemTab) -> Bool {
        busyTabs.contains(tab)
    }

    func error(for tab: RemoteSystemTab) -> String? {
        tabErrors[tab]
    }

    var visibleRows: [RemoteSystemRow] {
        if let cachedVisibleRows { return cachedVisibleRows }
        let rows: [RemoteSystemRow]
        switch selectedTab {
        case .packages:
            guard let packages else { return [] }
            rows = RemoteSystemPresentation.filterPackages(
                packages, query: searchQuery, filter: packageFilter, sort: packageSort
            ).map(RemoteSystemRow.package)
        case .tweaks:
            guard let tweaks else { return [] }
            rows = RemoteSystemPresentation.filterTweaks(
                tweaks, query: searchQuery, filter: tweakFilter
            ).map(RemoteSystemRow.tweak)
        case .dylibs:
            guard let dylibs = dylibList?.dylibs else { return [] }
            rows = RemoteSystemPresentation.filterDylibs(
                dylibs, query: searchQuery, filter: dylibFilter
            ).map(RemoteSystemRow.dylib)
        }
        cachedVisibleRows = rows
        return rows
    }

    func package(id: String) -> DevicePackage? {
        packages?.first { $0.id == id }
    }

    func tweak(path: String) -> DeviceTweak? {
        tweaks?.first { $0.path == path }
    }

    // MARK: - Lifecycle

    func cancelInFlightWork() {
        let tasks = activeTasks.values
        activeTasks.removeAll()
        tasks.forEach { $0.cancel() }
        busyTabs.removeAll()
    }

    /// A tab whose first load was cut short by backgrounding shows its
    /// skeleton until it loads, so it loads again on return.
    func resumeFromBackground() {
        guard !isStopped, !isLoaded(selectedTab), error(for: selectedTab) == nil, !isBusy(selectedTab) else { return }
        loadTab(selectedTab)
    }

    func stop() {
        guard !isStopped else { return }
        isStopped = true
        cancelInFlightWork()
    }

    private func track(_ work: @escaping @MainActor () async -> Void) {
        guard !isStopped else { return }
        let id = UUID()
        let task = Task { [weak self] in
            await work()
            self?.activeTasks.removeValue(forKey: id)
        }
        activeTasks[id] = task
    }

    // MARK: - Loading

    func loadTab(_ tab: RemoteSystemTab, force: Bool = false) {
        guard !isStopped else { return }
        if !force && isLoaded(tab) { return }
        track { [weak self] in
            await self?.loadTabAsync(tab, force: force)
        }
    }

    func refreshCurrentTab() async {
        await loadTabAsync(selectedTab, force: true)
    }

    func loadTabAsync(_ tab: RemoteSystemTab, force: Bool = false) async {
        guard !isStopped else { return }
        if !force && isLoaded(tab) { return }
        let seq = (sequences[tab] ?? 0) + 1
        sequences[tab] = seq
        busyTabs.insert(tab)

        do {
            switch tab {
            case .packages:
                let loaded = try await service.packages()
                guard !Task.isCancelled, !isStopped, sequences[tab] == seq else { return }
                packages = loaded
            case .tweaks:
                let loaded = try await service.tweaks()
                guard !Task.isCancelled, !isStopped, sequences[tab] == seq else { return }
                tweaks = loaded
            case .dylibs:
                let loaded = try await service.dylibs()
                guard !Task.isCancelled, !isStopped, sequences[tab] == seq else { return }
                dylibList = loaded
            }
            tabErrors[tab] = nil
            busyTabs.remove(tab)
        } catch is CancellationError {
            if sequences[tab] == seq { busyTabs.remove(tab) }
        } catch {
            guard !Task.isCancelled, !isStopped, sequences[tab] == seq else { return }
            tabErrors[tab] = error.localizedDescription
            busyTabs.remove(tab)
        }
    }

    func loadPackageMeta(id: String) async -> DevicePackageMeta? {
        if let cached = packageMetaCache[id] { return cached }
        guard !isStopped else { return nil }
        do {
            let meta = try await service.packageMeta(id: id)
            guard !Task.isCancelled, !isStopped else { return nil }
            if packageMetaCache[id] == nil {
                if metaCacheOrder.count >= Self.maxPackageMetaCacheEntries {
                    let evicted = metaCacheOrder.removeFirst()
                    packageMetaCache.removeValue(forKey: evicted)
                }
                metaCacheOrder.append(id)
            }
            packageMetaCache[id] = meta
            return meta
        } catch {
            return nil
        }
    }

    func loadPackageFiles(id: String) async throws -> [String] {
        try await service.packageFiles(id: id)
    }

    func lookupOwner(path: String) async throws -> String? {
        try await service.packageOwner(path: path)
    }

    // MARK: - Destructive mutations (called only after RCDialog confirmation)

    @discardableResult
    /// Toggles a tweak and re-reads the list. Throws `tweakNotChanged` when
    /// the device answers without changing it; the list is re-read first.
    func toggleTweak(_ tweak: DeviceTweak) async throws -> DeviceTweakToggleResult {
        let nextEnabled = !tweak.enabled
        let result = try await service.toggleTweak(path: tweak.path, enabled: nextEnabled)
        await loadTabAsync(.tweaks, force: true)
        guard result.ok else { throw RemoteSystemError.tweakNotChanged(tweak.name) }
        needsRespring = true
        return result
    }

    /// The listed state of `tweak`, enabled or not (the path gains or loses
    /// `.disabled` when it is toggled).
    func currentTweak(for tweak: DeviceTweak) -> DeviceTweak? {
        let base = tweak.path.hasSuffix(".disabled") ? String(tweak.path.dropLast(".disabled".count)) : tweak.path
        return self.tweak(path: base) ?? self.tweak(path: base + ".disabled")
    }

    @discardableResult
    func removePackage(id: String) async throws -> DevicePackageRemoveResult {
        let result = try await service.removePackage(id: id)
        await loadTabAsync(.packages, force: true)
        if tweaks != nil {
            await loadTabAsync(.tweaks, force: true)
        }
        if result.ok {
            needsRespring = true
        }
        return result
    }

    func dismissRespringPrompt() {
        needsRespring = false
    }

    func respring() async throws {
        try await service.respring()
        needsRespring = false
    }
}
