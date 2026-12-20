import Foundation
import RctlClient
import RctlRealtime
import UIKit
import XCTest
@testable import Rctl

@MainActor
final class RemoteCameraTests: XCTestCase {
    // MARK: - Lease controller tests

    func testLeaseStartsOnLANCameraAndStopsWhenLeavingCamera() async throws {
        let spy = SpyCameraService()
        let lease = RemoteCameraLeaseController(isLocal: true, service: spy, leaseInterval: 0.05)
        defer { lease.invalidate() }

        XCTAssertFalse(lease.isRenewingLease)
        lease.setSessionMedia(.camera)
        XCTAssertTrue(lease.isRenewingLease)

        try await Task.sleep(seconds: 0.16)
        let renewCountWhileViewing = await spy.renewLeaseCallCount
        XCTAssertGreaterThanOrEqual(renewCountWhileViewing, 2)

        lease.setSessionMedia(.screen)
        XCTAssertFalse(lease.isRenewingLease)

        let countAtStop = await spy.renewLeaseCallCount
        try await Task.sleep(seconds: 0.12)
        let countAfterStop = await spy.renewLeaseCallCount
        XCTAssertEqual(countAfterStop, countAtStop, "Lease timer must stop renewing after leaving camera")
    }

    func testLeaseNeverRunsOnRelay() async throws {
        let spy = SpyCameraService()
        let lease = RemoteCameraLeaseController(isLocal: false, service: spy, leaseInterval: 0.05)
        defer { lease.invalidate() }

        lease.setSessionMedia(.camera)
        XCTAssertFalse(lease.isRenewingLease)
        try await Task.sleep(seconds: 0.12)
        let renewCount = await spy.renewLeaseCallCount
        XCTAssertEqual(renewCount, 0)
    }

    func testOwnedLiveCameraTurnsOffOnScreenSwitchBackgroundAndInvalidate() async throws {
        // 1. Leaving camera back to screen turns live camera off if we enabled it.
        let spy1 = SpyCameraService()
        let lease1 = RemoteCameraLeaseController(isLocal: true, service: spy1, leaseInterval: 0.5)
        lease1.setSessionMedia(.camera)
        lease1.setOwnedLiveCamera(true)
        lease1.setSessionMedia(.screen)
        try await Task.sleep(seconds: 0.06)
        let disables1 = await spy1.disableLiveCallCount
        XCTAssertEqual(disables1, 1)
        lease1.invalidate()

        // 2. Backgrounding stops lease and turns live camera off.
        let spy2 = SpyCameraService()
        let lease2 = RemoteCameraLeaseController(isLocal: true, service: spy2, leaseInterval: 0.5)
        lease2.setSessionMedia(.camera)
        lease2.setOwnedLiveCamera(true)
        lease2.setAppActive(false)
        XCTAssertFalse(lease2.isRenewingLease)
        try await Task.sleep(seconds: 0.06)
        let disables2 = await spy2.disableLiveCallCount
        XCTAssertEqual(disables2, 1)
        lease2.invalidate()

        // 3. Session invalidation fires the dedicated session-end shutdown hook.
        let spy3 = SpyCameraService()
        let shutdownFlag = LockedCounter()
        let lease3 = RemoteCameraLeaseController(
            isLocal: true,
            service: spy3,
            leaseInterval: 0.5,
            sendShutdownOnInvalidate: { shutdownFlag.increment() }
        )
        lease3.setSessionMedia(.camera)
        lease3.setOwnedLiveCamera(true)
        lease3.invalidate()
        XCTAssertFalse(lease3.isRenewingLease)
        XCTAssertEqual(shutdownFlag.value, 1)
    }

    // MARK: - Camera view model tests

    func testRelayGatingAllowsWatchCameraOnlyAndBlocksLanFeatures() {
        let relayContext = RemoteFeatureContext(
            isLocal: false,
            scopes: ["screen.view", "camera"],
            deviceFeatures: ["screen.webrtc", "camera.live"],
            channels: ["control": .open, "state": .open],
            connected: true
        )
        let services = RemoteDeviceServices(
            http: nil,
            realtime: RctlRealtimeSession { _ in },
            deviceName: "Relay iPad",
            featureContext: relayContext
        )
        var switchedMedia: [ControllerMediaRole] = []
        let vm = RemoteCameraViewModel(
            services: services,
            cameraService: nil,
            leaseController: nil,
            currentMedia: .screen,
            photoSaver: DemoRemotePhotoLibrarySaver(),
            onSelectMedia: { switchedMedia.append($0) }
        )
        defer { vm.cleanup() }

        XCTAssertEqual(vm.liveAvailability, .available)
        XCTAssertEqual(vm.switchAvailability, .unavailable(.deviceUpdateRequired("controller.operations_v1")))
        XCTAssertEqual(vm.recordingAvailability, .unavailable(.deviceUpdateRequired("controller.operations_v1")), "No operations channel on this device")
        XCTAssertEqual(vm.stillAvailability, .unavailable(.deviceUpdateRequired("controller.operations_v1")))
        XCTAssertFalse(vm.isLocalCameraControlAvailable)

        vm.toggleLiveCamera()
        XCTAssertEqual(switchedMedia, [.camera])
        XCTAssertEqual(vm.currentMedia, .camera)

        vm.toggleLiveCamera()
        XCTAssertEqual(switchedMedia, [.camera, .screen])
        XCTAssertEqual(vm.currentMedia, .screen)
    }

    func testRecordingPollingRunsOnlyWhileVisibleAndRecording() async throws {
        let spy = SpyCameraService()
        await spy.setCurrentStatus(DeviceCameraStatus(
            enabled: true,
            state: .live,
            position: .back,
            recording: true,
            recordBytes: 1024,
            recordMilliseconds: 1000,
            recordPath: "/var/mobile/Library/Caches/com.greatlove.rctl/camera-recording.ts"
        ))

        let services = makeLocalServices()
        let vm = RemoteCameraViewModel(
            services: services,
            cameraService: spy,
            leaseController: nil,
            currentMedia: .camera,
            photoSaver: DemoRemotePhotoLibrarySaver(),
            pollInterval: 0.05,
            onSelectMedia: { _ in }
        )
        defer { vm.cleanup() }

        vm.onAppear()
        try await Task.sleep(seconds: 0.18)
        let countWhileVisible = await spy.statusCallCount
        XCTAssertGreaterThanOrEqual(countWhileVisible, 2)

        vm.onDisappear()
        let countAtHide = await spy.statusCallCount
        try await Task.sleep(seconds: 0.14)
        let countAfterHide = await spy.statusCallCount
        XCTAssertEqual(countAfterHide, countAtHide, "Recording poll must stop when sheet disappears")
    }

    func testRecordingExportRemuxSuccessAndRawTSFallback() async throws {
        let spy = SpyCameraService()
        await spy.setCurrentStatus(DeviceCameraStatus(
            enabled: false,
            state: .off,
            position: .back,
            recording: false,
            recordBytes: 2048,
            recordMilliseconds: 3000,
            recordPath: "/var/mobile/Library/Caches/com.greatlove.rctl/camera-recording.ts"
        ))

        let shareDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rctl-cam-vm-tests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: shareDir) }

        // 1. Remux succeeds -> MP4 returned, temp .ts removed.
        let services1 = makeLocalServices()
        let vmSuccess = RemoteCameraViewModel(
            services: services1,
            cameraService: spy,
            leaseController: nil,
            currentMedia: .screen,
            photoSaver: DemoRemotePhotoLibrarySaver(),
            shareFiles: TemporaryShareFiles(root: shareDir.appendingPathComponent("ok")),
            remux: { _, outputURL in
                try Data([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70]).write(to: outputURL)
                return MpegTsRemuxResult(frameCount: 10, durationSeconds: 1.0, width: 640, height: 480, outputBytes: 8)
            },
            onSelectMedia: { _ in }
        )
        vmSuccess.onAppear()
        try await Task.sleep(seconds: 0.05)

        let exportedMP4 = await vmSuccess.prepareRecordingExport()
        guard case let .mp4(mp4File, _, frames) = exportedMP4 else {
            return XCTFail("Expected .mp4 export result, got \(String(describing: exportedMP4))")
        }
        XCTAssertEqual(frames, 10)
        XCTAssertEqual(mp4File.url.pathExtension, "mp4")
        XCTAssertTrue(FileManager.default.fileExists(atPath: mp4File.url.path))
        vmSuccess.cleanup()
        XCTAssertFalse(FileManager.default.fileExists(atPath: mp4File.url.path), "Cleanup must remove exported temp files")

        // 2. Remux fails -> original .ts kept as fallback with clear notice.
        let services2 = makeLocalServices()
        let vmFallback = RemoteCameraViewModel(
            services: services2,
            cameraService: spy,
            leaseController: nil,
            currentMedia: .screen,
            photoSaver: DemoRemotePhotoLibrarySaver(),
            shareFiles: TemporaryShareFiles(root: shareDir.appendingPathComponent("fallback")),
            remux: { _, _ in
                throw MpegTsRemuxError.noDecodableFrames
            },
            onSelectMedia: { _ in }
        )
        vmFallback.onAppear()
        try await Task.sleep(seconds: 0.05)

        let exportedFallback = await vmFallback.prepareRecordingExport()
        guard case let .rawTSFallback(tsFile, _, _) = exportedFallback else {
            return XCTFail("Expected .rawTSFallback, got \(String(describing: exportedFallback))")
        }
        XCTAssertEqual(tsFile.url.pathExtension, "ts")
        XCTAssertTrue(FileManager.default.fileExists(atPath: tsFile.url.path))
        XCTAssertNotNil(vmFallback.noticeMessage)
        vmFallback.cleanup()
        XCTAssertFalse(FileManager.default.fileExists(atPath: tsFile.url.path))
    }

    func testStillCaptureConflict409ProducesClearErrorMessage() async throws {
        let spy = SpyCameraService()
        await spy.setStillError(DeviceCameraError.liveCameraActiveForStill)
        let services = makeLocalServices()
        let vm = RemoteCameraViewModel(
            services: services,
            cameraService: spy,
            leaseController: nil,
            currentMedia: .camera,
            photoSaver: DemoRemotePhotoLibrarySaver(),
            onSelectMedia: { _ in }
        )
        defer { vm.cleanup() }

        let result = await vm.captureStill(position: .back)
        XCTAssertNil(result)
        XCTAssertEqual(vm.errorMessage, "Stop live camera before taking a still photo.")
    }

    // MARK: - Helpers

    private func makeLocalServices() -> RemoteDeviceServices {
        let context = RemoteFeatureContext(
            isLocal: true,
            scopes: nil,
            deviceFeatures: ["screen.webrtc", "camera.live"],
            channels: ["control": .open, "state": .open],
            connected: true
        )
        return RemoteDeviceServices(
            http: nil,
            realtime: RctlRealtimeSession { _ in },
            deviceName: "Test iPad",
            featureContext: context,
            isDemo: true
        )
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

private actor SpyCameraService: RemoteCameraServicing {
    private var current = DeviceCameraStatus(enabled: false, state: .off, position: .back)
    private var stillError: Error?
    private(set) var statusCallCount = 0
    private(set) var renewLeaseCallCount = 0
    private(set) var disableLiveCallCount = 0

    func setCurrentStatus(_ status: DeviceCameraStatus) {
        current = status
    }

    func setStillError(_ error: Error?) {
        stillError = error
    }

    func status(renewLease: Bool) async throws -> DeviceCameraStatus {
        statusCallCount += 1
        if renewLease { renewLeaseCallCount += 1 }
        return current
    }

    func setLive(enabled: Bool, position: DeviceCameraPosition, fps: Int, bitrate: Int) async throws -> DeviceCameraStatus {
        if !enabled { disableLiveCallCount += 1 }
        current = DeviceCameraStatus(
            enabled: enabled,
            state: enabled ? .live : .off,
            position: position,
            fps: fps,
            bitrate: bitrate,
            recording: enabled ? current.recording : false,
            recordBytes: current.recordBytes,
            recordMilliseconds: current.recordMilliseconds,
            recordPath: current.recordPath
        )
        return current
    }

    func setRecording(_ enabled: Bool) async throws -> DeviceCameraStatus {
        current = DeviceCameraStatus(
            enabled: current.enabled,
            state: current.state,
            position: current.position,
            recording: enabled,
            recordBytes: enabled ? 0 : 2048,
            recordMilliseconds: enabled ? 0 : 3000,
            recordPath: "/var/mobile/Library/Caches/com.greatlove.rctl/camera-recording.ts"
        )
        return current
    }

    func discardRecording() async throws -> DeviceCameraStatus {
        current = DeviceCameraStatus(enabled: current.enabled, state: current.state, position: current.position)
        return current
    }

    func captureStill(position: DeviceCameraPosition) async throws -> Data {
        if let stillError { throw stillError }
        return Data([0xFF, 0xD8, 0xFF, 0xD9])
    }

    func downloadRecording(
        remotePath: String,
        to destination: URL,
        progress: (@Sendable (Int64, Int64?) -> Void)?
    ) async throws -> Int64 {
        let data = Data(repeating: 0x47, count: 188)
        try data.write(to: destination)
        progress?(188, 188)
        return 188
    }
}
