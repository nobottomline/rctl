import Combine
import Foundation
import RctlRealtime

struct LocalDeviceProfile: Codable, Equatable, Identifiable, Hashable {
    let id: UUID
    let name: String
    let address: LocalDeviceAddress
}

/// Best-effort LAN reachability shown on the Devices screen. It never gates a
/// connection attempt; opening a device always performs its own preflight.
enum LocalDeviceReachability: Equatable, Sendable {
    case unknown
    case checking
    case reachable(daemonVersion: String?)
    case unreachable
}

@MainActor
final class LocalDevicesModel: ObservableObject {
    @Published private(set) var devices: [LocalDeviceProfile] = []
    @Published private(set) var reachability: [UUID: LocalDeviceReachability] = [:]
    @Published var errorMessage: String?
    @Published private(set) var nearby: [DiscoveredLocalDevice] = []
    @Published private(set) var discoveryState: LocalBrowserState = .stopped
    @Published private(set) var discoveryEnabled: Bool
    @Published private(set) var selectingNearby = false
    @Published private(set) var discoverySearchSettled = false
    let client: LocalDeviceClient
    private let browser = LocalDeviceBrowser()
    private let resolver = LocalDeviceResolver()
    private var foreground = false
    nonisolated(unsafe) private var selection: Task<LocalDeviceProfile, Error>?
    private let defaults: UserDefaults
    private let storageKey = "rctl.controller.local-devices.v1"
    private var revision: UInt64 = 0
    nonisolated(unsafe) private var probe: Task<Void, Never>?

    deinit {
        probe?.cancel()
        selection?.cancel()
    }

    init(defaults: UserDefaults = .standard, client: LocalDeviceClient = LocalDeviceClient()) {
        self.defaults = defaults
        self.client = client
        discoveryEnabled = defaults.bool(forKey: "rctl.controller.discovery.enabled")
        browser.onChange = { [weak self] in
            guard let self else { return }
            if nearby != browser.devices { nearby = browser.devices }
            if discoveryState != browser.state { discoveryState = browser.state }
            if discoverySearchSettled != browser.searchSettled { discoverySearchSettled = browser.searchSettled }
        }
        if let data = defaults.data(forKey: storageKey) {
            do {
                guard data.count <= 64 * 1024 else { throw LocalDeviceStoreError.invalidSavedDevices }
                let saved = try JSONDecoder().decode([LocalDeviceProfile].self, from: data)
                guard saved.count <= 64, Set(saved.map(\.id)).count == saved.count,
                      Set(saved.map(\.address)).count == saved.count,
                      saved.allSatisfy({ !$0.name.isEmpty && $0.name.count <= 80 }) else {
                    throw LocalDeviceStoreError.invalidSavedDevices
                }
                devices = saved
            } catch {
                errorMessage = "Saved local devices could not be read. Add their addresses again."
            }
        }
    }

    func setDiscoveryEnabled(_ enabled: Bool) {
        discoveryEnabled = enabled
        defaults.set(enabled, forKey: "rctl.controller.discovery.enabled")
        if enabled && foreground { cancelReachabilityProbe(); browser.start() }
        else {
            browser.stop()
            selection?.cancel(); resolver.cancelAll()
        }
    }

    func setForeground(_ active: Bool) {
        foreground = active
        if active && discoveryEnabled { cancelReachabilityProbe(); browser.start() }
        if !active {
            browser.stop()
            cancelReachabilityProbe()
            selection?.cancel(); resolver.cancelAll()
        }
    }

    func restartDiscovery() {
        guard foreground, discoveryEnabled, !selectingNearby else { return }
        browser.stop(); browser.start()
    }

    /// An explicit selection re-resolves the service. The displayed address is
    /// not trusted, and a new address never silently replaces a saved profile.
    func prepareNearby(_ device: DiscoveredLocalDevice) async throws -> LocalDeviceProfile {
        guard foreground, discoveryEnabled, !selectingNearby,
              let current = nearby.first(where: { $0.id == device.id }), current.canResolve else {
            throw LocalDiscoveryError.unavailable
        }
        selectingNearby = true
        cancelReachabilityProbe()
        browser.setResolutionPaused(true)
        let task = Task { [resolver, client] in
            let endpoint = try await resolver.resolve(current.id, interfaceIndices: current.interfaces, userInitiated: true)
            _ = try await client.capabilities(at: endpoint.address)
            try Task.checkCancellation()
            return LocalDeviceProfile(id: UUID(), name: device.id.name, address: endpoint.address)
        }
        selection = task
        defer {
            selectingNearby = false; selection = nil
            if foreground && discoveryEnabled { browser.setResolutionPaused(false) }
        }
        return try await withTaskCancellationHandler { try await task.value }
        onCancel: { task.cancel() }
    }

    func save(address input: String, name: String, editing id: UUID? = nil) async throws -> LocalDeviceProfile {
        let address = try LocalDeviceAddress(input)
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.count <= 80 else { throw LocalDeviceStoreError.nameTooLong }
        let currentRevision = revision
        _ = try await client.capabilities(at: address)
        try Task.checkCancellation()
        guard revision == currentRevision else { throw CancellationError() }
        if let id, !devices.contains(where: { $0.id == id }) { throw CancellationError() }
        let existing = devices.first { $0.address == address }
        if let id, let existing, existing.id != id { throw LocalDeviceStoreError.duplicateAddress }
        let profile = LocalDeviceProfile(id: id ?? existing?.id ?? UUID(),
                                         name: name.isEmpty ? address.displayAddress : name, address: address)
        var updated = devices
        if let index = updated.firstIndex(where: { $0.id == profile.id }) {
            updated[index] = profile
        } else {
            guard updated.count < 64 else { throw LocalDeviceStoreError.tooManyDevices }
            updated.append(profile)
        }
        try persist(updated)
        return profile
    }

    func remove(_ profile: LocalDeviceProfile) {
        do { try persist(devices.filter { $0.id != profile.id }) }
        catch { errorMessage = error.localizedDescription }
    }

    func reachability(of profile: LocalDeviceProfile) -> LocalDeviceReachability {
        reachability[profile.id] ?? .unknown
    }

    /// At most four probes, never in parallel with discovery resolution.
    func probeReachability() async {
        probe?.cancel()
        guard foreground, !discoveryEnabled, !selectingNearby else { return }
        let snapshot = devices
        guard !snapshot.isEmpty else { return }
        var checking = reachability
        for device in snapshot { checking[device.id] = .checking }
        if checking != reachability { reachability = checking }
        let client = client
        let task = Task { @MainActor [weak self] in
            await withTaskGroup(of: (UUID, LocalDeviceReachability).self) { group in
                var iterator = snapshot.makeIterator()
                func add(_ device: LocalDeviceProfile) {
                    group.addTask {
                        do {
                            let capabilities = try await client.capabilities(at: device.address)
                            return (device.id, .reachable(daemonVersion: capabilities.daemon?.version))
                        } catch is CancellationError {
                            return (device.id, .unknown)
                        } catch {
                            return (device.id, .unreachable)
                        }
                    }
                }
                for _ in 0..<4 { if let device = iterator.next() { add(device) } }
                for await (id, state) in group {
                    guard !Task.isCancelled else { group.cancelAll(); break }
                    if let device = iterator.next() { add(device) }
                    guard let self, self.devices.contains(where: { $0.id == id }) else { continue }
                    self.reachability[id] = state
                }
            }
        }
        probe = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    func cancelReachabilityProbe() {
        probe?.cancel()
        probe = nil
        // A cancelled probe never reports; rows must not keep a spinner
        // (for example when discovery takes over, which refuses to probe).
        var updated = reachability
        var changed = false
        for (id, state) in updated where state == .checking {
            updated[id] = .unknown
            changed = true
        }
        if changed { reachability = updated }
    }

    private func persist(_ updated: [LocalDeviceProfile]) throws {
        defaults.set(try JSONEncoder().encode(updated), forKey: storageKey)
        revision &+= 1
        devices = updated
        let ids = Set(updated.map(\.id))
        reachability = reachability.filter { ids.contains($0.key) }
    }

    static func message(for error: Error) -> String {
        if let error = error as? LocalDiscoveryError {
            switch error {
            case .unsupportedVersion: return "This device uses an incompatible rctl protocol."
            case .unsupportedNetwork: return "No supported private IPv4 address was found. Add the device by address."
            case .malformedRecord: return "The device advertised an invalid discovery record."
            case .timedOut: return "The device did not answer discovery in time. Wake the device and retry, or use a saved local address."
            case .busy, .unavailable: return "Discovery is unavailable. Retry or add the device by address."
            }
        }
        if let error = error as? LocalConnectionError { return error.localizedDescription }
        if let error = error as? LocalDeviceStoreError { return error.localizedDescription }
        if let error = error as? URLError {
            switch error.code {
            case .timedOut, .cannotConnectToHost, .notConnectedToInternet, .networkConnectionLost, .cannotFindHost:
                return "Could not reach the local device. Check its address, network access, iOS Local Network permission, and whether LAN control is enabled."
            case .appTransportSecurityRequiresSecureConnection:
                return "iOS blocked this local connection. The controller's local-network configuration needs attention."
            default: break
            }
        }
        return "The local connection could not be completed."
    }
}

private enum LocalDeviceStoreError: LocalizedError {
    case invalidSavedDevices, nameTooLong, duplicateAddress, tooManyDevices

    var errorDescription: String? {
        switch self {
        case .invalidSavedDevices: "Saved local devices are invalid."
        case .nameTooLong: "Use a name of 80 characters or fewer."
        case .duplicateAddress: "Another saved device already uses this address."
        case .tooManyDevices: "Remove a saved local device before adding another. The limit is 64."
        }
    }
}
