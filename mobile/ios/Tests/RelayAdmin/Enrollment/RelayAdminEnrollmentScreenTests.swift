import Combine
import Foundation
import RctlClient
import UIKit
import XCTest
@testable import Rctl

/// Screen-level tests for Enrollment: section states, Pair a device, package
/// downloads/cancellation/cleanup, and Token reveal secret hygiene.
@MainActor
final class RelayAdminEnrollmentScreenTests: XCTestCase {
    private var retainedHarnesses: [RelayAdminModelHarness] = []

    override func tearDown() async throws {
        retainedHarnesses.removeAll()
    }

    // MARK: - Section

    func testSectionLoadsActiveAndHistorySegmentsWithRetentionFootnote() async throws {
        let (environment, harness) = makeEnvironment()
        await harness.model.overview.refresh()
        await harness.model.enrollment.refresh()

        let screen = RelayAdminEnrollmentViewController(environment: environment, presentation: .pushed)
        let host = EnrollmentWindowHost(root: RCNavigationController(rootViewController: screen))
        defer { host.tearDown() }

        XCTAssertEqual(screen.phase, .content)
        XCTAssertEqual(screen.selectedSegment, .active)
        XCTAssertNotNil(findView(in: screen.view, identifier: "admin-enrollment-pair"))
        XCTAssertNotNil(findView(in: screen.view, identifier: "admin-enrollment-enr_demo_hall"))
        XCTAssertNotNil(findView(in: screen.view, identifier: "admin-enrollment-enr_demo_spare"))
        XCTAssertNil(findView(in: screen.view, identifier: "admin-enrollment-enr_demo_kitchen"))
        XCTAssertNil(findView(in: screen.view, identifier: "admin-enrollment-clear-history"))

        screen.selectSegment(.history, animated: false)
        host.layout()

        XCTAssertEqual(screen.selectedSegment, .history)
        XCTAssertNotNil(findView(in: screen.view, identifier: "admin-enrollment-enr_demo_kitchen"))
        XCTAssertNotNil(findView(in: screen.view, identifier: "admin-enrollment-enr_demo_test"))
        XCTAssertNotNil(findView(in: screen.view, identifier: "admin-enrollment-enr_demo_old"))
        XCTAssertNotNil(findView(in: screen.view, identifier: "admin-enrollment-clear-history"))
        let footnote = try XCTUnwrap(findView(in: screen.view, identifier: "admin-enrollment-footnote") as? UILabel)
        XCTAssertFalse(footnote.isHidden)
        XCTAssertTrue(footnote.text?.contains("30 days") == true)
    }

    func testSectionStartsOnHistoryWhenNoActiveTokensExist() async throws {
        let (environment, harness) = makeEnvironment()
        try await harness.model.enrollment.revoke(id: "enr_demo_hall")
        try await harness.model.enrollment.revoke(id: "enr_demo_spare")
        await harness.model.enrollment.refresh()

        let screen = RelayAdminEnrollmentViewController(environment: environment, presentation: .embedded)
        let host = EnrollmentWindowHost(root: screen)
        defer { host.tearDown() }

        XCTAssertEqual(screen.phase, .content)
        XCTAssertEqual(screen.selectedSegment, .history)
        XCTAssertNotNil(findView(in: screen.view, identifier: "admin-enrollment-clear-history"))
    }

    func testSectionHandlesEmptyErrorAndStaleStates() async throws {
        let (environment, harness) = makeEnvironment()
        harness.service.fail("enrollments", with: URLError(.notConnectedToInternet))
        await harness.model.enrollment.refresh()

        let screen = RelayAdminEnrollmentViewController(environment: environment, presentation: .pushed)
        let host = EnrollmentWindowHost(root: screen)
        defer { host.tearDown() }

        if case .failed = screen.phase {} else {
            XCTFail("Expected failed phase on initial error, got \(screen.phase)")
        }

        // Recovery loads content, then a subsequent failure keeps stale rows visible.
        await harness.model.enrollment.refresh()
        screen.renderer.renderNow()
        XCTAssertEqual(screen.phase, .content)
        XCTAssertNotNil(findView(in: screen.view, identifier: "admin-enrollment-enr_demo_hall"))

        harness.service.fail("enrollments", with: URLError(.timedOut))
        await harness.model.enrollment.refresh()
        screen.renderer.renderNow()
        XCTAssertEqual(screen.phase, .content)
        let stale = try XCTUnwrap(findView(in: screen.view, identifier: "admin-stale-notice"))
        XCTAssertFalse(stale.isHidden)

        // Revoking and clearing everything transitions to empty.
        try await harness.model.enrollment.revoke(id: "enr_demo_hall")
        try await harness.model.enrollment.revoke(id: "enr_demo_spare")
        _ = try await harness.model.enrollment.clearHistory()
        await harness.model.enrollment.refresh()
        screen.renderer.renderNow()
        XCTAssertEqual(screen.phase, .empty(AdminEmptyState(
            glyph: .keyRound, title: "No tokens yet", message: "Create one to pair a device."
        )))
    }

    // MARK: - Pair a device & session memory

    func testPairScreenRemembersArchitectureChoiceForSessionAndResetsOnRelayChange() async {
        let (environment, harness) = makeEnvironment()
        await harness.model.overview.refresh()

        let first = RelayAdminEnrollmentPairViewController(environment: environment)
        let host = EnrollmentWindowHost(root: RCNavigationController(rootViewController: first))
        defer { host.tearDown() }

        XCTAssertEqual(first.renderedState?.selectedPackage?.architecture, .rootful)
        XCTAssertNotNil(findView(in: first.view, identifier: "admin-enrollment-download-package"))
        XCTAssertNotNil(findView(in: first.view, identifier: "admin-enrollment-token-only"))
        XCTAssertNotNil(findView(in: first.view, identifier: "admin-enrollment-architecture-row"))
        XCTAssertNotNil(findView(in: first.view, identifier: "admin-enrollment-credential-note"))

        first.selectArchitecture(.rootless)
        XCTAssertEqual(harness.model.enrollment.preferredPackageArchitecture, .rootless)

        // A second form opened later in the session starts with the remembered choice.
        let second = RelayAdminEnrollmentPairViewController(environment: environment)
        second.loadViewIfNeeded()
        XCTAssertEqual(second.renderedState?.selectedPackage?.architecture, .rootless)

        // Switching relays resets the store including the remembered architecture.
        harness.context.send(RelayAdminModelHarness.otherRelay)
        XCTAssertNil(harness.model.enrollment.preferredPackageArchitecture)
    }

    func testPairScreenSwitchesToTokenOnlyModeWhenPackagesUnavailable() async {
        let (environment, _) = makeTokenOnlyEnvironment()
        await environment.relayAdmin.overview.refresh()

        let screen = RelayAdminEnrollmentPairViewController(environment: environment)
        let host = EnrollmentWindowHost(root: RCNavigationController(rootViewController: screen))
        defer { host.tearDown() }

        XCTAssertEqual(screen.renderedState?.packageAvailable, false)
        XCTAssertNotNil(findView(in: screen.view, identifier: "admin-enrollment-create-token"))
        XCTAssertNil(findView(in: screen.view, identifier: "admin-enrollment-architecture-row"))
        let tokenOnly = findView(in: screen.view, identifier: "admin-enrollment-token-only")
        XCTAssertTrue(tokenOnly?.isHidden ?? true)
        let note = findView(in: screen.view, identifier: "admin-enrollment-credential-note")
        XCTAssertTrue(note?.isHidden ?? true)
    }

    func testDeviceOwnerAuthCancelAndDenyAbortWithoutRequests() async throws {
        let auth = StubDeviceOwnerAuthentication(result: .cancelled)
        let (environment, harness) = makeEnvironment(auth: auth)
        await harness.model.overview.refresh()

        let screen = RelayAdminEnrollmentPairViewController(environment: environment)
        let host = EnrollmentWindowHost(root: RCNavigationController(rootViewController: screen))
        defer { host.tearDown() }

        screen.deviceNameForTesting = "Lab iPad"
        screen.startCreateToken()
        try await awaitCondition("token auth attempted") { auth.reasons.count == 1 }
        XCTAssertEqual(auth.reasons.last, "create an enrollment token for “Lab iPad”")
        XCTAssertEqual(harness.service.count("createEnrollment"), 0)
        XCTAssertNil(screen.errorMessageForTesting)

        auth.result = .failed("Biometry failed")
        screen.startPackageDownload()
        try await awaitCondition("package auth attempted") { auth.reasons.count == 2 }
        XCTAssertEqual(auth.reasons.last, "create a device package for “Lab iPad”")
        XCTAssertEqual(harness.service.count("downloadDevicePackage"), 0)
    }

    func testCreateTokenPushesRevealAndNeverExpiresPackageCreatesActiveToken() async throws {
        let (environment, harness) = makeEnvironment()
        await harness.model.overview.refresh()

        let screen = RelayAdminEnrollmentPairViewController(environment: environment)
        var revealed: RelayAdminCreatedEnrollment?
        screen.onPushTokenReveal = { revealed = $0 }
        let host = EnrollmentWindowHost(root: RCNavigationController(rootViewController: screen))
        defer { host.tearDown() }

        screen.deviceNameForTesting = "Bench iPad"
        screen.selectLifetime(seconds: -1)
        screen.startCreateToken()

        try await awaitCondition("token revealed") { revealed != nil }
        XCTAssertTrue(revealed?.neverExpires == true)
        XCTAssertEqual(harness.service.count("createEnrollment"), 1)
    }

    func testPackageDownloadRenamesSharesAndDeletesTemporaryFile() async throws {
        let shareRoot = FileManager.default.temporaryDirectory.appendingPathComponent("rctl-test-share-\(UUID().uuidString)", isDirectory: true)
        let shareFiles = TemporaryShareFiles(root: shareRoot)
        addTeardownBlock { shareFiles.sweep() }

        let (environment, harness) = makeEnvironment(shareFiles: shareFiles)
        await harness.model.overview.refresh()

        let screen = RelayAdminEnrollmentPairViewController(environment: environment)
        var sharedFile: TemporaryShareFile?
        var finishShare: (@MainActor (Bool) -> Void)?
        screen.presentShareSheet = { file, _, completion in
            sharedFile = file
            finishShare = completion
        }
        let host = EnrollmentWindowHost(root: RCNavigationController(rootViewController: screen))
        defer { host.tearDown() }

        screen.deviceNameForTesting = "Workshop iPad"
        screen.selectArchitecture(.rootless)
        screen.selectLifetime(seconds: -1)
        screen.startPackageDownload()

        try await awaitCondition("share sheet presented") { sharedFile != nil }
        let file = try XCTUnwrap(sharedFile)
        XCTAssertEqual(file.url.lastPathComponent, "rctl_0.4.2+relay_iphoneos-arm64.deb", "The relay's package name survives sanitizing")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.url.path))

        // Demo package with Never expiry stays active (not immediately expired).
        await harness.model.enrollment.refresh()
        let createdRow = try XCTUnwrap(harness.model.enrollment.value?.first { $0.label == "Workshop iPad" })
        XCTAssertTrue(createdRow.isActive)
        XCTAssertTrue(createdRow.neverExpires)

        // Completing/dismissing the share sheet deletes the file and its private directory.
        finishShare?(true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.directory.path))
    }

    func testCancellingPackageDownloadDeletesPartialFile() async throws {
        let shareRoot = FileManager.default.temporaryDirectory.appendingPathComponent("rctl-test-cancel-\(UUID().uuidString)", isDirectory: true)
        let shareFiles = TemporaryShareFiles(root: shareRoot)
        addTeardownBlock { shareFiles.sweep() }

        let (environment, harness) = makeEnvironment(shareFiles: shareFiles)
        await harness.model.overview.refresh()
        harness.service.hold("downloadDevicePackage")

        let screen = RelayAdminEnrollmentPairViewController(environment: environment)
        let host = EnrollmentWindowHost(root: RCNavigationController(rootViewController: screen))
        defer { host.tearDown() }

        screen.startPackageDownload()
        try await awaitCondition("download held in flight") { harness.service.isWaiting("downloadDevicePackage") }

        let directoriesBeforeCancel = (try? FileManager.default.contentsOfDirectory(atPath: shareRoot.path)) ?? []
        XCTAssertEqual(directoriesBeforeCancel.count, 1, "Temporary file exists while downloading")

        screen.cancelDownload()
        harness.service.release("downloadDevicePackage")
        try await awaitCondition("partial temporary file removed") {
            ((try? FileManager.default.contentsOfDirectory(atPath: shareRoot.path)) ?? []).isEmpty
        }

        let directoriesAfterCancel = (try? FileManager.default.contentsOfDirectory(atPath: shareRoot.path)) ?? []
        XCTAssertTrue(directoriesAfterCancel.isEmpty, "Cancelling removes the partial temporary file")
        XCTAssertNil(screen.errorMessageForTesting, "Cancelling shows no error")
    }

    func testPackageDownloadErrorsCleanUpFileAndShowPlainSentence() async throws {
        let shareRoot = FileManager.default.temporaryDirectory.appendingPathComponent("rctl-test-err-\(UUID().uuidString)", isDirectory: true)
        let shareFiles = TemporaryShareFiles(root: shareRoot)
        addTeardownBlock { shareFiles.sweep() }

        let (environment, harness) = makeEnvironment(shareFiles: shareFiles)
        await harness.model.overview.refresh()
        harness.service.fail("downloadDevicePackage", with: ControllerClientError.http(status: 429, code: "device_package_busy"))

        let screen = RelayAdminEnrollmentPairViewController(environment: environment)
        let host = EnrollmentWindowHost(root: RCNavigationController(rootViewController: screen))
        defer { host.tearDown() }

        screen.startPackageDownload()
        try await awaitCondition("error shown") { screen.errorMessageForTesting != nil }

        XCTAssertEqual(screen.errorMessageForTesting, "Another device package is being built. Try again in a moment.")
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: shareRoot.path)) ?? []
        XCTAssertTrue(leftovers.isEmpty, "Failed download deletes temporary file")
    }

    // MARK: - Token reveal

    func testTokenRevealShieldCopyShareAndCloseWithoutRevoking() throws {
        let created = RelayAdminCreatedEnrollment(
            token: "enr_tok_secret_value_123",
            relayURL: "wss://relay.example.net/ws",
            expiresAt: Date(timeIntervalSince1970: 1_760_010_000)
        )
        let screen = RelayAdminEnrollmentTokenViewController(created: created)
        let pasteboard = RecordingPasteboard()
        screen.pasteboard = pasteboard
        var sharedSheet: UIActivityViewController?
        screen.presentShareSheet = { sheet, _ in sharedSheet = sheet }

        let navigation = RCNavigationController(rootViewController: UIViewController())
        navigation.pushViewController(screen, animated: false)
        let host = EnrollmentWindowHost(root: navigation)
        defer { host.tearDown() }

        // Snapshot shield covers window when inactive and uncovers when active.
        let shield = try XCTUnwrap(screen.snapshotShield)
        XCTAssertFalse(shield.isCovering)
        shield.sceneWillDeactivate(nil)
        XCTAssertTrue(shield.isCovering)
        shield.sceneDidActivate(nil)
        XCTAssertFalse(shield.isCovering)

        // Displays both lines in selectable env view.
        XCTAssertEqual(screen.envTextForTesting, "RELAY_URL=wss://relay.example.net/ws\nENROLL_TOKEN=enr_tok_secret_value_123")
        XCTAssertTrue(screen.hasSecretInMemoryForTesting)

        // Copy uses local-only expiring SecretPasteboard and shows Copied feedback.
        screen.copyConfig()
        XCTAssertEqual(pasteboard.copiedText, created.relayEnvironment)
        XCTAssertEqual(pasteboard.localOnly, true)
        XCTAssertNotNil(pasteboard.expirationDate)
        XCTAssertEqual(screen.copyButtonTitleForTesting, "Copied")

        // Share offers the real sheet, without the system Copy or synced lists.
        screen.shareConfig()
        let excluded = Set(try XCTUnwrap(sharedSheet).excludedActivityTypes ?? [])
        XCTAssertTrue(excluded.contains(.copyToPasteboard), "The token never reaches the shared pasteboard")
        XCTAssertTrue(excluded.contains(.addToReadingList))

        // The relay.env text is selectable, but its Copy stays local and expires.
        let textView = try XCTUnwrap(screen.envTextViewForTesting)
        let envPasteboard = RecordingPasteboard()
        textView.pasteboard = envPasteboard
        XCTAssertFalse(textView.canPerformAction(NSSelectorFromString("_share:"), withSender: nil))
        textView.selectAll(nil)
        textView.copy(nil)
        XCTAssertEqual(envPasteboard.localOnly, true)
        XCTAssertNotNil(envPasteboard.expirationDate)

        // Closing clears secret from memory and UI and invalidates shield.
        screen.close()
        XCTAssertFalse(screen.hasSecretInMemoryForTesting)
        XCTAssertEqual(screen.envTextForTesting, "")
        XCTAssertNil(screen.snapshotShield)
    }

    // MARK: - Helpers

    private func makeEnvironment(
        auth: DeviceOwnerAuthenticating = StubDeviceOwnerAuthentication(result: .authorized),
        shareFiles: TemporaryShareFiles = TemporaryShareFiles()
    ) -> (AppEnvironment, RelayAdminModelHarness) {
        let suite = "rctl.tests.enrollment.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let harness = RelayAdminModelHarness()
        retainedHarnesses.append(harness)
        let environment = AppEnvironment(
            appModel: makeIsolatedControllerAppModel(),
            localDevices: LocalDevicesModel(defaults: defaults),
            appearance: RCAppearanceStore(defaults: defaults),
            relayAdmin: harness.model,
            deviceOwnerAuthentication: auth,
            shareFiles: shareFiles
        )
        return (environment, harness)
    }

    private func makeTokenOnlyEnvironment() -> (AppEnvironment, TokenOnlyStatusService) {
        let suite = "rctl.tests.enrollment.tokenonly.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let service = TokenOnlyStatusService()
        let model = RelayAdminModel(
            service: service,
            context: Just(DemoRelayAdminService.context).eraseToAnyPublisher(),
            sceneActive: Just(true).eraseToAnyPublisher()
        )
        let environment = AppEnvironment(
            appModel: makeIsolatedControllerAppModel(),
            localDevices: LocalDevicesModel(defaults: defaults),
            appearance: RCAppearanceStore(defaults: defaults),
            relayAdmin: model,
            deviceOwnerAuthentication: StubDeviceOwnerAuthentication(result: .authorized)
        )
        return (environment, service)
    }

    private func findView(in root: UIView, identifier: String) -> UIView? {
        if root.accessibilityIdentifier == identifier { return root }
        for subview in root.subviews {
            if let hit = findView(in: subview, identifier: identifier) { return hit }
        }
        return nil
    }
}

@MainActor
private final class RecordingPasteboard: SecretPasteboardWriting {
    private(set) var copiedText: String?
    private(set) var localOnly: Bool?
    private(set) var expirationDate: Date?

    func setItems(_ items: [[String: Any]], options: [UIPasteboard.OptionsKey: Any]) {
        copiedText = items.first?[SecretPasteboard.plainTextType] as? String
        localOnly = options[.localOnly] as? Bool
        expirationDate = options[.expirationDate] as? Date
    }
}

@MainActor
private final class TokenOnlyStatusService: RelayAdminService {
    private let base = DemoRelayAdminService(latency: 0)
    var currentControllerID: String? { base.currentControllerID }
    func status() async throws -> RelayAdminStatus {
        var value = try await base.status()
        value.devicePackageAvailable = false
        value.devicePackages = []
        value.devicePackageVersion = nil
        return value
    }
    func hostUpdates() async throws -> RelayAdminHostUpdates { try await base.hostUpdates() }
    func checkHostUpdates() async throws -> RelayAdminHostUpdates { try await base.checkHostUpdates() }
    func installHostUpdate(version: String) async throws -> RelayAdminHostUpdates { try await base.installHostUpdate(version: version) }
    func setHostUpdatePolicy(_ policy: RelayAdminHostUpdates.Policy) async throws -> RelayAdminHostUpdates { try await base.setHostUpdatePolicy(policy) }
    func browserSessions() async throws -> [RelayAdminBrowserSession] { try await base.browserSessions() }
    func revokeBrowserSession(id: String) async throws { try await base.revokeBrowserSession(id: id) }
    func revokeAllBrowserSessions() async throws -> RelayAdminRevokeResult { try await base.revokeAllBrowserSessions() }
    func audit(limit: Int, beforeID: Int64?) async throws -> [RelayAdminAuditEntry] { try await base.audit(limit: limit, beforeID: beforeID) }
    func devices() async throws -> [RelayAdminDevice] { try await base.devices() }
    func approveDevice(id: String) async throws { try await base.approveDevice(id: id) }
    func revokeDevice(id: String) async throws { try await base.revokeDevice(id: id) }
    func deleteDevice(id: String) async throws { try await base.deleteDevice(id: id) }
    func updateDevice(id: String) async throws -> RelayAdminDeviceUpdateJob { try await base.updateDevice(id: id) }
    func deviceInfo(id: String) async throws -> RelayAdminDeviceInfo { try await base.deviceInfo(id: id) }
    func deviceDiagnostics(id: String) async throws -> RelayAdminDiagnostics { try await base.deviceDiagnostics(id: id) }
    func deviceUpdateStatus(id: String) async throws -> RelayAdminDeviceUpdateStatus { try await base.deviceUpdateStatus(id: id) }
    func deviceLocalAccess(id: String) async throws -> RelayAdminLocalAccess { try await base.deviceLocalAccess(id: id) }
    func setDeviceLocalAccess(id: String, enabled: Bool) async throws -> RelayAdminLocalAccess { try await base.setDeviceLocalAccess(id: id, enabled: enabled) }
    func respringDevice(id: String) async throws { try await base.respringDevice(id: id) }
    func enrollments() async throws -> [RelayAdminEnrollment] { try await base.enrollments() }
    func createEnrollment(_ request: RelayAdminEnrollmentRequest) async throws -> RelayAdminCreatedEnrollment { try await base.createEnrollment(request) }
    func downloadDevicePackage(_ request: RelayAdminPackageRequest, to destination: URL) async throws -> RelayAdminDevicePackage { try await base.downloadDevicePackage(request, to: destination) }
    func revokeEnrollment(id: String) async throws { try await base.revokeEnrollment(id: id) }
    func deleteEnrollment(id: String) async throws { try await base.deleteEnrollment(id: id) }
    func clearEnrollmentHistory() async throws -> Int { try await base.clearEnrollmentHistory() }
    func controllers() async throws -> [RelayAdminController] { try await base.controllers() }
    func createControllerPairing(_ request: RelayAdminPairingRequest) async throws -> ControllerPairingPayload { try await base.createControllerPairing(request) }
    func revokeControllerPairing(id: String) async throws { try await base.revokeControllerPairing(id: id) }
    func renameController(id: String, name: String) async throws -> String { try await base.renameController(id: id, name: name) }
    func updateControllerPermissions(id: String, scopes: [String], expectedRevision: Int64) async throws -> RelayAdminControllerPermissions { try await base.updateControllerPermissions(id: id, scopes: scopes, expectedRevision: expectedRevision) }
    @discardableResult
    func revokeController(id: String) async throws -> RelayAdminControllerRevocation { try await base.revokeController(id: id) }
    func deleteController(id: String) async throws { try await base.deleteController(id: id) }
    func clearControllerHistory() async throws -> Int { try await base.clearControllerHistory() }
    func guestGrants() async throws -> [RelayAdminGuestGrant] { try await base.guestGrants() }
    func createGuestGrant(_ request: RelayAdminGuestRequest) async throws -> RelayAdminGuestInvitation { try await base.createGuestGrant(request) }
    func updateGuestPermissions(id: String, permissions: [String], expectedRevision: Int64) async throws -> RelayAdminGuestDisconnect { try await base.updateGuestPermissions(id: id, permissions: permissions, expectedRevision: expectedRevision) }
    func revokeGuestGrant(id: String) async throws -> RelayAdminGuestDisconnect { try await base.revokeGuestGrant(id: id) }
    func revokeAllGuestGrants() async throws -> RelayAdminGuestDisconnect { try await base.revokeAllGuestGrants() }
    func deleteGuestGrant(id: String) async throws { try await base.deleteGuestGrant(id: id) }
}

@MainActor
private final class EnrollmentWindowHost {
    let window: UIWindow

    init(root: UIViewController, size: CGSize = CGSize(width: 390, height: 844)) {
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
        } else {
            window = UIWindow(frame: .zero)
        }
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = root
        window.isHidden = false
        layout()
    }

    func layout() {
        window.setNeedsLayout()
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }

    func tearDown() {
        window.isHidden = true
        window.rootViewController = nil
    }
}
