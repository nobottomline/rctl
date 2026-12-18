import Foundation
import RctlClient
import RctlRealtime
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import Rctl

/// Discard confirmation, camera ownership across a closed sheet, image size
/// limits and per-lens still progress.
@MainActor
final class RemoteCameraSafetyTests: XCTestCase {
    private var host: ModalTestHost?

    override func tearDown() async throws {
        await host?.tearDown()
        host = nil
        RCModalSupport.animationsEnabled = true
    }

    private func makeServices() -> RemoteDeviceServices {
        RemoteDeviceServices(
            http: nil,
            realtime: RctlRealtimeSession { _ in },
            deviceName: "Test iPad",
            featureContext: RemoteFeatureContext(isLocal: true, scopes: nil, deviceFeatures: ["screen.webrtc", "camera.live"],
                                                 channels: ["control": .open, "state": .open], connected: true),
            isDemo: true
        )
    }

    private func wait(_ timeout: TimeInterval = 2, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return false }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return true
    }

    // MARK: Discard confirmation

    func testDiscardAsksFirstAndNamesTheDeviceAndRecording() async throws {
        RCModalSupport.animationsEnabled = false
        let host = try ModalTestHost()
        self.host = host
        let spy = GatedCameraService()
        await spy.setStatus(DeviceCameraStatus(enabled: false, state: .off, position: .back, recording: false,
                                               recordBytes: 2_048_000, recordMilliseconds: 65_000,
                                               recordPath: "/var/mobile/Library/Caches/com.greatlove.rctl/camera-recording.ts"))
        let vm = RemoteCameraViewModel(services: makeServices(), cameraService: spy, leaseController: nil,
                                       currentMedia: .screen, photoSaver: DemoRemotePhotoLibrarySaver(), onSelectMedia: { _ in })
        defer { vm.cleanup() }
        let controller = RemoteCameraViewController(viewModel: vm)
        host.root.addChild(controller)
        host.root.view.addSubview(controller.view)
        controller.didMove(toParent: host.root)
        vm.onAppear()
        let ready = await wait { vm.hasFinishedRecording }
        XCTAssertTrue(ready)

        controller.confirmDiscardRecording()
        let shown = await wait { host.root.presentedViewController is RCDialogViewController }
        XCTAssertTrue(shown, "Discard opens a confirmation instead of deleting")
        let request = try XCTUnwrap(RCModalQueue.shared.active as? RCDialogRequest)
        XCTAssertEqual(request.content.title, "Delete the recording on Test iPad?")
        XCTAssertEqual(request.content.message, "1:05 · \(ByteCountFormatter.string(fromByteCount: 2_048_000, countStyle: .file)). The file is removed from the device.")
        XCTAssertEqual(request.content.tone, .danger)
        let discardsBeforeAnswer = await spy.discardCount
        XCTAssertEqual(discardsBeforeAnswer, 0)

        // Cancel keeps the recording.
        request.choose(try XCTUnwrap(request.cancelIndex))
        _ = await wait { RCModalQueue.shared.isIdle }
        let discardsAfterCancel = await spy.discardCount
        XCTAssertEqual(discardsAfterCancel, 0)

        controller.confirmDiscardRecording()
        _ = await wait { host.root.presentedViewController is RCDialogViewController }
        let second = try XCTUnwrap(RCModalQueue.shared.active as? RCDialogRequest)
        let destructive = try XCTUnwrap(second.content.actions.firstIndex { $0.style == .destructive })
        second.choose(destructive)
        let discarded = await wait { !vm.hasFinishedRecording }
        XCTAssertTrue(discarded)
        let discards = await spy.discardCount
        XCTAssertEqual(discards, 1)
        controller.willMove(toParent: nil)
        controller.view.removeFromSuperview()
        controller.removeFromParent()
    }

    // MARK: Ownership after the sheet closed

    func testCameraTurnedOnAfterTheSheetClosedIsTurnedOffAgain() async throws {
        let spy = GatedCameraService()
        await spy.holdEnable(true)
        let lease = RemoteCameraLeaseController(isLocal: true, service: spy, leaseInterval: 5)
        defer { lease.invalidate() }
        let vm = RemoteCameraViewModel(services: makeServices(), cameraService: spy, leaseController: lease,
                                       currentMedia: .screen, photoSaver: DemoRemotePhotoLibrarySaver(), onSelectMedia: { _ in })
        vm.onAppear()
        vm.toggleLiveCamera()
        let sent = await wait(3) { vm.isBusy }
        XCTAssertTrue(sent)
        _ = await spy.waitForEnableRequest()

        // The sheet closes while `cam_live?on=1` is in flight; the device
        // still turns the camera on.
        vm.cleanup()
        await spy.holdEnable(false)
        let turnedOff = await wait {
            false == lease.didEnableLiveCamera && lease.isRenewingLease == false
        }
        XCTAssertTrue(turnedOff)
        let disabled = await waitAsync { await spy.disableCount == 1 }
        XCTAssertTrue(disabled, "a camera nobody watches is turned off")
    }

    func testOwnershipRulesOfTheLeaseController() async throws {
        // Tool closed and the session is not showing the camera.
        let spy = GatedCameraService()
        let lease = RemoteCameraLeaseController(isLocal: true, service: spy, leaseInterval: 5)
        lease.setToolOpen(false)
        lease.setOwnedLiveCamera(true)
        XCTAssertFalse(lease.didEnableLiveCamera)
        let disabledAfterClose = await waitAsync { await spy.disableCount == 1 }
        XCTAssertTrue(disabledAfterClose)

        // Tool open: ownership is kept.
        lease.setToolOpen(true)
        lease.setOwnedLiveCamera(true)
        XCTAssertTrue(lease.didEnableLiveCamera)

        // A start cancelled without a reply turns the camera back off.
        lease.abandonLiveCameraStart()
        XCTAssertFalse(lease.didEnableLiveCamera)
        let disabledAfterAbandon = await waitAsync { await spy.disableCount == 2 }
        XCTAssertTrue(disabledAfterAbandon)
        lease.invalidate()

        // After the session ended, a late reply uses the session-end shutdown.
        let shutdowns = LockedInt()
        let ended = RemoteCameraLeaseController(isLocal: true, service: spy, leaseInterval: 5,
                                                sendShutdownOnInvalidate: { shutdowns.increment() })
        ended.invalidate()
        ended.setOwnedLiveCamera(true)
        XCTAssertEqual(shutdowns.value, 1)
    }

    // MARK: Image size limits

    func testImagesClaimingAHugeCanvasAreRefusedBeforeDecoding() throws {
        let huge = Self.image(width: 9_000, height: 1)
        XCTAssertThrowsError(try RemoteImageLimits.validate(huge)) { error in
            XCTAssertEqual(error as? RemoteImageLimits.Failure, .tooLarge(width: 9_000, height: 1))
        }
        XCTAssertThrowsError(try RemoteScreenshotOrientation.orientPNGData(huge, deviceOrientation: 1))
        // The largest iPad screen fits.
        let ipad = Self.image(width: 2_732, height: 2)
        XCTAssertEqual(RemoteImageLimits.pixelSize(of: ipad)?.width, 2_732)
        XCTAssertNoThrow(try RemoteImageLimits.validate(ipad))
        XCTAssertThrowsError(try RemoteImageLimits.validate(Data("not an image".utf8)))
    }

    func testCameraStillWithAHugeCanvasIsRefused() async {
        let spy = GatedCameraService()
        await spy.setStill(Self.image(width: 12_000, height: 1, type: .jpeg))
        let vm = RemoteCameraViewModel(services: makeServices(), cameraService: spy, leaseController: nil,
                                       currentMedia: .screen, photoSaver: DemoRemotePhotoLibrarySaver(), onSelectMedia: { _ in })
        defer { vm.cleanup() }
        let result = await vm.captureStill(position: .back)
        XCTAssertNil(result)
        XCTAssertEqual(vm.errorMessage, RemoteImageLimits.Failure.tooLarge(width: 12_000, height: 1).localizedDescription)
    }

    // MARK: Still progress per lens

    func testStillProgressBelongsToTheLensBeingCaptured() async {
        let spy = GatedCameraService()
        await spy.holdStill(true)
        let vm = RemoteCameraViewModel(services: makeServices(), cameraService: spy, leaseController: nil,
                                       currentMedia: .screen, photoSaver: DemoRemotePhotoLibrarySaver(), onSelectMedia: { _ in })
        defer { vm.cleanup() }
        let capture = Task { await vm.captureStill(position: .front) }
        let capturing = await wait { vm.capturingStillPosition == .front }
        XCTAssertTrue(capturing)
        await spy.holdStill(false)
        _ = await capture.value
        XCTAssertNil(vm.capturingStillPosition)
    }

    // MARK: Helpers

    private func waitAsync(_ timeout: TimeInterval = 2, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !(await condition()) {
            if Date() > deadline { return false }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return true
    }

    /// A real image of `width` × `height`. A long thin strip keeps the
    /// bitmap tiny while its honest header exceeds the side limit.
    static func image(width: Int, height: Int, type: UTType = .png) -> Data {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(UIColor.gray.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let output = NSMutableData()
        let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return output as Data
    }
}

private final class LockedInt: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

private actor GatedCameraService: RemoteCameraServicing {
    private var current = DeviceCameraStatus(enabled: false, state: .off, position: .back)
    private var enableHeld = false
    private var stillHeld = false
    private var still = Data([0xFF, 0xD8, 0xFF, 0xD9])
    private var enableRequests = 0
    private(set) var disableCount = 0
    private(set) var discardCount = 0

    func setStatus(_ status: DeviceCameraStatus) { current = status }
    func holdEnable(_ held: Bool) { enableHeld = held }
    func holdStill(_ held: Bool) { stillHeld = held }
    func setStill(_ data: Data) { still = data }

    func waitForEnableRequest() async -> Bool {
        for _ in 0..<300 where enableRequests == 0 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return enableRequests > 0
    }

    func status(renewLease: Bool) async throws -> DeviceCameraStatus { current }

    /// A held enable ignores cancellation: the device answers late.
    func setLive(enabled: Bool, position: DeviceCameraPosition, fps: Int, bitrate: Int) async throws -> DeviceCameraStatus {
        if enabled {
            enableRequests += 1
            while enableHeld { try? await Task.sleep(nanoseconds: 10_000_000) }
        } else {
            disableCount += 1
        }
        current = DeviceCameraStatus(enabled: enabled, state: enabled ? .live : .off, position: position)
        return current
    }

    func setRecording(_ enabled: Bool) async throws -> DeviceCameraStatus { current }

    func discardRecording() async throws -> DeviceCameraStatus {
        discardCount += 1
        current = DeviceCameraStatus(enabled: current.enabled, state: current.state, position: current.position)
        return current
    }

    func captureStill(position: DeviceCameraPosition) async throws -> Data {
        while stillHeld { try? await Task.sleep(nanoseconds: 10_000_000) }
        return still
    }

    func downloadRecording(remotePath: String, to destination: URL,
                           progress: (@Sendable (Int64, Int64?) -> Void)?) async throws -> Int64 { 0 }
}
