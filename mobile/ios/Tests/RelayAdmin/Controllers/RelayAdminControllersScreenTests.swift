import RctlClient
import UIKit
import XCTest
@testable import Rctl

/// The Controllers screens hosted in a window over the scripted demo relay:
/// what they show, what they call, and how they leave.
@MainActor
final class RelayAdminControllersScreenTests: XCTestCase {
    private var harness: RelayAdminModelHarness!
    private var auth: StubDeviceOwnerAuthentication!
    private var environment: AppEnvironment!
    private var navigation: RCNavigationController!
    private var window: UIWindow!

    override func setUp() async throws {
        let suite = "rctl.tests.controllers.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        harness = RelayAdminModelHarness()
        auth = StubDeviceOwnerAuthentication()
        environment = AppEnvironment(
            appModel: makeIsolatedControllerAppModel(),
            localDevices: LocalDevicesModel(defaults: defaults),
            appearance: RCAppearanceStore(defaults: defaults),
            relayAdmin: harness.model,
            deviceOwnerAuthentication: auth
        )
        environment.lifecycle.setActive(true)
        navigation = environment.router.makeRootNavigationController()
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
        } else {
            window = UIWindow(frame: .zero)
        }
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = navigation
        window.isHidden = false
        await harness.model.controllers.refresh()
    }

    override func tearDown() async throws {
        window.isHidden = true
        window.rootViewController = nil
        UIApplication.shared.isIdleTimerDisabled = false
    }

    // MARK: Helpers

    private func show(_ controller: UIViewController) async throws {
        navigation.pushViewController(controller, animated: false)
        window.layoutIfNeeded()
        try await awaitCondition("screen on top") { [navigation] in navigation?.topViewController === controller }
        try await settle()
    }

    /// Lets coalesced renders, store loads and layout land.
    private func settle(_ seconds: TimeInterval = 0.05) async throws {
        try await Task.sleep(seconds: seconds)
        window.layoutIfNeeded()
    }

    private func views(in root: UIView) -> [UIView] {
        [root] + root.subviews.flatMap(views(in:))
    }

    private func isShown(_ view: UIView) -> Bool {
        var current: UIView? = view
        while let candidate = current {
            if candidate.isHidden || candidate.alpha == 0 { return false }
            current = candidate.superview
        }
        return view.window != nil
    }

    private func shown(_ identifier: String, in controller: UIViewController) -> UIView? {
        views(in: controller.view).first { $0.accessibilityIdentifier == identifier && isShown($0) }
    }

    private func tap(_ view: UIView?) {
        (view as? UIControl)?.sendActions(for: .touchUpInside)
    }

    // MARK: Section

    func testSectionListsAuthorizedAndSwitchesToRevokedHistory() async throws {
        let section = RelayAdminControllersViewController(environment: environment, presentation: .pushed)
        try await show(section)
        let mine = try XCTUnwrap(shown("admin-controller-ctl_demo_this", in: section))
        XCTAssertEqual(mine.accessibilityLabel, "Demo iPhone")
        XCTAssertTrue(mine.accessibilityValue?.contains("This iPhone") == true, "This phone's row names itself")
        XCTAssertTrue(mine.accessibilityValue?.contains("11 permissions") == true, "The metadata is spoken even when wrapped")
        XCTAssertEqual(mine.accessibilityCustomActions?.map(\.name), ["Rename", "Disconnect this phone", "More actions for Demo iPhone"])
        XCTAssertNotNil(shown("admin-controller-ctl_demo_field", in: section))
        XCTAssertNil(shown("admin-controller-ctl_demo_lost", in: section))
        XCTAssertNil(shown("admin-controllers-footnote", in: section))
        XCTAssertEqual(section.largeTitle.subtitle, "3 authorized · 2 online")

        let segments = try XCTUnwrap(shown("admin-controllers-segments", in: section) as? RCSegmentedControl)
        segments.onChange?(1)
        try await awaitCondition("revoked segment renders") { self.shown("admin-controller-ctl_demo_lost", in: section) != nil }
        XCTAssertNotNil(shown("admin-controller-ctl_demo_lost", in: section))
        XCTAssertNotNil(shown("admin-controllers-footnote", in: section))
        XCTAssertNotNil(shown("admin-controllers-clear-history", in: section))
        let lost = try XCTUnwrap(shown("admin-controller-ctl_demo_lost", in: section))
        XCTAssertEqual(lost.accessibilityCustomActions?.map(\.name), ["Delete from history", "More actions for Lost iPhone"])
    }

    func testSegmentCountsFollowARevocation() async throws {
        let section = RelayAdminControllersViewController(environment: environment, presentation: .pushed)
        try await show(section)
        try await harness.model.controllers.revoke(id: "ctl_demo_field")
        await harness.model.controllers.refresh()
        try await awaitCondition("revoked controller leaves Authorized") { self.shown("admin-controller-ctl_demo_field", in: section) == nil }
        let segments = try XCTUnwrap(shown("admin-controllers-segments", in: section) as? RCSegmentedControl)
        XCTAssertEqual(segments.items.map(\.title), ["Authorized 2", "Revoked 2"])
        XCTAssertEqual(segments.selectedIndex, 0, "The chosen segment stays")
        XCTAssertNil(shown("admin-controller-ctl_demo_field", in: section))
    }

    // MARK: Detail

    func testDetailOffersTheCommandsForEachRecord() async throws {
        let mine = RelayAdminControllerDetailViewController(environment: environment, controllerID: "ctl_demo_this")
        try await show(mine)
        XCTAssertNotNil(shown("admin-controller-action-disconnect", in: mine), "This phone leaves through its own flow")
        XCTAssertNil(shown("admin-controller-action-revoke", in: mine))
        XCTAssertNotNil(shown("admin-controller-action-permissions", in: mine))
        XCTAssertEqual(mine.title, "Demo iPhone")
        XCTAssertEqual(mine.largeTitle.subtitle, "iPhone 15 Pro · iOS 18.2")

        let field = RelayAdminControllerDetailViewController(environment: environment, controllerID: "ctl_demo_field")
        try await show(field)
        XCTAssertNotNil(shown("admin-controller-action-revoke", in: field))
        XCTAssertNil(shown("admin-controller-action-disconnect", in: field))

        let lost = RelayAdminControllerDetailViewController(environment: environment, controllerID: "ctl_demo_lost")
        try await show(lost)
        XCTAssertNotNil(shown("admin-controller-action-delete", in: lost))
        XCTAssertNil(shown("admin-controller-action-permissions", in: lost), "A revoked record has nothing to edit")
        XCTAssertNil(shown("admin-controller-action-rename", in: lost))
    }

    func testPermissionsOpenWithTheRecordFromTheDetail() async throws {
        let field = RelayAdminControllerDetailViewController(environment: environment, controllerID: "ctl_demo_field")
        try await show(field)
        tap(shown("admin-controller-action-permissions", in: field))
        try await awaitCondition("editor pushed") { [navigation] in navigation?.topViewController is RelayAdminControllerPermissionsViewController }
    }

    func testDisconnectWithoutAMatchingProfileExplainsAndDoesNothing() async throws {
        let mine = RelayAdminControllerDetailViewController(environment: environment, controllerID: "ctl_demo_this")
        try await show(mine)
        tap(shown("admin-controller-action-disconnect", in: mine))
        try await settle(0.2)
        XCTAssertEqual(harness.service.count("revokeController"), 0, "The admin revoke route is never used for this phone")
        XCTAssertNil(mine.presentedViewController, "No confirmation without a profile for this relay")
    }

    // MARK: Permissions editor

    private func editor(_ id: String = "ctl_demo_field") async throws -> RelayAdminControllerPermissionsViewController {
        let controller = try XCTUnwrap(harness.model.controllers.controller(id: id))
        let editor = RelayAdminControllerPermissionsViewController(environment: environment, controller: controller)
        try await show(editor)
        return editor
    }

    func testSavingPermissionsKeepsRelayAdminAndNeedsTheOwner() async throws {
        let editor = try await editor("ctl_demo_this")
        XCTAssertNotNil(shown("admin-permission-relay.admin", in: editor), "relay.admin is shown read-only")
        let save = try XCTUnwrap(shown("admin-permissions-save", in: editor) as? UIControl)
        XCTAssertFalse(save.isEnabled)
        tap(shown("admin-permission-terminal", in: editor))
        try await settle()
        XCTAssertTrue(save.isEnabled)
        tap(save)
        try await awaitCondition("saved and closed") { [navigation] in navigation?.topViewController !== editor }
        XCTAssertEqual(auth.reasons, ["change permissions for “Demo iPhone”"])
        XCTAssertEqual(harness.service.lastPermissionScopes?.contains(ControllerScope.relayAdmin.rawValue), true)
        XCTAssertEqual(harness.service.lastPermissionScopes?.contains(ControllerScope.terminal.rawValue), false)
    }

    func testCancelledOwnerPromptSavesNothing() async throws {
        auth.result = .cancelled
        let editor = try await editor()
        tap(shown("admin-permission-terminal", in: editor))
        try await settle()
        tap(shown("admin-permissions-save", in: editor))
        try await settle(0.2)
        XCTAssertEqual(harness.service.count("updateControllerPermissions"), 0)
        XCTAssertTrue(navigation.topViewController === editor)
    }

    func testConflictTurnsStaleUntilReloaded() async throws {
        let editor = try await editor()
        harness.service.fail("updateControllerPermissions", with: ControllerClientError.http(status: 409, code: "controller_permissions_changed"))
        tap(shown("admin-permission-terminal", in: editor))
        try await settle()
        tap(shown("admin-permissions-save", in: editor))
        try await awaitCondition("stale notice") { self.shown("admin-permissions-stale", in: editor) != nil }
        XCTAssertFalse((shown("admin-permissions-save", in: editor) as? UIControl)?.isEnabled ?? true, "A stale editor cannot save")
        XCTAssertTrue(navigation.topViewController === editor)

        let stale = try XCTUnwrap(shown("admin-permissions-stale", in: editor))
        let reload = views(in: stale).compactMap { $0 as? RCButton }.first { $0.title == "Reload permissions" }
        tap(reload)
        try await awaitCondition("reloaded") { self.shown("admin-permissions-stale", in: editor) == nil }
        XCTAssertFalse((shown("admin-permissions-save", in: editor) as? UIControl)?.isEnabled ?? true, "Reloading starts from the relay's set")
    }

    /// A reload that fails keeps the editor stale: the stored record is the
    /// old one and must not become the base of the next save.
    func testAFailedReloadKeepsTheConflict() async throws {
        let editor = try await editor()
        harness.service.fail("updateControllerPermissions", with: ControllerClientError.http(status: 409, code: "controller_permissions_changed"))
        tap(shown("admin-permission-terminal", in: editor))
        try await settle()
        tap(shown("admin-permissions-save", in: editor))
        try await awaitCondition("stale notice") { self.shown("admin-permissions-stale", in: editor) != nil }
        harness.service.fail("controllers", with: ControllerClientError.http(status: 503, code: "http_error"))
        let stale = try XCTUnwrap(shown("admin-permissions-stale", in: editor))
        tap(views(in: stale).compactMap { $0 as? RCButton }.first { $0.title == "Reload permissions" })
        try await awaitCondition("the failure is explained") { self.shown("admin-permissions-error", in: editor) != nil }
        let error = try XCTUnwrap(shown("admin-permissions-error", in: editor) as? RCCallout)
        XCTAssertTrue(error.text.hasPrefix("Could not reload the current permissions."))
        XCTAssertNotNil(shown("admin-permissions-stale", in: editor), "Still stale")
        XCTAssertFalse((shown("admin-permissions-save", in: editor) as? UIControl)?.isEnabled ?? true)
    }

    func testLostAnswerSaysTheChangeMayHaveApplied() async throws {
        let editor = try await editor()
        harness.service.fail("updateControllerPermissions", with: URLError(.timedOut))
        tap(shown("admin-permission-terminal", in: editor))
        try await settle()
        tap(shown("admin-permissions-save", in: editor))
        try await awaitCondition("error shown") { self.shown("admin-permissions-error", in: editor) != nil }
        let callout = try XCTUnwrap(shown("admin-permissions-error", in: editor) as? RCCallout)
        XCTAssertEqual(callout.text, "Could not confirm the update. Refresh controller details before retrying.")
    }

    func testRevokedElsewhereMakesTheEditorUnavailable() async throws {
        let editor = try await editor()
        try await harness.service.relay.revokeController(id: "ctl_demo_field")
        await harness.model.controllers.refresh()
        try await awaitCondition("editor becomes unavailable") { self.shown("admin-permissions-unavailable", in: editor) != nil }
        XCTAssertNotNil(shown("admin-permissions-unavailable", in: editor))
        XCTAssertNil(shown("admin-permissions-save", in: editor))
    }

    // MARK: Pairing

    func testCreatingACodeAsksTheOwnerAndReplacesTheForm() async throws {
        let section = RelayAdminControllersViewController(environment: environment, presentation: .pushed)
        try await show(section)
        let form = RelayAdminPairingFormViewController(environment: environment)
        try await show(form)
        tap(shown("admin-pairing-scope-terminal", in: form))
        try await settle()
        tap(shown("admin-pairing-create", in: form))
        try await awaitCondition("code shown") { [navigation] in navigation?.topViewController is RelayAdminPairingCodeViewController }
        XCTAssertEqual(auth.reasons, ["create a pairing code for “My phone”"])
        XCTAssertEqual(harness.service.count("createControllerPairing"), 1)
        // The animated replacement settles the stack after the transition.
        try await awaitCondition("form replaced, so Back from the code returns to Controllers") { [navigation] in
            navigation.map { !$0.viewControllers.contains(form) && $0.transitionCoordinator == nil } ?? false
        }
        XCTAssertTrue(navigation.viewControllers.contains(section))
        XCTAssertTrue(navigation.viewControllers.last is RelayAdminPairingCodeViewController)
    }

    func testNoPermissionsMeansNoCode() async throws {
        let form = RelayAdminPairingFormViewController(environment: environment)
        try await show(form)
        for scope in RelayAdminScopeCatalog.everyday { tap(shown("admin-pairing-scope-\(scope.rawValue)", in: form)) }
        try await settle()
        XCTAssertNotNil(shown("admin-pairing-validation", in: form))
        XCTAssertFalse((shown("admin-pairing-create", in: form) as? UIControl)?.isEnabled ?? true)
        tap(shown("admin-pairing-create", in: form))
        try await settle(0.2)
        XCTAssertTrue(auth.reasons.isEmpty)
        XCTAssertEqual(harness.service.count("createControllerPairing"), 0)
    }

    private func codeScreen() async throws -> (RelayAdminPairingCodeViewController, ControllerPairingPayload) {
        let known = Set(harness.model.controllers.value?.map(\.id) ?? [])
        let scopes = RelayAdminScopeCatalog.everyday
        let pairing = try await harness.model.controllers.createPairing(name: "My phone", scopes: scopes, ttlSeconds: 300)
        let relay = try XCTUnwrap(harness.model.context)
        let code = RelayAdminPairingCodeViewController(environment: environment, pairing: pairing, relay: relay, scopes: scopes,
                                                       knownControllerIDs: known)
        try await show(code)
        return (code, pairing)
    }

    func testCodeScreenIsShieldedAwakeAndClosesTheCodeOnDone() async throws {
        let (code, _) = try await codeScreen()
        XCTAssertNotNil(shown("admin-pairing-qr", in: code))
        XCTAssertTrue(UIApplication.shared.isIdleTimerDisabled, "The screen stays awake while the code is shown")
        XCTAssertFalse(code.allowsInteractivePop, "Swiping back runs the closing flow instead")
        tap(shown("admin-pairing-done", in: code))
        try await awaitCondition("closed") { [navigation] in navigation?.topViewController !== code }
        XCTAssertEqual(harness.service.count("revokeControllerPairing"), 1)
        XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled, "The idle timer is restored on exit")
    }

    func testCodeStaysWhenItCannotBeClosed() async throws {
        let (code, _) = try await codeScreen()
        harness.service.fail("revokeControllerPairing", with: ControllerClientError.http(status: 500, code: "pairing_revoke_failed"))
        tap(shown("admin-pairing-done", in: code))
        try await awaitCondition("failed close settles") {
            self.harness.service.count("revokeControllerPairing") == 1
                && (self.shown("admin-pairing-done", in: code) as? UIControl)?.isEnabled == true
        }
        XCTAssertTrue(navigation.topViewController === code, "An open code is not left behind unseen")
        tap(shown("admin-pairing-done", in: code))
        try await awaitCondition("closed on retry") { [navigation] in navigation?.topViewController !== code }
    }

    func testAlreadyClaimedCodeCountsAsClosed() async throws {
        let (code, pairing) = try await codeScreen()
        // Claimed between polls: the relay answers 404 for the close.
        harness.service.relay.claimPairing(id: pairing.pairingID, name: "Studio iPad", idiom: "pad")
        tap(shown("admin-pairing-done", in: code))
        try await awaitCondition("closed") { [navigation] in navigation?.topViewController !== code }
    }

    func testClaimTurnsIntoAConfirmation() async throws {
        let (code, pairing) = try await codeScreen()
        harness.service.relay.claimPairing(id: pairing.pairingID, name: "Studio iPad", idiom: "pad")
        await harness.model.controllers.refresh()
        try await awaitCondition("claimed confirmation shown") { self.shown("admin-pairing-paired", in: code) != nil }
        XCTAssertNotNil(shown("admin-pairing-paired", in: code))
        XCTAssertNil(shown("admin-pairing-qr", in: code), "The code is gone once claimed")
        XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled, "Nothing to scan: the screen may sleep again")
        tap(shown("admin-pairing-done", in: code))
        try await awaitCondition("closed") { [navigation] in navigation?.topViewController !== code }
        // A controller that looks like the claimant is no proof: the relay is
        // asked to close the code, and its 404 for a claimed code is fine.
        XCTAssertEqual(harness.service.count("revokeControllerPairing"), 1)
    }

    func testVoiceOverEscapeClosesTheCode() async throws {
        let (code, _) = try await codeScreen()
        XCTAssertTrue(code.accessibilityPerformEscape())
        try await awaitCondition("closed") { [navigation] in navigation?.topViewController !== code }
        XCTAssertEqual(harness.service.count("revokeControllerPairing"), 1)
    }

    func testLeavingDropsTheCodeFromMemory() async throws {
        let (code, _) = try await codeScreen()
        XCTAssertTrue(code.holdsCodeForTesting)
        tap(shown("admin-pairing-done", in: code))
        try await awaitCondition("closed") { [navigation] in navigation?.topViewController !== code }
        // Once the pop has finished and the screen is gone for good.
        try await awaitCondition("payload and QR image are released") { !code.holdsCodeForTesting }
    }

    /// Closing goes to the relay the code was created on, never to one
    /// selected since.
    func testClosingIsBoundToTheCodesRelay() async throws {
        let (code, _) = try await codeScreen()
        harness.context.send(RelayAdminModelHarness.otherRelay)
        navigation.popToRootViewController(animated: false)
        window.layoutIfNeeded()
        try await settle(0.1)
        XCTAssertNil(code.navigationController)
        XCTAssertEqual(harness.service.count("revokeControllerPairing"), 0, "Not sent to the other relay")
    }

    func testLeavingWithoutDoneStillClosesTheCode() async throws {
        let (code, _) = try await codeScreen()
        // The router pops administration when access is lost or the relay changes.
        navigation.popToRootViewController(animated: false)
        window.layoutIfNeeded()
        try await awaitCondition("closed in the background") { self.harness.service.count("revokeControllerPairing") == 1 }
        XCTAssertNil(code.navigationController)
    }
}
