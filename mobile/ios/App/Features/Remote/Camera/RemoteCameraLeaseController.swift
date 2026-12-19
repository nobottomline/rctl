import Foundation
import RctlClient
import RctlRealtime

/// Owns the LAN camera lease renewal loop (`GET /v1/cam_status?lease=1`) and
/// fail-closed live-camera shutdown (`GET /v1/cam_live?on=0`).
///
/// Rules:
/// - Renews every `leaseInterval` seconds (12 s, well below the daemon's 30 s
///   lease) only while on LAN, active in the foreground, not invalidated, and
///   either the session is displaying the camera source or we turned live
///   camera on from the Camera tool.
/// - Stops renewing immediately when leaving camera, backgrounding, or closing
///   the session.
/// - Sends a best-effort `cam_live?on=0` whenever we turned live camera on and
///   the user switches back to screen, backgrounds, or closes the session.
@MainActor
final class RemoteCameraLeaseController {
    /// Safe renewal cadence under `rctld`'s 30-second camera lease.
    static let defaultLeaseInterval: TimeInterval = 12.0

    private let isLocal: Bool
    private let service: (any RemoteCameraServicing)?
    private let leaseInterval: TimeInterval
    private let sendShutdownOnInvalidate: (@Sendable () -> Void)?

    private var leaseTask: Task<Void, Never>?
    private(set) var isSessionViewingCamera = false
    private(set) var isToolOpen = false
    private(set) var isAppActive = true
    private(set) var isInvalidated = false
    /// True only when this controller explicitly turned live camera on via `/v1/cam_live?on=1`.
    private(set) var didEnableLiveCamera = false

    var isRenewingLease: Bool { leaseTask != nil }

    init(
        isLocal: Bool,
        service: (any RemoteCameraServicing)?,
        leaseInterval: TimeInterval = RemoteCameraLeaseController.defaultLeaseInterval,
        sendShutdownOnInvalidate: (@Sendable () -> Void)? = nil
    ) {
        self.isLocal = isLocal
        self.service = service
        self.leaseInterval = max(0.05, leaseInterval)
        self.sendShutdownOnInvalidate = sendShutdownOnInvalidate
    }

    /// Convenience factory for a live `RemoteDeviceServices` container.
    convenience init(services: RemoteDeviceServices, service: (any RemoteCameraServicing)?) {
        let shutdown: (@Sendable () -> Void)?
        if let http = services.http, !services.isDemo {
            let address = http.address
            shutdown = {
                Self.fireBestEffortDisable(at: address)
            }
        } else {
            shutdown = nil
        }
        self.init(
            isLocal: services.featureContext.isLocal,
            service: service,
            sendShutdownOnInvalidate: shutdown
        )
    }

    deinit {
        leaseTask?.cancel()
    }

    // MARK: - Lifecycle inputs

    /// Records that the user explicitly turned live camera on or off via `/v1/cam_live`.
    ///
    /// The reply can arrive after the Camera sheet closed, the app went to the
    /// background or the session ended. A camera nobody can watch any more is
    /// turned off at once instead of being left on.
    func setOwnedLiveCamera(_ owned: Bool) {
        if isInvalidated {
            if owned { disableLiveCameraBestEffort(invalidating: true) }
            return
        }
        didEnableLiveCamera = owned
        if owned, !isAppActive || (!isToolOpen && !isSessionViewingCamera) {
            didEnableLiveCamera = false
            stopLeaseLoop()
            disableLiveCameraBestEffort(invalidating: false)
            return
        }
        updateLeaseLoop()
    }

    /// A `cam_live?on=1` was cancelled without a reply, so it may or may not
    /// have reached the device. The camera was off before it, so it is
    /// turned off again.
    func abandonLiveCameraStart() {
        didEnableLiveCamera = false
        stopLeaseLoop()
        disableLiveCameraBestEffort(invalidating: isInvalidated)
    }

    func setSessionMedia(_ media: ControllerMediaRole) {
        guard !isInvalidated else { return }
        let wasViewing = isSessionViewingCamera
        isSessionViewingCamera = (media == .camera)
        if wasViewing, !isSessionViewingCamera, didEnableLiveCamera {
            didEnableLiveCamera = false
            stopLeaseLoop()
            disableLiveCameraBestEffort(invalidating: false)
            return
        }
        updateLeaseLoop()
    }

    func setToolOpen(_ open: Bool) {
        guard !isInvalidated else { return }
        isToolOpen = open
        if !open, !isSessionViewingCamera, didEnableLiveCamera {
            didEnableLiveCamera = false
            stopLeaseLoop()
            disableLiveCameraBestEffort(invalidating: false)
            return
        }
        updateLeaseLoop()
    }

    func setAppActive(_ active: Bool) {
        guard !isInvalidated, active != isAppActive else { return }
        isAppActive = active
        if !active {
            stopLeaseLoop()
            if didEnableLiveCamera {
                didEnableLiveCamera = false
                disableLiveCameraBestEffort(invalidating: false)
            }
        } else {
            updateLeaseLoop()
        }
    }

    /// Stops all lease timers permanently and turns live camera off if we enabled it.
    func invalidate() {
        guard !isInvalidated else { return }
        isInvalidated = true
        stopLeaseLoop()
        if didEnableLiveCamera {
            didEnableLiveCamera = false
            disableLiveCameraBestEffort(invalidating: true)
        }
    }

    // MARK: - Internals

    private var shouldRenewLease: Bool {
        guard isLocal, !isInvalidated, isAppActive, service != nil else { return false }
        return isSessionViewingCamera || (isToolOpen && didEnableLiveCamera)
    }

    private func updateLeaseLoop() {
        if shouldRenewLease {
            startLeaseLoopIfNeeded()
        } else {
            stopLeaseLoop()
        }
    }

    private func startLeaseLoopIfNeeded() {
        guard leaseTask == nil, let service else { return }
        let interval = leaseInterval
        leaseTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(seconds: interval)
                } catch {
                    return
                }
                guard let self, !Task.isCancelled, self.shouldRenewLease else { return }
                _ = try? await service.status(renewLease: true)
            }
        }
    }

    private func stopLeaseLoop() {
        leaseTask?.cancel()
        leaseTask = nil
    }

    private func disableLiveCameraBestEffort(invalidating: Bool) {
        if invalidating, let sendShutdownOnInvalidate {
            // `RemoteDeviceServices.invalidate()` cancels `http` immediately after
            // cleanup callbacks return, so session-end shutdown uses a dedicated
            // 2-second ephemeral request that finishes and invalidates itself.
            sendShutdownOnInvalidate()
            return
        }
        guard let service else { return }
        // Often sent as the app moves to the background: run it under a
        // background-task assertion so it still reaches the device.
        RemoteAudioBackgroundWork.run(named: "Turn off device camera") {
            _ = try? await service.setLive(enabled: false, position: .back, fps: 10, bitrate: 1_500_000)
        }
    }

    private nonisolated static func fireBestEffortDisable(at address: LocalDeviceAddress) {
        guard let url = URL(string: "http://\(address.displayAddress)/v1/cam_live?on=0") else { return }
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 2
        config.timeoutIntervalForResource = 3
        let session = URLSession(configuration: config)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        let task = session.dataTask(with: request) { _, _, _ in
            session.finishTasksAndInvalidate()
        }
        task.resume()
    }
}
