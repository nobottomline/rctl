import RctlClient
import UIKit
import XCTest
@testable import Rctl

/// Actions that confirm or ask for the device owner, on pushed forms and
/// sheets: the relay they were confirmed on, a second tap while the prompt
/// is up, and leaving while it is up.
@MainActor
final class RelayAdminConfirmedActionTests: XCTestCase {
    private var harness: RelayAdminModelHarness!
    private var auth: HeldDeviceOwnerAuthentication!
    private var environment: AppEnvironment!
    private var navigation: RCNavigationController!
    private var window: UIWindow!

    override func setUp() async throws {
        let suite = "rctl.tests.confirmed.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        harness = RelayAdminModelHarness()
        auth = HeldDeviceOwnerAuthentication()
        environment = AppEnvironment(
            appModel: makeIsolatedControllerAppModel(),
            localDevices: LocalDevicesModel(defaults: defaults),
            appearance: RCAppearanceStore(defaults: defaults),
            relayAdmin: harness.model,
            deviceOwnerAuthentication: auth
        )
        navigation = RCNavigationController(rootViewController: UIViewController())
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
        } else {
            window = UIWindow(frame: .zero)
        }
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = navigation
        window.isHidden = false
        await harness.model.controllers.refresh()
        await harness.model.devices.refresh()
    }

    override func tearDown() async throws {
        auth.answer(.cancelled)
        window.isHidden = true
        window.rootViewController = nil
    }

    private func show(_ controller: UIViewController) async throws {
        navigation.pushViewController(controller, animated: false)
        window.layoutIfNeeded()
        try await awaitCondition("screen on top") { [navigation] in navigation?.topViewController === controller }
        try await Task.sleep(seconds: 0.05)
        window.layoutIfNeeded()
    }

    private func find(_ identifier: String, in root: UIView) -> UIView? {
        if root.accessibilityIdentifier == identifier { return root }
        for child in root.subviews { if let found = find(identifier, in: child) { return found } }
        return nil
    }

    private func tap(_ identifier: String, in controller: UIViewController) throws {
        let control = try XCTUnwrap(find(identifier, in: controller.view) as? UIControl, identifier)
        control.sendActions(for: .touchUpInside)
    }

    private func editor() async throws -> RelayAdminControllerPermissionsViewController {
        let controller = try XCTUnwrap(harness.model.controllers.controller(id: "ctl_demo_field"))
        let editor = RelayAdminControllerPermissionsViewController(environment: environment, controller: controller)
        try await show(editor)
        try tap("admin-permission-terminal", in: editor)
        try await Task.sleep(seconds: 0.05)
        return editor
    }

    // MARK: Relay binding

    /// The user confirmed on one relay; a switch while Face ID was up must
    /// not send the change to the relay selected afterwards.
    func testARelaySwitchDuringThePromptSendsNothing() async throws {
        let editor = try await editor()
        try tap("admin-permissions-save", in: editor)
        try await awaitCondition("prompt up") { self.auth.isPrompting }
        harness.context.send(RelayAdminModelHarness.otherRelay)
        auth.answer(.authorized)
        try await Task.sleep(seconds: 0.1)
        XCTAssertEqual(harness.service.count("updateControllerPermissions"), 0)
    }

    // MARK: Busy and lifetime

    /// The form is busy from the first tap: a second tap raises no second prompt.
    func testASecondTapWhileThePromptIsUpAsksNothing() async throws {
        let editor = try await editor()
        try tap("admin-permissions-save", in: editor)
        try await awaitCondition("prompt up") { self.auth.isPrompting }
        try tap("admin-permissions-save", in: editor)
        XCTAssertEqual(auth.reasons.count, 1)
        XCTAssertFalse(editor.allowsInteractivePop, "Back waits for the prompt")
        auth.answer(.authorized)
        try await awaitCondition("saved") { self.harness.service.count("updateControllerPermissions") == 1 }
    }

    /// Leaving a form while the prompt is up takes the prompt with it and
    /// creates nothing.
    func testLeavingThePairingFormDismissesThePrompt() async throws {
        let form = RelayAdminPairingFormViewController(environment: environment)
        try await show(form)
        try tap("admin-pairing-create", in: form)
        try await awaitCondition("prompt up") { self.auth.isPrompting }
        navigation.popViewController(animated: false)
        try await awaitCondition("prompt dismissed") { !self.auth.isPrompting }
        XCTAssertEqual(auth.cancellations, 1)
        XCTAssertEqual(harness.service.count("createControllerPairing"), 0)
    }

    /// Ending editing commits an IME composition without an editing-changed
    /// event; the code is created for the name the field shows.
    func testThePairingFormUsesTheCommittedFieldText() async throws {
        let form = RelayAdminPairingFormViewController(environment: environment)
        try await show(form)
        let field = try XCTUnwrap(find("admin-pairing-name", in: form.view) as? UITextField)
        field.text = "Hallway iPad"
        try tap("admin-pairing-create", in: form)
        try await awaitCondition("prompt up") { self.auth.isPrompting }
        XCTAssertEqual(auth.reasons.last, "create a pairing code for “Hallway iPad”")
    }

    /// The local access sheet holds its host weakly, keeps its task, and a
    /// close from outside (administration ending) cancels the prompt.
    func testClosingTheLocalAccessSheetDuringThePromptSendsNothing() async throws {
        let host = RelayAdminDeviceDetailViewController(environment: environment, deviceID: "dev-studio")
        try await show(host)
        let detail = host.detail
        await detail.localAccess.refresh()
        let device = try XCTUnwrap(harness.model.devices.device(id: "dev-studio"))
        let sheet = RelayAdminDeviceLocalAccessViewController(device: device, detail: detail, host: host, onApplied: nil)
        RCSheet.present(sheet, from: host, detents: [.fitting], isDismissible: false)
        try await awaitCondition("sheet shown") { sheet.view.window != nil }
        let current = detail.localAccess.value?.enabled ?? true
        try tap(current ? "admin-local-access-relay-only" : "admin-local-access-lan", in: sheet)
        try tap("admin-local-access-apply", in: sheet)
        try await awaitCondition("prompt up") { self.auth.isPrompting }
        try tap("admin-local-access-apply", in: sheet)
        XCTAssertEqual(auth.reasons.count, 1, "Apply is busy from the first tap")
        RCSheet.dismiss(sheet, animated: false)
        try await awaitCondition("prompt dismissed") { !self.auth.isPrompting }
        XCTAssertEqual(harness.service.count("setDeviceLocalAccess"), 0)
    }
}
