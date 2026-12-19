import Combine
import Foundation
import RctlClient
import RctlRealtime
import UIKit

/// Exported local file ready for Save to Photos or Share.
enum ExportedCameraRecording: Equatable, Sendable {
    case mp4(file: TemporaryShareFile, bytes: UInt64, frameCount: Int)
    case rawTSFallback(file: TemporaryShareFile, bytes: UInt64, remuxFailure: String)

    var file: TemporaryShareFile {
        switch self {
        case let .mp4(file, _, _): file
        case let .rawTSFallback(file, _, _): file
        }
    }

    var sourceRecordBytes: UInt64 {
        switch self {
        case let .mp4(_, bytes, _): bytes
        case let .rawTSFallback(_, bytes, _): bytes
        }
    }

    var isMP4: Bool {
        if case .mp4 = self { return true }
        return false
    }
}

/// Pure, testable state and action controller for the Camera tool sheet.
@MainActor
final class RemoteCameraViewModel: ObservableObject {
    typealias RemuxHandler = @Sendable (URL, URL) async throws -> MpegTsRemuxResult

    @Published private(set) var status: DeviceCameraStatus?
    @Published private(set) var currentMedia: ControllerMediaRole
    @Published private(set) var selectedPosition: DeviceCameraPosition = .back
    @Published private(set) var isLoadingStatus = false
    @Published private(set) var isBusy = false
    @Published private(set) var isCapturingStill = false
    /// The lens of the still being captured, for the button that shows progress.
    @Published private(set) var capturingStillPosition: DeviceCameraPosition?
    @Published private(set) var isExportingRecording = false
    @Published private(set) var exportStatusText: String?
    @Published private(set) var exportedRecording: ExportedCameraRecording?
    @Published private(set) var errorMessage: String?
    @Published private(set) var noticeMessage: String?

    @Published private(set) var liveAvailability: RemoteFeatureAvailability
    @Published private(set) var switchAvailability: RemoteFeatureAvailability
    @Published private(set) var recordingAvailability: RemoteFeatureAvailability
    @Published private(set) var stillAvailability: RemoteFeatureAvailability
    @Published private(set) var recordingExportAvailability: RemoteFeatureAvailability

    let deviceName: String
    let photoSaver: any RemotePhotoLibrarySaving
    let shareFiles: TemporaryShareFiles

    private let services: RemoteDeviceServices
    private let cameraService: (any RemoteCameraServicing)?
    private weak var leaseController: RemoteCameraLeaseController?
    private let onSelectMedia: @MainActor (ControllerMediaRole) -> Void
    private let remux: RemuxHandler
    private let pollInterval: TimeInterval

    private var contextObservation: AnyCancellable?
    private var loadTask: Task<Void, Never>?
    private var actionTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    private var exportTask: Task<ExportedCameraRecording?, Never>?
    private var stillTask: Task<Void, Never>?

    private var isVisible = false
    private var isAppActive = true
    private var isCleanedUp = false
    private var controlWasAvailable = false

    init(
        services: RemoteDeviceServices,
        cameraService: (any RemoteCameraServicing)?,
        leaseController: RemoteCameraLeaseController?,
        currentMedia: ControllerMediaRole,
        photoSaver: any RemotePhotoLibrarySaving,
        shareFiles: TemporaryShareFiles = TemporaryShareFiles(
            root: RemoteTemporaryRoots.cameraExport
        ),
        pollInterval: TimeInterval = 1.0,
        remux: @escaping RemuxHandler = { input, output in
            try await MpegTsToMp4Remuxer.remux(inputURL: input, outputURL: output)
        },
        onSelectMedia: @escaping @MainActor (ControllerMediaRole) -> Void
    ) {
        self.services = services
        self.cameraService = cameraService
        self.leaseController = leaseController
        self.currentMedia = currentMedia
        self.deviceName = services.deviceName
        self.photoSaver = photoSaver
        self.shareFiles = shareFiles
        self.pollInterval = max(0.05, pollInterval)
        self.remux = remux
        self.onSelectMedia = onSelectMedia

        self.liveAvailability = services.availability(of: .cameraLive)
        self.switchAvailability = services.availability(of: .cameraSwitch)
        self.recordingAvailability = services.availability(of: .cameraRecording)
        self.stillAvailability = services.availability(of: .cameraStill)
        self.recordingExportAvailability = services.availability(of: .cameraRecordingExport)
        controlWasAvailable = cameraService != nil &&
            (switchAvailability.isAvailable || recordingAvailability.isAvailable || stillAvailability.isAvailable)

        contextObservation = services.$featureContext.sink { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshAvailability()
            }
        }
        services.onInvalidate { [weak self] in
            MainActor.assumeIsolated {
                self?.cleanup()
            }
        }
    }

    deinit {
        loadTask?.cancel()
        actionTask?.cancel()
        pollTask?.cancel()
        exportTask?.cancel()
        stillTask?.cancel()
    }

    var isLocalCameraControlAvailable: Bool {
        cameraService != nil && (switchAvailability.isAvailable || recordingAvailability.isAvailable || stillAvailability.isAvailable)
    }

    /// The service starts and stops the device camera itself (LAN). Over
    /// the relay, watching is a media switch and the track is the lease.
    var controlsLiveCapture: Bool {
        isLocalCameraControlAvailable && cameraService?.startsLiveCapture == true
    }

    /// A finished recording exists on the device. It may not be
    /// downloadable on this path; it can still be discarded.
    var hasFinishedRecording: Bool {
        guard let status, !status.recording else { return false }
        return recordingExportAvailability.isAvailable ? isDownloadable(status) : status.recordBytes > 0
    }

    /// LAN downloads a finished recording by its device path; the relay
    /// exports this controller's recording, which has none.
    private func isDownloadable(_ status: DeviceCameraStatus) -> Bool {
        cameraService?.exportsRecordingByOwnership == true
            ? !status.recording && status.recordBytes > 0
            : status.hasDownloadableRecording
    }

    var isLiveActive: Bool {
        if let status { return status.enabled }
        return currentMedia == .camera
    }

    // MARK: - Lifecycle

    func onAppear() {
        guard !isCleanedUp else { return }
        isVisible = true
        leaseController?.setToolOpen(true)
        refreshAvailability()
        if isLocalCameraControlAvailable {
            refreshStatus()
        }
        updateRecordingPoll()
    }

    func onDisappear() {
        isVisible = false
        stopRecordingPoll()
        leaseController?.setToolOpen(false)
    }

    func setAppActive(_ active: Bool) {
        guard active != isAppActive else { return }
        isAppActive = active
        if !active {
            stopRecordingPoll()
            // A download in flight stops with the app (LAN and relay); its
            // partial files are deleted by the export task.
            exportTask?.cancel()
        } else if isVisible {
            if isLocalCameraControlAvailable { refreshStatus() }
            updateRecordingPoll()
        }
    }

    func cleanup() {
        guard !isCleanedUp else { return }
        isCleanedUp = true
        isVisible = false
        contextObservation = nil
        loadTask?.cancel(); loadTask = nil
        actionTask?.cancel(); actionTask = nil
        pollTask?.cancel(); pollTask = nil
        exportTask?.cancel(); exportTask = nil
        stillTask?.cancel(); stillTask = nil
        leaseController?.setToolOpen(false)
        clearExportedRecording()
        shareFiles.removeAll()
    }

    // MARK: - Actions

    func refreshStatus() {
        guard !isCleanedUp, let cameraService, isLocalCameraControlAvailable else { return }
        loadTask?.cancel()
        isLoadingStatus = true
        loadTask = Task { [weak self] in
            guard let self else { return }
            defer { self.isLoadingStatus = false }
            do {
                let next = try await cameraService.status(renewLease: self.isLiveActive)
                guard !Task.isCancelled else { return }
                self.applyStatus(next)
            } catch is CancellationError {
                return
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    /// Starts or stops the live camera stream.
    /// On LAN: calls `/v1/cam_live?on=1|0` and switches the session's media source.
    /// On Relay: switches the session's media source directly (opening the camera
    /// WebRTC track is itself the capture lease).
    func toggleLiveCamera() {
        guard !isCleanedUp, !isBusy, liveAvailability.isAvailable else { return }
        errorMessage = nil
        noticeMessage = nil

        guard controlsLiveCapture, let cameraService else {
            // The camera track is the lease: watching is a source switch.
            let next: ControllerMediaRole = currentMedia == .camera ? .screen : .camera
            currentMedia = next
            onSelectMedia(next)
            return
        }

        let targetEnable = !isLiveActive
        let position = selectedPosition
        isBusy = true
        actionTask?.cancel()
        actionTask = Task { [weak self] in
            guard let self else { return }
            defer { self.isBusy = false }
            do {
                let updated = try await cameraService.setLive(
                    enabled: targetEnable,
                    position: position,
                    fps: LocalDeviceHTTP.defaultCameraFPS,
                    bitrate: LocalDeviceHTTP.defaultCameraBitrate
                )
                // Recorded even when the sheet closed meanwhile: the lease
                // controller turns a camera nobody watches back off.
                self.leaseController?.setOwnedLiveCamera(targetEnable)
                guard !Task.isCancelled else { return }
                self.applyStatus(updated)
                let nextMedia: ControllerMediaRole = targetEnable ? .camera : .screen
                self.currentMedia = nextMedia
                self.onSelectMedia(nextMedia)
            } catch {
                if error is CancellationError || Task.isCancelled {
                    if targetEnable { self.leaseController?.abandonLiveCameraStart() }
                    return
                }
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func switchPosition(_ position: DeviceCameraPosition) {
        guard !isCleanedUp, !isBusy, switchAvailability.isAvailable, let cameraService else { return }
        selectedPosition = position
        errorMessage = nil
        noticeMessage = nil
        guard isLiveActive else { return }

        isBusy = true
        actionTask?.cancel()
        actionTask = Task { [weak self] in
            guard let self else { return }
            defer { self.isBusy = false }
            do {
                let updated = try await cameraService.setLive(
                    enabled: true,
                    position: position,
                    fps: LocalDeviceHTTP.defaultCameraFPS,
                    bitrate: LocalDeviceHTTP.defaultCameraBitrate
                )
                guard !Task.isCancelled else { return }
                self.leaseController?.setOwnedLiveCamera(true)
                self.applyStatus(updated)
            } catch is CancellationError {
                return
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func toggleRecording() {
        guard !isCleanedUp, !isBusy, recordingAvailability.isAvailable, let cameraService else { return }
        let targetOn = !(status?.recording ?? false)
        errorMessage = nil
        noticeMessage = nil
        if targetOn {
            clearExportedRecording()
        }
        isBusy = true
        actionTask?.cancel()
        actionTask = Task { [weak self] in
            guard let self else { return }
            defer { self.isBusy = false }
            do {
                let updated = try await cameraService.setRecording(targetOn)
                guard !Task.isCancelled else { return }
                self.applyStatus(updated)
            } catch is CancellationError {
                return
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    static func discardConfirmation(deviceName: String, status: DeviceCameraStatus?) -> (title: String, message: String) {
        let title = "Delete the recording on \(deviceName)?"
        guard let status, status.recordBytes > 0 else {
            return (title, "The file is removed from the device.")
        }
        let duration = formatDuration(milliseconds: status.recordMilliseconds)
        let size = ByteCountFormatter.string(fromByteCount: Int64(clamping: status.recordBytes), countStyle: .file)
        return (title, "\(duration) · \(size). The file is removed from the device.")
    }

    func discardRecording() {
        guard !isCleanedUp, !isBusy, recordingAvailability.isAvailable, let cameraService else { return }
        errorMessage = nil
        noticeMessage = nil
        exportTask?.cancel()
        exportTask = nil
        isExportingRecording = false
        exportStatusText = nil
        clearExportedRecording()

        isBusy = true
        actionTask?.cancel()
        actionTask = Task { [weak self] in
            guard let self else { return }
            defer { self.isBusy = false }
            do {
                let updated = try await cameraService.discardRecording()
                guard !Task.isCancelled else { return }
                self.applyStatus(updated)
            } catch is CancellationError {
                return
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    /// Downloads the finished `.ts` recording to a temporary owner-only file and
    /// remuxes it natively to `.mp4`. If remux fails, retains the `.ts` file as
    /// `.rawTSFallback` so the user can still share the original recording.
    func prepareRecordingExport() async -> ExportedCameraRecording? {
        guard !isCleanedUp, recordingAvailability.isAvailable, recordingExportAvailability.isAvailable,
              let cameraService else { return nil }
        let byOwnership = cameraService.exportsRecordingByOwnership
        guard let status, isDownloadable(status),
              let remotePath = status.recordPath ?? (byOwnership ? "" : nil) else {
            errorMessage = "No finished recording is available on the device."
            return nil
        }

        if let cached = exportedRecording,
           cached.sourceRecordBytes == status.recordBytes,
           FileManager.default.fileExists(atPath: cached.file.url.path) {
            return cached
        }

        exportTask?.cancel()
        clearExportedRecording()
        errorMessage = nil
        noticeMessage = nil
        isExportingRecording = true
        exportStatusText = "Downloading recording…"

        let recordBytes = status.recordBytes
        let slug = RemoteMediaShareSheet.timestampSlug()
        let tsFile: TemporaryShareFile
        let mp4File: TemporaryShareFile
        do {
            tsFile = try shareFiles.makeFile(named: "rctl-camera-\(slug).ts")
            mp4File = try shareFiles.makeFile(named: "rctl-camera-\(slug).mp4")
        } catch {
            isExportingRecording = false
            exportStatusText = nil
            errorMessage = "Could not create a temporary file for export."
            return nil
        }

        let task = Task<ExportedCameraRecording?, Never> { [weak self] in
            guard let self else { return nil }
            defer {
                self.isExportingRecording = false
                self.exportStatusText = nil
                self.exportTask = nil
            }
            do {
                _ = try await cameraService.downloadRecording(
                    remotePath: remotePath,
                    to: tsFile.url
                ) { [weak self] received, expected in
                    let nextText: String
                    if let expected, expected > 0 {
                        let pct = min(100, Int((Double(received) / Double(expected)) * 100))
                        nextText = "Downloading recording (\(pct)%)…"
                    } else {
                        nextText = "Downloading recording (\(RemoteFormatters.byteCount(received)))…"
                    }
                    Task { @MainActor [weak self] in
                        guard let self, self.isExportingRecording, self.exportStatusText != nextText else { return }
                        self.exportStatusText = nextText
                    }
                }
                guard !Task.isCancelled else {
                    self.shareFiles.remove(tsFile)
                    self.shareFiles.remove(mp4File)
                    return nil
                }

                self.exportStatusText = "Converting to MP4…"
                do {
                    let result = try await self.remux(tsFile.url, mp4File.url)
                    guard !Task.isCancelled else {
                        self.shareFiles.remove(tsFile)
                        self.shareFiles.remove(mp4File)
                        return nil
                    }
                    self.shareFiles.remove(tsFile)
                    let exported = ExportedCameraRecording.mp4(
                        file: mp4File,
                        bytes: recordBytes,
                        frameCount: result.frameCount
                    )
                    self.exportedRecording = exported
                    return exported
                } catch is CancellationError {
                    self.shareFiles.remove(tsFile)
                    self.shareFiles.remove(mp4File)
                    return nil
                } catch {
                    // Remux failed — keep the downloaded .ts so the user can still share it.
                    self.shareFiles.remove(mp4File)
                    let reason = error.localizedDescription
                    let fallback = ExportedCameraRecording.rawTSFallback(
                        file: tsFile,
                        bytes: recordBytes,
                        remuxFailure: reason
                    )
                    self.exportedRecording = fallback
                    self.noticeMessage = "Could not convert to MP4 (\(reason)). You can still share the original MPEG-TS file."
                    return fallback
                }
            } catch is CancellationError {
                self.shareFiles.remove(tsFile)
                self.shareFiles.remove(mp4File)
                return nil
            } catch {
                self.shareFiles.remove(tsFile)
                self.shareFiles.remove(mp4File)
                self.errorMessage = error.localizedDescription
                return nil
            }
        }
        exportTask = task
        // The export ends with its caller (closing the sheet, backgrounding).
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    func captureStill(position: DeviceCameraPosition) async -> (payload: CapturedImagePayload, image: UIImage)? {
        guard !isCleanedUp, !isCapturingStill, stillAvailability.isAvailable, let cameraService else { return nil }
        errorMessage = nil
        noticeMessage = nil
        isCapturingStill = true
        capturingStillPosition = position
        defer {
            isCapturingStill = false
            capturingStillPosition = nil
        }

        do {
            let jpeg = try await cameraService.captureStill(position: position)
            guard !Task.isCancelled else { return nil }
            // Header check before decoding: a huge canvas is refused, not allocated.
            if let size = RemoteImageLimits.pixelSize(of: jpeg),
               max(size.width, size.height) > RemoteImageLimits.maxPixelsPerSide {
                errorMessage = RemoteImageLimits.Failure.tooLarge(width: size.width, height: size.height).localizedDescription
                return nil
            }
            guard let image = UIImage(data: jpeg) else {
                errorMessage = DeviceCameraError.invalidStillImage.localizedDescription
                return nil
            }
            let width = image.cgImage?.width ?? Int(image.size.width * image.scale)
            let height = image.cgImage?.height ?? Int(image.size.height * image.scale)
            let payload = CapturedImagePayload(
                title: "\(position.displayName) photo",
                subtitle: "Camera still",
                imageData: jpeg,
                filenamePrefix: "rctl-camera-\(position.rawValue)",
                fileExtension: "jpg",
                notice: nil,
                pixelWidth: width,
                pixelHeight: height
            )
            return (payload, image)
        } catch is CancellationError {
            return nil
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    // MARK: - Helpers

    private func applyStatus(_ next: DeviceCameraStatus) {
        if let existing = exportedRecording,
           existing.sourceRecordBytes != next.recordBytes || next.recording || next.recordBytes == 0 {
            clearExportedRecording()
        }
        if status != next {
            status = next
        }
        if selectedPosition != next.position {
            selectedPosition = next.position
        }
        updateRecordingPoll()
    }

    private func clearExportedRecording() {
        if let existing = exportedRecording {
            shareFiles.remove(existing.file)
            exportedRecording = nil
        }
    }

    private func refreshAvailability() {
        let nextLive = services.availability(of: .cameraLive)
        let nextSwitch = services.availability(of: .cameraSwitch)
        let nextRecording = services.availability(of: .cameraRecording)
        let nextStill = services.availability(of: .cameraStill)
        let nextExport = services.availability(of: .cameraRecordingExport)
        if liveAvailability != nextLive { liveAvailability = nextLive }
        if switchAvailability != nextSwitch { switchAvailability = nextSwitch }
        if recordingAvailability != nextRecording { recordingAvailability = nextRecording }
        if stillAvailability != nextStill { stillAvailability = nextStill }
        if recordingExportAvailability != nextExport { recordingExportAvailability = nextExport }
        if !recordingAvailability.isAvailable {
            stopRecordingPoll()
        }
        // A status read over a path that is gone (the relay screen peer was
        // replaced by the camera peer) no longer describes the device; when
        // the path returns, read it again.
        let controlAvailable = isLocalCameraControlAvailable
        defer { controlWasAvailable = controlAvailable }
        if !controlAvailable {
            if status != nil { status = nil }
        } else if !controlWasAvailable, isVisible {
            refreshStatus()
        }
    }

    private func updateRecordingPoll() {
        let shouldPoll = isVisible && isAppActive && !isCleanedUp && (status?.recording == true) && isLocalCameraControlAvailable
        if shouldPoll {
            startRecordingPollIfNeeded()
        } else {
            stopRecordingPoll()
        }
    }

    private func startRecordingPollIfNeeded() {
        guard pollTask == nil, let cameraService else { return }
        let interval = pollInterval
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(seconds: interval)
                } catch {
                    return
                }
                guard let self, !Task.isCancelled, self.isVisible, self.isAppActive,
                      self.status?.recording == true else { return }
                if let next = try? await cameraService.status(renewLease: true), !Task.isCancelled {
                    self.applyStatus(next)
                }
            }
        }
    }

    private func stopRecordingPoll() {
        pollTask?.cancel()
        pollTask = nil
    }

    static func formatDuration(milliseconds: UInt64) -> String {
        let totalSeconds = milliseconds / 1000
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return String(format: "%d:%02d", Int(minutes), Int(seconds))
    }
}
