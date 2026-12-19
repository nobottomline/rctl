import Combine
import Foundation
import RctlRealtime

@MainActor
final class RemoteQualityViewModel: ObservableObject {
    @Published private(set) var selectedPreset: DeviceQualityPreset?
    @Published private(set) var applyingPresetID: String?
    @Published private(set) var liveFramesPerSecond: Double?
    @Published private(set) var liveBitsPerSecond: Double?
    @Published private(set) var errorMessage: String?
    @Published private(set) var availability: RemoteFeatureAvailability
    /// A local `/stream` viewer sets the encoder; presets would be refused.
    @Published private(set) var lockedByLocalViewer = false

    let deviceName: String
    let presets: [DeviceQualityPreset] = DeviceQualityPreset.all

    private let services: RemoteDeviceServices
    private let qualityService: (any RemoteQualityServicing)?
    private let onAppliedPreset: (@MainActor (DeviceQualityPreset) -> Void)?

    private var contextObservation: AnyCancellable?
    private var diagnosticsObservation: AnyCancellable?
    private var applyTask: Task<Bool, Never>?
    private var isCleanedUp = false

    init(
        services: RemoteDeviceServices,
        qualityService: (any RemoteQualityServicing)?,
        initialPreset: DeviceQualityPreset?,
        initialDiagnostics: RctlRealtimeDiagnostics,
        diagnosticsUpdates: AnyPublisher<RctlRealtimeDiagnostics, Never>? = nil,
        onAppliedPreset: (@MainActor (DeviceQualityPreset) -> Void)? = nil
    ) {
        self.services = services
        self.qualityService = qualityService
        self.selectedPreset = initialPreset
        self.deviceName = services.deviceName
        self.availability = services.availability(of: RemoteCapability.quality)
        self.onAppliedPreset = onAppliedPreset
        self.liveFramesPerSecond = initialDiagnostics.framesPerSecond
        self.liveBitsPerSecond = initialDiagnostics.bitsPerSecond

        contextObservation = services.$featureContext.sink { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let next = self.services.availability(of: RemoteCapability.quality)
                if next != self.availability {
                    self.availability = next
                }
            }
        }
        diagnosticsObservation = diagnosticsUpdates?.sink { [weak self] diag in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.liveFramesPerSecond != diag.framesPerSecond {
                    self.liveFramesPerSecond = diag.framesPerSecond
                }
                if self.liveBitsPerSecond != diag.bitsPerSecond {
                    self.liveBitsPerSecond = diag.bitsPerSecond
                }
            }
        }
        services.onInvalidate { [weak self] in
            MainActor.assumeIsolated {
                self?.cleanup()
            }
        }
    }

    deinit {
        applyTask?.cancel()
        readTask?.cancel()
    }

    private var readTask: Task<Void, Never>?

    /// Reads the encoder's current profile where the path can (relay), so
    /// the sheet shows the device's choice instead of a guess.
    func loadCurrentQuality() {
        guard !isCleanedUp, availability.isAvailable, let qualityService, readTask == nil else { return }
        readTask = Task { [weak self] in
            let reading = try? await qualityService.currentQuality()
            guard let self, !Task.isCancelled, !self.isCleanedUp else { return }
            self.readTask = nil
            guard let reading else { return }
            if let preset = reading.config.matchingPreset, !self.isApplying { self.selectedPreset = preset }
            self.lockedByLocalViewer = reading.localViewerActive
        }
    }

    var canSelectPresets: Bool { availability.isAvailable && !isApplying && !lockedByLocalViewer }

    var isApplying: Bool { applyingPresetID != nil }

    var currentScaleText: String {
        guard let selectedPreset else { return "Device default" }
        return "\(Int((selectedPreset.scale * 100).rounded()))%"
    }

    var currentFPSText: String {
        if let selectedPreset {
            if let live = liveFramesPerSecond, live > 0 {
                return "\(selectedPreset.fps) fps target (\(Int(live.rounded())) live)"
            }
            return "\(selectedPreset.fps) fps"
        }
        if let live = liveFramesPerSecond, live > 0 {
            return "\(Int(live.rounded())) fps live"
        }
        return "—"
    }

    var currentBitrateText: String {
        if let selectedPreset {
            let cap = Self.formatMbps(Double(selectedPreset.bitrate))
            if let live = liveBitsPerSecond, live > 0 {
                return "\(cap) cap (\(Self.formatMbps(live)) live)"
            }
            return cap
        }
        if let live = liveBitsPerSecond, live > 0 {
            return "\(Self.formatMbps(live)) live"
        }
        return "—"
    }

    func cleanup() {
        guard !isCleanedUp else { return }
        isCleanedUp = true
        contextObservation = nil
        diagnosticsObservation = nil
        applyTask?.cancel()
        applyTask = nil
        readTask?.cancel()
        readTask = nil
    }

    func selectPreset(_ preset: DeviceQualityPreset) async -> Bool {
        guard !isCleanedUp, !isApplying, !lockedByLocalViewer, availability.isAvailable, let qualityService else { return false }
        errorMessage = nil
        applyingPresetID = preset.id

        let task = Task<Bool, Never> { [weak self] in
            guard let self else { return false }
            defer {
                self.applyingPresetID = nil
                self.applyTask = nil
            }
            do {
                try await qualityService.applyQuality(DeviceQualityConfig(preset: preset))
                guard !Task.isCancelled else { return false }
                self.selectedPreset = preset
                self.onAppliedPreset?(preset)
                return true
            } catch is CancellationError {
                return false
            } catch {
                self.errorMessage = error.localizedDescription
                return false
            }
        }
        applyTask = task
        return await task.value
    }

    private static func formatMbps(_ bitsPerSecond: Double) -> String {
        let mbps = bitsPerSecond / 1_000_000.0
        if mbps >= 1.0 {
            return String(format: "%.1f Mbps", locale: Locale(identifier: "en_US_POSIX"), mbps)
        }
        let kbps = Int((bitsPerSecond / 1000.0).rounded())
        return "\(kbps) kbps"
    }
}
