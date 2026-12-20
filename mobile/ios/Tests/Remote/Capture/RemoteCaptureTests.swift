import Combine
import Foundation
import RctlRealtime
import UIKit
import XCTest
@testable import Rctl

@MainActor
final class RemoteCaptureTests: XCTestCase {
    // MARK: - Screenshot orientation tests

    func testScreenshotOrientationRotatesPixelsAccuratelyForAllOrientations() throws {
        // 4x2 asymmetric test image (landscape-unrotated native portrait surface):
        // Left half red, right half blue; top-left specifically red (255,0,0), bottom-right specifically green (0,255,0).
        let rawPNG = try makeQuadrantPNG(width: 4, height: 2)

        // Orientation 1 (0°): preserves original PNG bytes untouched
        let o1 = try RemoteScreenshotOrientation.orientPNGData(rawPNG, deviceOrientation: 1)
        XCTAssertEqual(o1.width, 4)
        XCTAssertEqual(o1.height, 2)
        XCTAssertEqual(o1.pngData, rawPNG)

        // Orientation 2 (180°): same dimensions, top-left becomes what was bottom-right (green)
        let o2 = try RemoteScreenshotOrientation.orientPNGData(rawPNG, deviceOrientation: 2)
        XCTAssertEqual(o2.width, 4)
        XCTAssertEqual(o2.height, 2)
        let o2TopLeft = try sampleRGB(o2.image, x: 0, y: 0)
        XCTAssertGreaterThan(o2TopLeft.g, 200)
        XCTAssertLessThan(o2TopLeft.r, 40)

        // Orientation 4 (90° CW): swaps width & height -> 2x4, old bottom-left (blue) moves to top-left
        let o4 = try RemoteScreenshotOrientation.orientPNGData(rawPNG, deviceOrientation: 4)
        XCTAssertEqual(o4.width, 2)
        XCTAssertEqual(o4.height, 4)
        let o4TopLeft = try sampleRGB(o4.image, x: 0, y: 0)
        XCTAssertGreaterThan(o4TopLeft.b, 200)
        XCTAssertLessThan(o4TopLeft.r, 40)

        // Orientation 3 (270° CW / -90°): swaps width & height -> 2x4, old top-right (yellow) moves to top-left
        let o3 = try RemoteScreenshotOrientation.orientPNGData(rawPNG, deviceOrientation: 3)
        XCTAssertEqual(o3.width, 2)
        XCTAssertEqual(o3.height, 4)
        let o3TopLeft = try sampleRGB(o3.image, x: 0, y: 0)
        XCTAssertGreaterThan(o3TopLeft.r, 200)
        XCTAssertGreaterThan(o3TopLeft.g, 200)
        XCTAssertLessThan(o3TopLeft.b, 40)
    }

    // MARK: - Screenshot capturer gating & fallback tests

    func testScreenshotPrefersFullResOnLANAndFallsBackToDecodedFrameOnFailure() async throws {
        let png = try makeQuadrantPNG(width: 8, height: 12)
        let fallbackImage = try XCTUnwrap(UIImage(data: png))

        // 1. LAN success -> full resolution, rotated using device orientation 4 (90° CW -> 12x8).
        let lanServices = makeServices(isLocal: true, connected: true)
        let capturerOK = RemoteScreenshotCapturer(
            services: lanServices,
            screenshotService: StubScreenshotService(result: .success(png)),
            deviceOrientation: { 4 },
            captureDecodedFrame: { fallbackImage }
        )
        let okOutcome = try await capturerOK.capture()
        guard case let .fullResolution(payload, _) = okOutcome else {
            return XCTFail("Expected fullResolution outcome")
        }
        XCTAssertEqual(payload.pixelWidth, 12)
        XCTAssertEqual(payload.pixelHeight, 8)
        XCTAssertNil(payload.notice)

        // 2. LAN full-res fails -> falls back to decoded frame with notice.
        let capturerFallback = RemoteScreenshotCapturer(
            services: lanServices,
            screenshotService: StubScreenshotService(result: .failure(LocalDeviceAPIError.http(status: 500, message: "capture failed"))),
            deviceOrientation: { 1 },
            captureDecodedFrame: { fallbackImage }
        )
        let fbOutcome = try await capturerFallback.capture()
        guard case let .streamFrame(fbPayload, _, fellBack) = fbOutcome else {
            return XCTFail("Expected streamFrame fallback")
        }
        XCTAssertTrue(fellBack)
        XCTAssertNotNil(fbPayload.notice)
    }

    func testScreenshotOnRelayUsesDecodedFrameDirectlyAndRespectsScopeGate() async throws {
        let png = try makeQuadrantPNG(width: 10, height: 10)
        let frameImage = try XCTUnwrap(UIImage(data: png))

        // Connected Relay with screen.view -> captures decoded frame directly.
        let relayServices = makeServices(isLocal: false, scopes: ["screen.view"], connected: true)
        let relayCapturer = RemoteScreenshotCapturer(
            services: relayServices,
            screenshotService: nil,
            deviceOrientation: { 1 },
            captureDecodedFrame: { frameImage }
        )
        let outcome = try await relayCapturer.capture()
        guard case let .streamFrame(_, _, fellBack) = outcome else {
            return XCTFail("Expected streamFrame on Relay")
        }
        XCTAssertFalse(fellBack)

        // Connected Relay with no decoded frame yet -> throws noDecodedFrame.
        let emptyCapturer = RemoteScreenshotCapturer(
            services: relayServices,
            screenshotService: nil,
            deviceOrientation: { 1 },
            captureDecodedFrame: { nil }
        )
        do {
            _ = try await emptyCapturer.capture()
            XCTFail("Expected noDecodedFrame error")
        } catch let error as RemoteScreenshotCaptureError {
            XCTAssertEqual(error, .noDecodedFrame)
        }

        // Disconnected Relay -> throws unavailable.
        let disconnectedRelay = makeServices(isLocal: false, scopes: ["screen.view"], connected: false)
        let blockedCapturer = RemoteScreenshotCapturer(
            services: disconnectedRelay,
            screenshotService: nil,
            deviceOrientation: { 1 },
            captureDecodedFrame: { frameImage }
        )
        do {
            _ = try await blockedCapturer.capture()
            XCTFail("Expected unavailable error")
        } catch let error as RemoteScreenshotCaptureError {
            XCTAssertEqual(error, .unavailable(.notConnected))
        }
    }

    // MARK: - Clipboard tests

    func testClipboardExplicitPasteboardAccessAndSizeBounds() async throws {
        let spyService = SpyClipboardService(initial: "remote text")
        let fakePasteboard = FakePhonePasteboard(initial: "phone text")
        let services = makeServices(isLocal: true, connected: true)

        let vm = RemoteClipboardViewModel(
            services: services,
            clipboardService: spyService,
            phonePasteboard: fakePasteboard
        )
        defer { vm.cleanup() }

        // Refresh must never read the local phone pasteboard automatically.
        vm.refresh()
        try await Task.sleep(seconds: 0.05)
        XCTAssertEqual(vm.deviceText, "remote text")
        XCTAssertEqual(vm.draftText, "remote text")
        XCTAssertEqual(fakePasteboard.readCount, 0)

        // Copy to phone writes explicitly.
        XCTAssertTrue(vm.copyToPhone())
        XCTAssertEqual(fakePasteboard.stored, "remote text")
        XCTAssertEqual(fakePasteboard.writeCount, 1)

        // Send from phone reads explicitly and posts.
        fakePasteboard.stored = "from phone"
        let sentFromPhone = await vm.sendFromPhone()
        XCTAssertTrue(sentFromPhone)
        XCTAssertEqual(fakePasteboard.readCount, 1)
        let lastSent = await spyService.lastSent
        XCTAssertEqual(lastSent, "from phone")

        // Oversized text rejected locally without calling service.
        let callsBefore = await spyService.sendCount
        vm.draftText = String(repeating: "x", count: LocalDeviceHTTP.maximumClipboardSendBytes + 1)
        XCTAssertTrue(vm.isOverLimit)
        XCTAssertFalse(vm.canSendDraft)
        let oversizedResult = await vm.sendDraft()
        XCTAssertFalse(oversizedResult)
        XCTAssertNotNil(vm.errorMessage)
        let callsAfter = await spyService.sendCount
        XCTAssertEqual(callsAfter, callsBefore)

        // NUL character rejected locally.
        vm.draftText = "bad\0string"
        let nulResult = await vm.sendDraft()
        XCTAssertFalse(nulResult)
        XCTAssertNotNil(vm.errorMessage)
    }

    func testClipboardUnavailableOnRelay() {
        let relayServices = makeServices(isLocal: false, scopes: ["screen.view", "device.control"], connected: true)
        let vm = RemoteClipboardViewModel(
            services: relayServices,
            clipboardService: nil,
            phonePasteboard: FakePhonePasteboard()
        )
        defer { vm.cleanup() }
        XCTAssertEqual(vm.availability, .unavailable(.deviceUpdateRequired("controller.operations_v1")))
        XCTAssertFalse(vm.canSendDraft)
    }

    // MARK: - Quality tests

    func testQualityAppliesPresetsAndTracksDiagnostics() async throws {
        let spy = SpyQualityService()
        let services = makeServices(isLocal: true, connected: true)
        let diagSubject = PassthroughSubject<RctlRealtimeDiagnostics, Never>()
        var initialDiag = RctlRealtimeDiagnostics()
        initialDiag.framesPerSecond = 30
        initialDiag.bitsPerSecond = 2_400_000

        var persistedPreset: DeviceQualityPreset?
        let vm = RemoteQualityViewModel(
            services: services,
            qualityService: spy,
            initialPreset: nil,
            initialDiagnostics: initialDiag,
            diagnosticsUpdates: diagSubject.eraseToAnyPublisher(),
            onAppliedPreset: { persistedPreset = $0 }
        )
        defer { vm.cleanup() }

        XCTAssertEqual(vm.availability, .available)
        XCTAssertEqual(vm.currentScaleText, "Device default")
        XCTAssertEqual(vm.currentFPSText, "30 fps live")

        let ok = await vm.selectPreset(.saver)
        XCTAssertTrue(ok)
        XCTAssertEqual(vm.selectedPreset, .saver)
        XCTAssertEqual(persistedPreset, .saver)
        let applied = await spy.appliedConfigs
        XCTAssertEqual(applied, [DeviceQualityConfig(scale: 0.4, fps: 24, bitrate: 1_200_000)])
        XCTAssertEqual(vm.currentScaleText, "40%")

        var updatedDiag = RctlRealtimeDiagnostics()
        updatedDiag.framesPerSecond = 24
        updatedDiag.bitsPerSecond = 1_100_000
        diagSubject.send(updatedDiag)
        XCTAssertTrue(vm.currentFPSText.contains("24 fps"))
    }

    func testQualityUnavailableOnRelay() {
        let relayServices = makeServices(isLocal: false, scopes: ["screen.view", "device.control"], connected: true)
        let vm = RemoteQualityViewModel(
            services: relayServices,
            qualityService: nil,
            initialPreset: nil,
            initialDiagnostics: RctlRealtimeDiagnostics()
        )
        defer { vm.cleanup() }
        XCTAssertEqual(vm.availability, .unavailable(.deviceUpdateRequired("controller.operations_v1")))
    }

    // MARK: - Test helpers

    private func makeServices(isLocal: Bool, scopes: Set<String>? = nil, connected: Bool) -> RemoteDeviceServices {
        let context = RemoteFeatureContext(
            isLocal: isLocal,
            scopes: isLocal ? nil : scopes,
            deviceFeatures: ["screen.webrtc", "camera.live"],
            channels: connected ? ["control": .open, "state": .open] : [:],
            connected: connected
        )
        return RemoteDeviceServices(
            http: nil,
            realtime: RctlRealtimeSession { _ in },
            deviceName: "Test iPad",
            featureContext: context,
            isDemo: true
        )
    }

    private func makeQuadrantPNG(width: Int, height: Int) throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { ctx in
            let hw = width / 2
            let hh = height / 2
            // Top-left: Red
            UIColor(red: 1, green: 0, blue: 0, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: hw, height: hh))
            // Top-right: Yellow
            UIColor(red: 1, green: 1, blue: 0, alpha: 1).setFill()
            ctx.fill(CGRect(x: hw, y: 0, width: width - hw, height: hh))
            // Bottom-left: Blue
            UIColor(red: 0, green: 0, blue: 1, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: hh, width: hw, height: height - hh))
            // Bottom-right: Green
            UIColor(red: 0, green: 1, blue: 0, alpha: 1).setFill()
            ctx.fill(CGRect(x: hw, y: hh, width: width - hw, height: height - hh))
        }
        return try XCTUnwrap(image.pngData())
    }

    private func sampleRGB(_ image: UIImage, x: Int, y: Int) throws -> (r: UInt8, g: UInt8, b: UInt8) {
        let cg = try XCTUnwrap(image.cgImage)
        var pixel = [UInt8](repeating: 0, count: 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8,
            bytesPerRow: 4, space: colorSpace, bitmapInfo: bitmapInfo
        ) else {
            throw NSError(domain: "RemoteCaptureTests", code: 1)
        }
        ctx.draw(cg, in: CGRect(x: -x, y: -(cg.height - 1 - y), width: cg.width, height: cg.height))
        return (pixel[0], pixel[1], pixel[2])
    }
}

private struct StubScreenshotService: RemoteScreenshotServicing {
    let result: Result<Data, Error>
    func captureFullResolutionPNG() async throws -> Data {
        try result.get()
    }
}

@MainActor
private final class FakePhonePasteboard: RemotePhonePasteboard {
    var stored: String?
    private(set) var readCount = 0
    private(set) var writeCount = 0

    init(initial: String? = nil) {
        stored = initial
    }

    func readString() -> String? {
        readCount += 1
        return stored
    }

    func writeString(_ value: String) {
        writeCount += 1
        stored = value
    }
}

private actor SpyClipboardService: RemoteClipboardServicing {
    private var text: String
    private(set) var lastSent: String?
    private(set) var sendCount = 0

    init(initial: String) {
        text = initial
    }

    func fetchClipboard() async throws -> String {
        text
    }

    func sendClipboard(_ value: String) async throws {
        sendCount += 1
        lastSent = value
        text = value
    }
}

private actor SpyQualityService: RemoteQualityServicing {
    private(set) var appliedConfigs: [DeviceQualityConfig] = []

    func applyQuality(_ config: DeviceQualityConfig) async throws {
        appliedConfigs.append(config)
    }
}
