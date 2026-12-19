import RctlProtocol
import RctlRealtime
import XCTest
@testable import Rctl

/// Saving a camera recording: over the relay it is this controller's own
/// recording (`capture.download`, no device path); on both paths the
/// download ends with its caller and when the app leaves the foreground.
@MainActor
final class RemoteCameraExportTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("rctl-camera-export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private static let remuxStub: RemoteCameraViewModel.RemuxHandler = { _, output in
        try Data([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70]).write(to: output)
        return MpegTsRemuxResult(frameCount: 4, durationSeconds: 1, width: 64, height: 64, outputBytes: 8)
    }

    private func files(in folder: String) -> [String] {
        let root = directory.appendingPathComponent(folder)
        let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        return (enumerator?.allObjects as? [URL] ?? []).filter { !$0.hasDirectoryPath }.map(\.lastPathComponent)
    }

    func testARelayRecordingIsSavedWithoutADevicePath() async throws {
        let (operations, transfers, device) = RemoteFakeTransferDevice.make { request in
            guard request.op == "camera.live.status" else { return nil }
            return #"{"enabled":true,"state":"live","position":"back","recording":false,"record_ms":4000,"record_bytes":752,"controlled":true,"available":true,"recording_owned":true}"#
        }
        device.setObject(Data(repeating: 0x47, count: 752), for: "capture:camera")
        var context = RemoteRelayTestContext.transferRelay(showsCamera: false)
        context.deviceFeatures?.insert(RemoteFeatureContext.controllerIdentityFeature)
        context.relayFeatures = [RemoteFeatureContext.controllerIdentityFeature]
        let services = RemoteRelayTestContext.transferServices(operations, transfers, context: context)
        XCTAssertEqual(services.availability(of: .cameraRecordingExport), .available)
        let vm = RemoteCameraViewModel(
            services: services, cameraService: RelayRemoteCameraService(operations: operations, transfers: transfers),
            leaseController: nil, currentMedia: .screen, photoSaver: DemoRemotePhotoLibrarySaver(),
            shareFiles: TemporaryShareFiles(root: directory.appendingPathComponent("relay")), remux: Self.remuxStub,
            onSelectMedia: { _ in }
        )
        defer { vm.cleanup() }
        vm.onAppear()
        try await waitUntil { vm.status != nil }
        XCTAssertNil(vm.status?.recordPath, "A relay status names no device path")
        XCTAssertTrue(vm.hasFinishedRecording)
        let exported = await vm.prepareRecordingExport()
        guard case .mp4? = exported else { return XCTFail("Expected an MP4, got \(String(describing: exported))") }
        let download = try XCTUnwrap(device.requests.first { $0.op == "capture.download" })
        XCTAssertEqual(download.args["kind"] as? String, "camera")
        XCTAssertNil(download.args["path"])
    }

    func testTheExportEndsWithItsCaller() async throws {
        let service = StallingCameraService()
        let vm = makeLANModel(service, folder: "caller")
        defer { vm.cleanup() }
        vm.onAppear()
        try await waitUntil { vm.status != nil }
        let task = Task { await vm.prepareRecordingExport() }
        try await waitUntil { vm.isExportingRecording && service.downloading }
        task.cancel()
        let result = await task.value
        XCTAssertNil(result)
        try await waitUntil { !vm.isExportingRecording }
        XCTAssertTrue(service.wasCancelled, "The download itself was cancelled")
        XCTAssertEqual(files(in: "caller"), [], "Partial files are deleted")
    }

    func testTheExportStopsWhenTheAppLeavesTheForeground() async throws {
        let service = StallingCameraService()
        let vm = makeLANModel(service, folder: "background")
        defer { vm.cleanup() }
        vm.onAppear()
        try await waitUntil { vm.status != nil }
        let task = Task { await vm.prepareRecordingExport() }
        try await waitUntil { vm.isExportingRecording && service.downloading }
        vm.setAppActive(false)
        let result = await task.value
        XCTAssertNil(result)
        XCTAssertFalse(vm.isExportingRecording)
        XCTAssertTrue(service.wasCancelled)
        XCTAssertEqual(files(in: "background"), [])
    }

    private func makeLANModel(_ service: StallingCameraService, folder: String) -> RemoteCameraViewModel {
        let context = RemoteFeatureContext(isLocal: true, scopes: nil, deviceFeatures: ["screen.webrtc", "camera.live"],
                                           channels: ["control": .open, "state": .open], connected: true)
        let services = RemoteDeviceServices(http: nil, realtime: RctlRealtimeSession { _ in }, deviceName: "Test iPad",
                                            featureContext: context, isDemo: true)
        retained.append(services)
        return RemoteCameraViewModel(
            services: services, cameraService: service, leaseController: nil, currentMedia: .screen,
            photoSaver: DemoRemotePhotoLibrarySaver(), shareFiles: TemporaryShareFiles(root: directory.appendingPathComponent(folder)),
            remux: Self.remuxStub, onSelectMedia: { _ in }
        )
    }

    private var retained: [AnyObject] = []

    private func waitUntil(timeout: TimeInterval = 3, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { throw CocoaError(.userCancelled) }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}

/// A LAN camera whose recording download never finishes on its own.
private final class StallingCameraService: RemoteCameraServicing, @unchecked Sendable {
    private let lock = NSLock()
    private var isDownloading = false
    private var cancelled = false

    var downloading: Bool { lock.withLock { isDownloading } }
    var wasCancelled: Bool { lock.withLock { cancelled } }

    func status(renewLease: Bool) async throws -> DeviceCameraStatus {
        DeviceCameraStatus(enabled: false, state: .off, position: .back, recording: false, recordBytes: 4_096,
                           recordMilliseconds: 2_000, recordPath: "/var/mobile/Library/Caches/com.greatlove.rctl/camera-recording.ts")
    }

    func setLive(enabled: Bool, position: DeviceCameraPosition, fps: Int, bitrate: Int) async throws -> DeviceCameraStatus {
        try await status(renewLease: false)
    }

    func setRecording(_ enabled: Bool) async throws -> DeviceCameraStatus { try await status(renewLease: false) }
    func discardRecording() async throws -> DeviceCameraStatus { try await status(renewLease: false) }
    func captureStill(position: DeviceCameraPosition) async throws -> Data { Data() }

    func downloadRecording(remotePath: String, to destination: URL,
                           progress: (@Sendable (Int64, Int64?) -> Void)?) async throws -> Int64 {
        lock.withLock { isDownloading = true }
        do {
            try await Task.sleep(nanoseconds: 30_000_000_000)
        } catch {
            lock.withLock { cancelled = true }
            throw error
        }
        return 0
    }
}
