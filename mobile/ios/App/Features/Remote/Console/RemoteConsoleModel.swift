import Combine
import Foundation
import RctlRealtime
import UIKit

/// Load state for an on-demand or refreshable resource on Console screens.
enum RemoteConsoleLoadState<Value: Equatable>: Equatable {
    case idle
    case loading
    case loaded(Value)
    case failed(String)

    var value: Value? {
        if case let .loaded(value) = self { return value }
        return nil
    }

    var isLoading: Bool {
        if case .loading = self { return true }
        return false
    }

    var errorMessage: String? {
        if case let .failed(message) = self { return message }
        return nil
    }
}

/// Session-bound state and actions for the Console workspace.
///
/// Coalesces brightness slider updates so dragging never floods `rctld`
/// (matching `useControl.ts`), tracks every in-flight task, and stops cleanly
/// when the screen closes, backgrounds, or the session invalidates.
@MainActor
final class RemoteConsoleModel: ObservableObject {
    let services: RemoteDeviceServices
    private let service: any RemoteConsoleServicing

    @Published private(set) var deviceInfo: RemoteConsoleLoadState<DeviceInfo> = .idle
    @Published private(set) var volume: Double?
    @Published private(set) var brightness: Double = 0.5
    @Published private(set) var hasBrightnessReading = false
    @Published private(set) var diagnostics: RemoteConsoleLoadState<DeviceDiagnostics> = .idle
    @Published private(set) var apps: RemoteConsoleLoadState<[DeviceApp]> = .idle
    @Published private(set) var isRefreshing = false
    @Published private(set) var isStopped = false
    @Published private(set) var featureContext: RemoteFeatureContext

    private var deviceInfoGeneration = 0
    private var diagnosticsGeneration = 0
    private var appsGeneration = 0
    // Only mutated on @MainActor; cancelled on deinit when no other references exist.
    nonisolated(unsafe) private var activeTasks: [UUID: Task<Void, Never>] = [:]

    private var brightnessInFlight = false
    private var pendingBrightness: Double?
    /// Bumped by every send and by cancellation, so a cancelled send that
    /// finishes late never clears the flags of a newer send.
    private var brightnessGeneration = 0
    nonisolated(unsafe) private var brightnessTask: Task<Void, Never>?

    private var featureObserver: AnyCancellable?
    private var backgroundObserver: AnyCancellable?
    private var foregroundObserver: AnyCancellable?

    init(services: RemoteDeviceServices, service: (any RemoteConsoleServicing)? = nil) {
        self.services = services
        self.service = service ?? RemoteToolServiceFactory(services: services).console()
        featureContext = services.featureContext

        featureObserver = services.$featureContext.sink { [weak self] next in
            guard let self, next != self.featureContext else { return }
            // `$featureContext` fires before the services store `next`.
            let infoWasAvailable = self.featureContext.availability(of: .deviceInfo).isAvailable
            self.featureContext = next
            // A relay channel that opens after a failed first load: read again.
            if !infoWasAvailable, next.availability(of: .deviceInfo).isAvailable,
               self.deviceInfo.errorMessage != nil {
                DispatchQueue.main.async { [weak self] in self?.refreshDeviceInfo() }
            }
        }
        backgroundObserver = NotificationCenter.default
            .publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.cancelInFlightWork() }
            }
        foregroundObserver = NotificationCenter.default
            .publisher(for: UIApplication.willEnterForegroundNotification)
            .sink { [weak self] _ in
                // Loads cut short by backgrounding went back to idle; read again.
                MainActor.assumeIsolated { self?.loadInitial() }
            }
        services.onInvalidate { [weak self] in
            self?.stop()
        }
    }

    deinit {
        brightnessTask?.cancel()
        activeTasks.values.forEach { $0.cancel() }
    }

    // MARK: - Availability

    var deviceName: String { services.deviceName }

    func availability(of capability: RemoteCapability) -> RemoteFeatureAvailability {
        isStopped ? .unavailable(.notConnected) : services.availability(of: capability)
    }

    // MARK: - Lifecycle

    func cancelInFlightWork() {
        pendingBrightness = nil
        brightnessGeneration += 1
        brightnessTask?.cancel()
        brightnessTask = nil
        brightnessInFlight = false
        let tasks = activeTasks.values
        activeTasks.removeAll()
        tasks.forEach { $0.cancel() }
        isRefreshing = false
        // A cancelled load never finishes, so it must not leave its screen
        // loading. Newer generations make any late reply stale.
        if deviceInfo.isLoading {
            deviceInfoGeneration += 1
            deviceInfo = .idle
        }
        if diagnostics.isLoading {
            diagnosticsGeneration += 1
            diagnostics = .idle
        }
        if apps.isLoading {
            appsGeneration += 1
            apps = .idle
        }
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

    func loadInitial() {
        guard !isStopped else { return }
        if case .idle = deviceInfo { refreshDeviceInfo() }
        if case .idle = apps, availability(of: .console).isAvailable { refreshApps() }
    }

    func refreshAll() async {
        guard !isStopped else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        await loadDeviceInfoAsync()
        if availability(of: .console).isAvailable { await loadAppsAsync() }
        if diagnostics.value != nil {
            await loadDiagnosticsAsync()
        }
    }

    func refreshDeviceInfo() {
        track { [weak self] in
            await self?.loadDeviceInfoAsync()
        }
    }

    private func loadDeviceInfoAsync() async {
        guard !isStopped else { return }
        deviceInfoGeneration += 1
        let gen = deviceInfoGeneration
        if deviceInfo.value == nil { deviceInfo = .loading }
        do {
            let info = try await service.deviceInfo()
            guard !Task.isCancelled, !isStopped, gen == deviceInfoGeneration else { return }
            deviceInfo = .loaded(info)
            if let reading = info.brightness {
                if !brightnessInFlight && pendingBrightness == nil {
                    brightness = reading
                }
                hasBrightnessReading = true
            }
            if let audio = try? await service.audioOutputInfo(),
               !Task.isCancelled, !isStopped, gen == deviceInfoGeneration {
                volume = audio.volume
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, !isStopped, gen == deviceInfoGeneration else { return }
            if deviceInfo.value == nil {
                deviceInfo = .failed(error.localizedDescription)
            }
        }
    }

    func runDiagnostics() {
        track { [weak self] in
            await self?.loadDiagnosticsAsync()
        }
    }

    private func loadDiagnosticsAsync() async {
        guard !isStopped else { return }
        diagnosticsGeneration += 1
        let gen = diagnosticsGeneration
        diagnostics = .loading
        do {
            let result = try await service.diagnostics()
            guard !Task.isCancelled, !isStopped, gen == diagnosticsGeneration else { return }
            diagnostics = .loaded(result)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, !isStopped, gen == diagnosticsGeneration else { return }
            diagnostics = .failed(error.localizedDescription)
        }
    }

    func refreshApps() {
        track { [weak self] in
            await self?.loadAppsAsync()
        }
    }

    private func loadAppsAsync() async {
        guard !isStopped else { return }
        appsGeneration += 1
        let gen = appsGeneration
        if apps.value == nil { apps = .loading }
        do {
            let list = try await service.apps()
            guard !Task.isCancelled, !isStopped, gen == appsGeneration else { return }
            apps = .loaded(list)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, !isStopped, gen == appsGeneration else { return }
            if apps.value == nil {
                apps = .failed(error.localizedDescription)
            }
        }
    }

    // MARK: - Brightness coalescing

    func setBrightness(_ value: Double) {
        guard !isStopped, availability(of: .brightness).isAvailable, value.isFinite else { return }
        let clamped = min(max(value, 0), 1)
        brightness = clamped
        hasBrightnessReading = true
        if brightnessInFlight {
            pendingBrightness = clamped
            return
        }
        sendBrightness(clamped)
    }

    private func sendBrightness(_ value: Double) {
        brightnessGeneration += 1
        let generation = brightnessGeneration
        brightnessInFlight = true
        brightnessTask = Task { [weak self] in
            guard let self else { return }
            _ = try? await self.service.setBrightness(value)
            guard generation == self.brightnessGeneration else { return }
            guard !Task.isCancelled, !self.isStopped else {
                self.brightnessInFlight = false
                self.pendingBrightness = nil
                return
            }
            self.brightnessInFlight = false
            if let next = self.pendingBrightness {
                self.pendingBrightness = nil
                self.sendBrightness(next)
            }
        }
    }

    // MARK: - Actions

    static func resolveBundleID(for query: String, in apps: [DeviceApp]) -> String {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = apps.first(where: { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return exact.id
        }
        return trimmed
    }

    static func filterApps(_ apps: [DeviceApp], query: String) -> [DeviceApp] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return apps }
        return apps.filter {
            $0.name.lowercased().contains(needle) || $0.id.lowercased().contains(needle)
        }
    }

    func launchApp(query: String) async throws {
        let bundleID = Self.resolveBundleID(for: query, in: apps.value ?? [])
        try await service.launchApp(bundleID: bundleID)
    }

    func validateOpenURL(_ raw: String) -> String? {
        do {
            _ = try service.validateOpenURL(raw)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func openURL(_ raw: String) async throws {
        try await service.openURL(raw)
    }

    func typeText(_ text: String) async throws {
        try await service.typeText(text)
    }

    func showAlert(title: String, message: String) async throws {
        try await service.showAlert(title: title, message: message)
    }

    func showToast(_ text: String) async throws {
        try await service.showToast(text)
    }

    func showBanner(_ text: String, seconds: Double) async throws {
        try await service.showBanner(text, seconds: seconds)
    }

    func speak(_ text: String, creepy: Bool) async throws {
        if creepy {
            try await service.speak(text, pitch: 0.45, rate: 0.38)
        } else {
            try await service.speak(text, pitch: nil, rate: nil)
        }
    }

    func playSound(id: UInt32 = 1304) async throws {
        try await service.playSound(id: id)
    }

    func flashScreen(times: Int = 8, hexColor: String = "ff0000") async throws {
        try await service.flashScreen(times: times, hexColor: hexColor)
    }

    func spook(_ text: String) async throws {
        try await service.spook(text)
    }

    func runScript(_ json: String) async throws {
        try await service.runScript(json)
    }

    func respring() async throws {
        try await service.respring()
    }
}
