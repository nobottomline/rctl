import dnssd
import Foundation
import Network

public enum LocalBrowserState: Equatable, Sendable {
    case stopped, searching, permissionDenied, unavailable
}

public struct DiscoveredLocalDevice: Identifiable, Equatable, Sendable {
    public let id: LocalServiceIdentity
    public let interfaces: [UInt32]
    public var endpoint: ResolvedLocalDevice?
    public var error: LocalDiscoveryError?
    public var isPresent = true
    public var canResolve: Bool {
        switch error {
        case .malformedRecord, .unsupportedVersion, .unsupportedNetwork: false
        case nil, .unavailable, .timedOut, .busy: true
        }
    }
}

/// Thread-safe handle box so `LocalDeviceBrowser.deinit` always stops active
/// Bonjour browsing and tasks cleanly without needing iOS 18+ `isolated deinit`.
private final class BrowserCleanupBox: @unchecked Sendable {
    private let lock = NSLock()
    private var browser: NWBrowser?
    private var debounce: Task<Void, Never>?
    private var emptyDeadline: Task<Void, Never>?
    private var maintenance: Task<Void, Never>?
    private var tasks: [LocalServiceIdentity: Task<Void, Never>] = [:]

    func setBrowser(_ browser: NWBrowser?) {
        lock.lock(); self.browser = browser; lock.unlock()
    }

    func setDebounce(_ task: Task<Void, Never>?) {
        lock.lock(); let old = debounce; debounce = task; lock.unlock()
        old?.cancel()
    }

    func setEmptyDeadline(_ task: Task<Void, Never>?) {
        lock.lock(); let old = emptyDeadline; emptyDeadline = task; lock.unlock()
        old?.cancel()
    }

    func setMaintenance(_ task: Task<Void, Never>?) {
        lock.lock(); let old = maintenance; maintenance = task; lock.unlock()
        old?.cancel()
    }

    func setTask(_ task: Task<Void, Never>, for id: LocalServiceIdentity) {
        lock.lock(); let old = tasks.updateValue(task, forKey: id); lock.unlock()
        old?.cancel()
    }

    func removeTask(for id: LocalServiceIdentity) {
        lock.lock(); tasks.removeValue(forKey: id); lock.unlock()
    }

    func cancelTask(for id: LocalServiceIdentity) {
        lock.lock(); let old = tasks.removeValue(forKey: id); lock.unlock()
        old?.cancel()
    }

    func cancelTasks() {
        lock.lock()
        let active = tasks
        tasks.removeAll()
        lock.unlock()
        for task in active.values { task.cancel() }
    }

    func cancelAll() {
        lock.lock()
        let activeBrowser = browser; browser = nil
        let d = debounce; debounce = nil
        let e = emptyDeadline; emptyDeadline = nil
        let m = maintenance; maintenance = nil
        let activeTasks = tasks; tasks.removeAll()
        lock.unlock()
        activeBrowser?.cancel()
        d?.cancel()
        e?.cancel()
        m?.cancel()
        for task in activeTasks.values { task.cancel() }
    }
}

/// Foreground-only discovery. The owner controls permission opt-in and lifecycle.
@MainActor
public final class LocalDeviceBrowser {
    public private(set) var state: LocalBrowserState = .stopped
    public private(set) var devices: [DiscoveredLocalDevice] = []
    public private(set) var searchSettled = false
    public var onChange: (@MainActor () -> Void)?
    private let resolver = LocalDeviceResolver()
    private let cleanup = BrowserCleanupBox()
    private var browser: NWBrowser?
    private var generation: UInt64 = 0
    private var sources: [LocalServiceIdentity: NWBrowser.Result] = [:]
    private var tasks: [LocalServiceIdentity: Task<Void, Never>] = [:]
    private var catalog = LocalDiscoveryCatalog()
    private var resolutionPaused = false

    public init() {}

    deinit {
        cleanup.cancelAll()
    }

    public func start() {
        guard browser == nil else { return }
        generation &+= 1
        let attempt = generation
        state = .searching
        searchSettled = false
        cleanup.setEmptyDeadline(Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 6_000_000_000) } catch { return }
            guard let self, generation == attempt else { return }
            searchSettled = true
            onChange?()
        })
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = false
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_rctl._tcp", domain: "local."), using: parameters)
        self.browser = browser
        cleanup.setBrowser(browser)
        cleanup.setMaintenance(Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
                guard let self, self.generation == attempt else { return }
                let now = ProcessInfo.processInfo.systemUptime
                if self.catalog.expire(now: now) {
                    self.publish()
                }
                if self.state == .searching, !self.resolutionPaused, self.catalog.hasReady(now: now) {
                    self.schedule()
                }
            }
        })
        browser.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self, self.generation == attempt else { return }
                switch state {
                case .ready:
                    guard self.state != .searching else { return }
                    self.state = .searching
                    self.onChange?()
                case .waiting(let error):
                    if case .dns(let code) = error, code == kDNSServiceErr_PolicyDenied {
                        self.stop(finalState: .permissionDenied)
                    } else {
                        // NWBrowser can recover from a transient path outage.
                        self.cleanup.setDebounce(nil)
                        let stateChanged = self.state != .unavailable
                        self.state = .unavailable
                        let devicesChanged = self.update([])
                        if stateChanged && !devicesChanged {
                            self.onChange?()
                        }
                    }
                case .failed(let error):
                    if case .dns(let code) = error, code == kDNSServiceErr_PolicyDenied {
                        self.stop(finalState: .permissionDenied)
                    } else {
                        self.stop(finalState: .unavailable)
                    }
                default: break
                }
            }
        }
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            MainActor.assumeIsolated {
                guard let self, self.generation == attempt else { return }
                // Do not copy or sort an attacker-controlled, unbounded result set.
                let bounded = Array(results.prefix(64))
                self.cleanup.setDebounce(Task { [weak self] in
                    do { try await Task.sleep(nanoseconds: 200_000_000) } catch { return }
                    guard let self, self.generation == attempt else { return }
                    _ = self.update(bounded)
                })
            }
        }
        browser.start(queue: .main)
        onChange?()
    }

    public func stop() {
        stop(finalState: .stopped)
    }

    private func stop(finalState: LocalBrowserState) {
        generation &+= 1
        browser = nil
        cleanup.cancelAll()
        tasks.removeAll()
        resolver.cancelAll()
        sources.removeAll()
        devices.removeAll()
        catalog = LocalDiscoveryCatalog()
        resolutionPaused = false
        state = finalState
        searchSettled = false
        onChange?()
    }

    /// Keep the browse subscription alive during a user-initiated resolve.
    /// Cancelling NWBrowser here would discard its list and create a selection race.
    public func setResolutionPaused(_ paused: Bool) {
        resolutionPaused = paused
        if paused {
            cleanup.cancelTasks()
            tasks.removeAll()
            resolver.cancelAll()
        } else if browser != nil, state == .searching { schedule() }
    }

    @discardableResult
    private func publish() -> Bool {
        let updated = catalog.devices
        guard updated != devices else { return false }
        devices = updated
        onChange?()
        return true
    }

    @discardableResult
    private func update(_ results: [NWBrowser.Result]) -> Bool {
        var latest: [LocalServiceIdentity: NWBrowser.Result] = [:]
        latest.reserveCapacity(results.count)
        for result in results {
            guard case let .service(name, type, domain, _) = result.endpoint,
                  let id = try? LocalServiceIdentity(name: name, type: type, domain: domain) else { continue }
            latest[id] = result
        }
        for (id, task) in tasks where latest[id] != sources[id] {
            task.cancel()
            tasks[id] = nil
            cleanup.cancelTask(for: id)
        }
        var changed = Set<LocalServiceIdentity>()
        var interfaces: [LocalServiceIdentity: [UInt32]] = [:]
        interfaces.reserveCapacity(latest.count)
        for (id, result) in latest {
            if sources[id] != result {
                changed.insert(id)
            }
            interfaces[id] = Array(result.interfaces.prefix(8)).sorted {
                if ($0.type == .wifi) != ($1.type == .wifi) { return $0.type == .wifi }
                return $0.index < $1.index
            }.map { UInt32($0.index) }
        }
        catalog.update(interfaces, changed: changed, now: ProcessInfo.processInfo.systemUptime)
        sources = latest
        let didPublish = publish()
        schedule()
        return didPublish
    }

    private func schedule() {
        guard !resolutionPaused, state == .searching, tasks.count < 4 else { return }
        for entry in catalog.ready(now: ProcessInfo.processInfo.systemUptime) where tasks[entry.device.id] == nil {
            let device = entry.device
            guard tasks.count < 4 else { break }
            let attempt = generation
            let source = sources[device.id]
            let task = Task { [weak self, resolver] in
                let endpoint: ResolvedLocalDevice?
                let failure: LocalDiscoveryError?
                do {
                    endpoint = try await resolver.resolve(device.id, interfaceIndices: device.interfaces)
                    failure = nil
                } catch is CancellationError { return }
                catch let value as LocalDiscoveryError { endpoint = nil; failure = value }
                catch { endpoint = nil; failure = .unavailable }
                guard let self, !Task.isCancelled, generation == attempt, sources[device.id] == source,
                      catalog.entries[device.id]?.revision == entry.revision else { return }
                tasks[device.id] = nil
                cleanup.removeTask(for: device.id)
                if let endpoint {
                    catalog.complete(device.id, revision: entry.revision, result: .success(endpoint), now: ProcessInfo.processInfo.systemUptime)
                } else {
                    catalog.complete(device.id, revision: entry.revision, result: .failure(failure ?? .unavailable), now: ProcessInfo.processInfo.systemUptime)
                }
                publish()
                schedule()
            }
            tasks[device.id] = task
            cleanup.setTask(task, for: device.id)
        }
    }
}
