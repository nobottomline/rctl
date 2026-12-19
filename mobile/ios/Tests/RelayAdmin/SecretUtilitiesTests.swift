import CoreImage
import LocalAuthentication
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

    private func makeShareRoot() -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rctl-share-test-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func testShareFilesAreProtectedAndRemoved() throws {
        let root = makeShareRoot()
        let files = TemporaryShareFiles(root: root)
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

        let permissions = try FileManager.default.attributesOfItem(atPath: try files.makeFile(named: "owner.deb").url.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.int16Value, 0o600, "Files are owner read/write only")
        let directoryPermissions = try FileManager.default.attributesOfItem(atPath: root.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(directoryPermissions?.int16Value, 0o700)
    }

    /// The launch sweep removes what an earlier run left, never a file this
    /// run already created (a share that started right after launch).
    func testTheSweepRemovesOnlyAnEarlierRunsFiles() throws {
        let root = makeShareRoot()
        let earlierRun = TemporaryShareFiles(root: root)
        let leftover = try earlierRun.makeFile(named: "leftover.deb")
        Thread.sleep(forTimeInterval: 0.02)
        let thisRun = TemporaryShareFiles(root: root)
        let fresh = try thisRun.makeFile(named: "fresh.deb")
        thisRun.sweep()
        XCTAssertFalse(FileManager.default.fileExists(atPath: leftover.directory.path), "Launch sweeps files from an interrupted share")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.url.path), "A file this run made survives the sweep")
    }

    func testShareFileNamesAreOnePlainComponent() throws {
        let files = TemporaryShareFiles(root: makeShareRoot())
        for name in ["", ".", "..", "../escape.deb", "dir/name.deb", "back\\slash.deb", "nul\u{0}.deb", "line\nbreak.deb", "colon:name.deb"] {
            XCTAssertThrowsError(try files.makeFile(named: name), "\(name.debugDescription) must be refused")
        }
        let file = try files.makeFile(named: "download.part")
        XCTAssertThrowsError(try files.rename(file, to: "../rctl-device.deb"))
        XCTAssertEqual(try files.rename(file, to: "rctl-device.deb").url.lastPathComponent, "rctl-device.deb")
        XCTAssertEqual(files.outstandingCount, 1)
    }

    func testRemoveAllDeletesOutstandingFiles() throws {
        let files = TemporaryShareFiles(root: makeShareRoot())
        let first = try files.makeFile(named: "one.deb")
        let second = try files.makeFile(named: "two.deb")
        files.remove(first)
        files.removeAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.directory.path))
        XCTAssertEqual(files.outstandingCount, 0)
    }

    /// A share sheet torn down without calling its completion handler (its
    /// presenter went away) still deletes the file when it is released.
    func testAReleasedShareSheetDeletesItsFile() throws {
        let files = TemporaryShareFiles(root: makeShareRoot())
        let file = try files.makeFile(named: "rctl-device.deb")
        autoreleasepool {
            let sheet = UIViewController()
            ShareFileReaper.attach(to: sheet) { [files] in files.remove(file) }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.directory.path))
        XCTAssertEqual(files.outstandingCount, 0)
    }

    func testTheShareSheetLeavesOutCopyingAndContacts() throws {
        let files = TemporaryShareFiles(root: makeShareRoot())
        let file = try files.makeFile(named: "rctl-device.deb")
        let sheet = files.makeShareSheet(for: file)
        let excluded = Set(sheet.excludedActivityTypes ?? [])
        for type in [UIActivity.ActivityType.copyToPasteboard, .assignToContact, .addToReadingList, .saveToCameraRoll] {
            XCTAssertTrue(excluded.contains(type), type.rawValue)
        }
        XCTAssertTrue(ShareFileReaper.isAttached(to: sheet), "Its release deletes the file even without a callback")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.url.path), "Kept while the sheet exists")
    }

    /// Cancelling one activity (an AirDrop target, Save to Files) leaves the
    /// sheet up and the file in place; finishing or closing the sheet deletes it.
    func testTheShareFileOutlivesACancelledActivity() async throws {
        let files = TemporaryShareFiles(root: makeShareRoot())
        let file = try files.makeFile(named: "rctl_0.5.0+relay_iphoneos-arm.deb")
        var completions: [Bool] = []
        let sheet = files.makeShareSheet(for: file) { completions.append($0) }
        let handler = try XCTUnwrap(sheet.completionWithItemsHandler)
        handler(.airDrop, false, nil, nil)
        try await Task.sleep(seconds: 0.05)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.url.path), "Still shareable")
        XCTAssertTrue(completions.isEmpty)
        handler(nil, false, nil, nil)
        try await awaitCondition("closing the sheet deletes the file") { !FileManager.default.fileExists(atPath: file.directory.path) }
        XCTAssertEqual(completions, [false])
    }

    /// Text and link secrets share without the system Copy either.
    func testSecretShareSheetsLeaveOutTheSystemPasteboard() {
        let sheet = SecretShareSheet.make(items: ["RELAY_URL=wss://relay.example.net/ws"])
        let excluded = Set(sheet.excludedActivityTypes ?? [])
        XCTAssertTrue(excluded.contains(.copyToPasteboard))
        XCTAssertTrue(excluded.contains(.addToReadingList))
    }

    /// Secret text offers only selection and Copy, and Copy stays local and expires.
    func testSecretTextViewCopiesLocallyAndOffersNothingElse() throws {
        let view = AdminSecretTextView()
        view.text = "ENROLL_TOKEN=enr_secret_value"
        let pasteboard = RecordingSecretPasteboard()
        view.pasteboard = pasteboard
        XCTAssertFalse(view.canPerformAction(NSSelectorFromString("_share:"), withSender: nil))
        XCTAssertFalse(view.canPerformAction(NSSelectorFromString("_define:"), withSender: nil))
        XCTAssertFalse(view.canPerformAction(#selector(UIResponderStandardEditActions.cut(_:)), withSender: nil))
        XCTAssertTrue(view.canPerformAction(#selector(UIResponderStandardEditActions.copy(_:)), withSender: nil))
        view.selectedRange = NSRange(location: 13, length: 16)
        view.copy(nil)
        XCTAssertEqual(pasteboard.items.first?[SecretPasteboard.plainTextType] as? String, "enr_secret_value")
        XCTAssertEqual(pasteboard.options[.localOnly] as? Bool, true)
        XCTAssertNotNil(pasteboard.options[.expirationDate])
        // Dragging the selection would hand it to another app unprotected.
        XCTAssertEqual(view.textDragInteraction?.isEnabled ?? false, false)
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

    /// A cover left behind (the secret screen was released while the scene
    /// was inactive) must not block the app: releasing the shield removes it.
    func testAReleasedShieldTakesItsCoverAway() async throws {
        let host = PrimitiveTestHost()
        defer { host.tearDown() }
        let secret = UIView(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
        host.add(secret)
        var shield: SecretSnapshotShield? = SecretSnapshotShield(protecting: secret)
        shield?.sceneWillDeactivate(nil)
        XCTAssertTrue(host.window.subviews.contains { $0 is SecretSnapshotCoverView })
        shield = nil
        _ = await waitUntil { !host.window.subviews.contains { $0 is SecretSnapshotCoverView } }
        XCTAssertFalse(host.window.subviews.contains { $0 is SecretSnapshotCoverView })
    }

    /// The cover removes itself when the scene becomes active, whatever
    /// happened to the shield that placed it.
    func testTheCoverLeavesOnActivationOnItsOwn() throws {
        let host = PrimitiveTestHost()
        defer { host.tearDown() }
        let cover = SecretSnapshotCoverView(frame: host.window.bounds)
        host.window.addSubview(cover)
        NotificationCenter.default.post(name: UIScene.didActivateNotification, object: host.window.windowScene)
        XCTAssertNil(cover.superview)
    }

    func testTheCoverTextWrapsAtLargeSizes() throws {
        let host = PrimitiveTestHost(category: .accessibilityExtraExtraExtraLarge)
        defer { host.tearDown() }
        let cover = SecretSnapshotCoverView(frame: CGRect(x: 0, y: 0, width: 220, height: 600))
        host.add(cover)
        cover.layoutIfNeeded()
        XCTAssertEqual(cover.labelLineLimitForTesting, 0)
        let oneLine = RCTypography.lineHeight(.callout, compatibleWith: cover.traitCollection)
        XCTAssertGreaterThan(cover.labelFrameForTesting.height, oneLine * 1.5, "The message wraps instead of truncating")
    }

    /// Cancelling the task that asked dismisses the system prompt.
    func testCancellingTheOwnerPromptDismissesIt() async throws {
        let context = HeldAuthenticationContext()
        let authentication = LocalDeviceOwnerAuthentication { context }
        let prompt = Task { await authentication.authenticate(reason: "approve “Hall iPad”") }
        _ = await waitUntil { context.isEvaluating }
        prompt.cancel()
        let result = await prompt.value
        XCTAssertEqual(result, .cancelled)
        XCTAssertTrue(context.wasInvalidated)
    }

    func testOwnerPromptResults() {
        func error(_ code: LAErrorCodeValue) -> NSError { NSError(domain: "com.apple.LocalAuthentication", code: code.rawValue) }
        XCTAssertEqual(LocalDeviceOwnerAuthentication.result(for: error(.passcodeNotSet)), .authorized, "No passcode: the gate adds nothing")
        guard case .failed = LocalDeviceOwnerAuthentication.result(for: error(.passcodeNotSet), requiringPasscode: true) else {
            return XCTFail("Root access over the relay must refuse a phone without a passcode")
        }
        XCTAssertEqual(LocalDeviceOwnerAuthentication.result(for: error(.userCancel)), .cancelled)
        XCTAssertEqual(LocalDeviceOwnerAuthentication.result(for: error(.systemCancel)), .cancelled)
        guard case .failed = LocalDeviceOwnerAuthentication.result(for: error(.authenticationFailed)) else {
            return XCTFail("A failed check explains itself")
        }
    }
}

/// A context whose evaluation waits until it is invalidated, like the
/// system prompt waiting for the user.
private final class HeldAuthenticationContext: LAContext, @unchecked Sendable {
    private let lock = NSLock()
    private var reply: ((Bool, Error?) -> Void)?
    private var invalidated = false

    var isEvaluating: Bool {
        lock.lock()
        defer { lock.unlock() }
        return reply != nil
    }

    var wasInvalidated: Bool {
        lock.lock()
        defer { lock.unlock() }
        return invalidated
    }

    override func canEvaluatePolicy(_ policy: LAPolicy, error: NSErrorPointer) -> Bool { true }

    override func evaluatePolicy(_ policy: LAPolicy, localizedReason: String, reply: @escaping @Sendable (Bool, Error?) -> Void) {
        lock.lock()
        self.reply = reply
        lock.unlock()
    }

    override func invalidate() {
        lock.lock()
        invalidated = true
        let pending = reply
        reply = nil
        lock.unlock()
        pending?(false, NSError(domain: LAError.errorDomain, code: LAError.Code.appCancel.rawValue))
    }
}

/// LocalAuthentication error codes, spelled out so the mapping is checked against the documented values.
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

/// Records what would reach the system pasteboard.
@MainActor
private final class RecordingSecretPasteboard: SecretPasteboardWriting {
    private(set) var items: [[String: Any]] = []
    private(set) var options: [UIPasteboard.OptionsKey: Any] = [:]

    func setItems(_ items: [[String: Any]], options: [UIPasteboard.OptionsKey: Any]) {
        self.items = items
        self.options = options
    }
}
