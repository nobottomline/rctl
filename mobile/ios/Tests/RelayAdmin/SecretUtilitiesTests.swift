import CoreImage
import UIKit
import XCTest
@testable import Rctl

/// Secret handling: local-only expiring copies, private share files that are
/// cleaned up, crisp QR codes, the snapshot shield and the owner prompt.
@MainActor
final class SecretUtilitiesTests: XCTestCase {
    private final class RecordingPasteboard: SecretPasteboardWriting {
        var items: [[String: Any]] = []
        var options: [UIPasteboard.OptionsKey: Any] = [:]
        func setItems(_ items: [[String: Any]], options: [UIPasteboard.OptionsKey: Any]) {
            self.items = items
            self.options = options
        }
    }

    func testSecretCopiesStayLocalAndExpire() throws {
        let pasteboard = RecordingPasteboard()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        SecretPasteboard.copy("RELAY_URL=wss://relay.example\nENROLL_TOKEN=demo", expiresAfter: 90, to: pasteboard, now: now)
        XCTAssertEqual(pasteboard.items.first?[SecretPasteboard.plainTextType] as? String, "RELAY_URL=wss://relay.example\nENROLL_TOKEN=demo")
        XCTAssertEqual(pasteboard.options[.localOnly] as? Bool, true, "Never sent to Universal Clipboard")
        XCTAssertEqual(pasteboard.options[.expirationDate] as? Date, now.addingTimeInterval(90))
    }

    func testShareFilesAreProtectedAndRemoved() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rctl-share-test-\(UUID().uuidString)", isDirectory: true)
        let files = TemporaryShareFiles(root: root)
        defer { files.sweep() }
        var file = try files.makeFile(named: "download.part")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.url.path))
        XCTAssertEqual(file.url.deletingLastPathComponent(), file.directory)
        let values = try file.directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
#if !targetEnvironment(simulator)
        // The simulator has no data protection classes; devices report the class set.
        let attributes = try FileManager.default.attributesOfItem(atPath: file.url.path)
        XCTAssertEqual(attributes[.protectionKey] as? FileProtectionType, .complete)
#endif

        try Data("package".utf8).write(to: file.url)
        file = try files.rename(file, to: "rctl-device.deb")
        XCTAssertEqual(file.url.lastPathComponent, "rctl-device.deb")
        files.remove(file)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.directory.path), "The whole private directory goes")

        let leftover = try files.makeFile(named: "leftover.deb")
        files.sweep()
        XCTAssertFalse(FileManager.default.fileExists(atPath: leftover.url.path), "Launch sweeps files from an interrupted share")
    }

    func testQRCodesAreCrispWithAQuietZone() throws {
        let payload = Data(#"{"v":1,"origin":"https://relay.example","pairing_id":"pair_demo"}"#.utf8)
        let modules = try XCTUnwrap(QRCodeRenderer.moduleImage(for: payload))
        XCTAssertEqual(modules.width, modules.height)
        XCTAssertEqual((modules.width - 17) % 4, 0, "A QR symbol is 17 + 4 × version modules wide, with no margin")
        let image = try XCTUnwrap(QRCodeRenderer.image(for: payload, side: 240, scale: 2))
        let cgImage = try XCTUnwrap(image.cgImage)
        let pixels = try PixelBuffer(cgImage)
        let quietZone = cgImage.width / (modules.width + QRCodeRenderer.quietZoneModules * 2) * QRCodeRenderer.quietZoneModules
        XCTAssertTrue(pixels.isWhite(x: 1, y: 1), "The plate is white")
        XCTAssertTrue(pixels.isWhite(x: quietZone - 1, y: quietZone - 1), "The quiet zone is white")
        XCTAssertTrue(pixels.isBlack(x: quietZone + 1, y: quietZone + 1), "The finder pattern starts right after it")
        XCTAssertTrue(pixels.onlyBlackAndWhite, "Nearest-neighbour scaling leaves no grey edges")
        XCTAssertLessThanOrEqual(image.size.width, 240)
        let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
        let decoded = detector?.features(in: CIImage(cgImage: cgImage)).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
        XCTAssertEqual(decoded?.first, String(decoding: payload, as: UTF8.self), "The rendered code scans back to the payload")
    }

    func testTheSnapshotShieldCoversOnlyWhileInactive() throws {
        let host = PrimitiveTestHost()
        defer { host.tearDown() }
        let secret = UIView(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
        host.add(secret)
        let shield = SecretSnapshotShield(protecting: secret)
        shield.sceneWillDeactivate(nil)
        XCTAssertTrue(shield.isCovering)
        XCTAssertTrue(host.window.subviews.contains { $0.accessibilityLabel == "Hidden while rctl is inactive" })
        shield.sceneDidActivate(nil)
        XCTAssertFalse(shield.isCovering)
        shield.invalidate()
        shield.sceneWillDeactivate(nil)
        XCTAssertFalse(shield.isCovering, "An invalidated shield no longer acts")
    }

    func testOwnerPromptResults() {
        func error(_ code: LAErrorCodeValue) -> NSError { NSError(domain: "com.apple.LocalAuthentication", code: code.rawValue) }
        XCTAssertEqual(LocalDeviceOwnerAuthentication.result(for: error(.passcodeNotSet)), .authorized, "No passcode: the gate adds nothing")
        XCTAssertEqual(LocalDeviceOwnerAuthentication.result(for: error(.userCancel)), .cancelled)
        XCTAssertEqual(LocalDeviceOwnerAuthentication.result(for: error(.systemCancel)), .cancelled)
        guard case .failed = LocalDeviceOwnerAuthentication.result(for: error(.authenticationFailed)) else {
            return XCTFail("A failed check explains itself")
        }
    }
}

/// LocalAuthentication codes used above, without importing the framework into tests.
private enum LAErrorCodeValue: Int {
    case authenticationFailed = -1
    case userCancel = -2
    case systemCancel = -4
    case passcodeNotSet = -5
}

/// RGBA pixels of a rendered image.
private struct PixelBuffer {
    let width: Int
    let height: Int
    private let bytes: [UInt8]

    init(_ image: CGImage) throws {
        width = image.width
        height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw CocoaError(.featureUnsupported)
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        self.bytes = bytes
    }

    private func value(x: Int, y: Int) -> UInt8 { bytes[(y * width + x) * 4] }
    func isWhite(x: Int, y: Int) -> Bool { value(x: x, y: y) > 250 }
    func isBlack(x: Int, y: Int) -> Bool { value(x: x, y: y) < 5 }
    var onlyBlackAndWhite: Bool {
        stride(from: 0, to: bytes.count, by: 4).allSatisfy { bytes[$0] < 5 || bytes[$0] > 250 }
    }
}
