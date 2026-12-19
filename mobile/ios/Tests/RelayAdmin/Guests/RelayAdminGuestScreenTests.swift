import RctlClient
import UIKit
import XCTest
@testable import Rctl

/// Guest access screens on the scripted demo relay, hosted in a window.
@MainActor
final class RelayAdminGuestScreenTests: XCTestCase {
    private var retained: [AnyObject] = []
    private var windows: [UIWindow] = []

    override func tearDown() async throws {
        for window in windows {
            window.isHidden = true
            window.rootViewController = nil
        }
        windows = []
        retained = []
    }

    private func makeEnvironment(auth: DeviceOwnerAuthenticationResult = .authorized) -> (AppEnvironment, RelayAdminModelHarness, StubDeviceOwnerAuthentication) {
        let suite = "rctl.tests.guests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let harness = RelayAdminModelHarness()
        let stub = StubDeviceOwnerAuthentication(result: auth)
        retained.append(harness)
        let environment = AppEnvironment(
            appModel: makeIsolatedControllerAppModel(),
            localDevices: LocalDevicesModel(defaults: defaults),
            appearance: RCAppearanceStore(defaults: defaults),
            relayAdmin: harness.model,
            deviceOwnerAuthentication: stub
        )
        retained.append(environment)
        return (environment, harness, stub)
    }

    /// A navigation stack in a visible window, so screens appear and poll.
    private func host(_ screens: [UIViewController], width: CGFloat = 390) -> RCNavigationController {
        let navigation = RCNavigationController(rootViewController: UIViewController())
        navigation.setViewControllers(navigation.viewControllers + screens, animated: false)
        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
        } else {
            window = UIWindow(frame: .zero)
        }
        window.frame = CGRect(x: 0, y: 0, width: width, height: 844)
        window.rootViewController = navigation
        window.isHidden = false
        window.layoutIfNeeded()
        windows.append(window)
        return navigation
    }

    private func find<View: UIView>(_ identifier: String, in root: UIView, as type: View.Type = UIView.self) -> View? {
        if root.accessibilityIdentifier == identifier, let match = root as? View { return match }
        for subview in root.subviews {
            if let found = find(identifier, in: subview, as: type) { return found }
        }
        return nil
    }

    private func isShown(_ view: UIView?) -> Bool {
        guard var current = view else { return false }
        while true {
            if current.isHidden || current.alpha < 0.01 { return false }
            guard let parent = current.superview else { return true }
            current = parent
        }
    }

    private func settle() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    // MARK: Section

    func testSectionListsAvailableAndEndedGrants() async throws {
        let (environment, _, _) = makeEnvironment()
        let section = RelayAdminGuestAccessViewController(environment: environment, presentation: .pushed)
        _ = host([section])
        try await awaitCondition("grants load") { section.listState != nil }
        section.renderer.renderNow()
        settle()
        XCTAssertTrue(isShown(find("admin-guest-gst_demo_support", in: section.view)))
        XCTAssertTrue(isShown(find("admin-guest-gst_demo_neighbor", in: section.view)))
        XCTAssertFalse(isShown(find("admin-guest-gst_demo_weekend", in: section.view)), "Ended grants wait behind their segment")
        XCTAssertEqual(section.largeTitle.subtitle, "2 available · 1 connection")
        XCTAssertFalse(isShown(find("guest-no-device", in: section.view)))
        let create = try XCTUnwrap(find("guest-create", in: section.view, as: RCButton.self))
        try await awaitCondition("devices load") { create.isEnabled }

        let segmented = try XCTUnwrap(find("guest-segment", in: section.view, as: RCSegmentedControl.self))
        segmented.onChange?(1)
        try await awaitCondition("ended segment shows") { section.segment == .ended }
        section.renderer.renderNow()
        settle()
        XCTAssertTrue(isShown(find("admin-guest-gst_demo_weekend", in: section.view)))
        XCTAssertTrue(isShown(find("admin-guest-gst_demo_contractor", in: section.view)))
        let row = try XCTUnwrap(find("admin-guest-gst_demo_weekend", in: section.view, as: RelayAdminGuestGrantRow.self))
        XCTAssertEqual(row.accessibilityCustomActions?.map(\.name), ["Delete from history"])
        XCTAssertEqual(row.accessibilityLabel, "Weekend help")
        XCTAssertTrue(row.accessibilityValue?.hasPrefix("Expired, Studio iPad Pro") == true)
    }

    func testCreateIsDisabledAndExplainedWithoutAnEligibleDevice() async throws {
        let (environment, harness, _) = makeEnvironment()
        for id in ["dev-studio", "dev-kitchen", "dev-rootless"] {
            try await harness.service.relay.revokeDevice(id: id)
        }
        let section = RelayAdminGuestAccessViewController(environment: environment, presentation: .pushed)
        _ = host([section])
        try await awaitCondition("both stores load") { section.listState != nil && environment.relayAdmin.devices.value != nil }
        section.renderer.renderNow()
        settle()
        let create = try XCTUnwrap(find("guest-create", in: section.view, as: RCButton.self))
        XCTAssertFalse(create.isEnabled)
        let note = try XCTUnwrap(find("guest-no-device", in: section.view, as: RCCallout.self))
        XCTAssertTrue(isShown(note))
        XCTAssertEqual(note.text, "An online device with guest access support is required.")
        XCTAssertEqual(create.accessibilityHint, note.text)
    }

    func testRowsKeepTheirViewsAcrossRefreshes() async throws {
        let (environment, _, _) = makeEnvironment()
        let section = RelayAdminGuestAccessViewController(environment: environment, presentation: .pushed)
        _ = host([section])
        try await awaitCondition("grants load") { section.listState != nil }
        section.renderer.renderNow()
        let before = try XCTUnwrap(find("admin-guest-gst_demo_neighbor", in: section.view))
        await environment.relayAdmin.guests.refresh()
        section.renderer.renderNow()
        XCTAssertTrue(find("admin-guest-gst_demo_neighbor", in: section.view) === before, "Refreshes diff into the same row")
    }

    func testLongNamesWrapInsideNarrowRows() throws {
        let label = String(repeating: "Weekend visitor ", count: 5).trimmingCharacters(in: .whitespaces)
        let device = String(repeating: "Living room iPad ", count: 5).trimmingCharacters(in: .whitespaces)
        var grant = RelayAdminGuestGrant(id: "gst_long", status: .invited)
        grant.label = String(label.prefix(80))
        grant.deviceName = String(device.prefix(80))
        grant.permissions = ["screen.view"]
        grant.expiresAt = Int64(Date().timeIntervalSince1970) + 3_600
        grant.claimDeadline = Int64(Date().timeIntervalSince1970) + 600
        let row = RelayAdminGuestGrantRow()
        row.configure(RelayAdminGuestListState.row(grant, now: Date()), busy: false, animated: false)
        for width: CGFloat in [280, 320, 390] {
            let height = row.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
            row.frame = CGRect(x: 0, y: 0, width: width, height: height)
            row.layoutIfNeeded()
            for subview in row.subviews where !subview.isHidden {
                XCTAssertLessThanOrEqual(subview.frame.maxX, width + 0.5, "Nothing runs off a \(width) pt row")
                XCTAssertLessThanOrEqual(subview.frame.maxY, height + 0.5)
                XCTAssertGreaterThanOrEqual(subview.frame.minX, -0.5)
            }
        }
    }

    // MARK: Create

    func testCreatingALinkAsksForTheOwnerAndReplacesTheFormWithTheInvitation() async throws {
        let (environment, harness, auth) = makeEnvironment()
        await environment.relayAdmin.devices.refresh()
        let form = RelayAdminGuestCreateViewController(environment: environment)
        let navigation = host([form])
        try await awaitCondition("a device is preselected") { form.deviceID == "dev-studio" }
        XCTAssertEqual(form.selection, ["screen.view"])
        XCTAssertEqual(form.lifetime, 3_600)

        // Expand Input and check Touch, as a thumb would.
        let input = try XCTUnwrap(find("guest-category-input", in: form.view, as: RelayAdminGuestCategoryRow.self))
        input.sendActions(for: .touchUpInside)
        let touch = try XCTUnwrap(find("guest-permission-input.touch", in: form.view, as: RCCheckRow.self))
        touch.sendActions(for: .touchUpInside)
        XCTAssertEqual(form.selection, ["screen.view", "input.touch"])

        form.submit()
        try await awaitCondition("the invitation replaces the form") {
            navigation.topViewController is RelayAdminGuestInvitationViewController && navigation.transitionCoordinator == nil
        }
        XCTAssertFalse(navigation.viewControllers.contains(form), "Back from the invitation skips the filled form")
        XCTAssertEqual(auth.reasons, ["create a guest link for “Studio iPad Pro”"])
        XCTAssertEqual(harness.service.count("createGuestGrant"), 1)
        let invitation = try XCTUnwrap(navigation.topViewController as? RelayAdminGuestInvitationViewController)
        XCTAssertTrue(invitation.invitationURL?.hasPrefix("https://relay.example.net/share/") == true)
        let grants = try await harness.service.relay.guestGrants()
        let created = try XCTUnwrap(grants.first)
        XCTAssertEqual(created.permissions, ["screen.view", "input.touch"])
        XCTAssertEqual(created.label, "Guest")

        navigation.popViewController(animated: false)
        try await awaitCondition("the invitation closes") { navigation.topViewController !== invitation }
        settle()
        XCTAssertNil(invitation.invitationURL, "The link is dropped when its screen closes")
    }

    func testCancellingTheOwnerPromptCreatesNothing() async throws {
        let (environment, harness, auth) = makeEnvironment(auth: .cancelled)
        await environment.relayAdmin.devices.refresh()
        let form = RelayAdminGuestCreateViewController(environment: environment)
        let navigation = host([form])
        try await awaitCondition("a device is preselected") { form.deviceID != nil }
        form.submit()
        try await awaitCondition("the prompt was shown") { auth.reasons.count == 1 }
        try await awaitCondition("the form is idle again") { !form.isBusy }
        XCTAssertEqual(harness.service.count("createGuestGrant"), 0)
        XCTAssertTrue(navigation.topViewController === form)
    }

    // MARK: Picker

    func testPickerKeepsBasicDevicesToTheBasicSet() throws {
        let picker = RelayAdminGuestPermissionPicker()
        picker.configure(selection: ["screen.view", "device.info"], operationsSupported: false, deviceName: "Hall iPad", animated: false)
        picker.frame = CGRect(x: 0, y: 0, width: 350, height: picker.sizeThatFits(CGSize(width: 350, height: 10_000)).height)
        picker.layoutIfNeeded()
        let screen = try XCTUnwrap(find("guest-permission-screen.view", in: picker, as: RCCheckRow.self))
        XCTAssertEqual(screen.availability, .disabled, "View screen is fixed on a basic device")
        XCTAssertEqual(screen.trailingCaption, "Required on this device")
        let info = try XCTUnwrap(find("guest-permission-device.info", in: picker, as: RCCheckRow.self))
        XCTAssertEqual(info.availability, .disabledRemovable, "An unsupported choice can only be removed")
        XCTAssertEqual(info.trailingCaption, "Device update required")
        XCTAssertNotNil(find("guest-picker-unsupported", in: picker))
        XCTAssertTrue(isShown(find("guest-basic-device-note", in: picker)))

        var changes: [Set<String>] = []
        picker.onChange = { changes.append($0) }
        info.sendActions(for: .touchUpInside)
        XCTAssertEqual(changes.last, ["screen.view"])
        let snapshot = find("guest-permission-screen.snapshot", in: picker, as: RCCheckRow.self)
        XCTAssertEqual(snapshot?.availability, .disabled, "Unsupported and unchecked cannot be selected")
    }

    func testPickerSearchesAcrossCategories() throws {
        let picker = RelayAdminGuestPermissionPicker()
        picker.configure(selection: ["screen.view"], operationsSupported: true, deviceName: "Hall iPad", animated: false)
        picker.searchField.text = "clipboard"
        picker.searchField.onChange?("clipboard")
        picker.frame = CGRect(x: 0, y: 0, width: 350, height: picker.sizeThatFits(CGSize(width: 350, height: 10_000)).height)
        picker.layoutIfNeeded()
        XCTAssertEqual(picker.state.listTitle, "Search results")
        XCTAssertEqual(picker.state.permissions.map(\.id), ["clipboard.read", "clipboard.write"])
        XCTAssertEqual(find("guest-permission-clipboard.read", in: picker, as: RCCheckRow.self)?.detail, "Clipboard")
    }

    func testPickerUsesColumnsOnWideForms() throws {
        let picker = RelayAdminGuestPermissionPicker()
        picker.configure(selection: ["screen.view"], operationsSupported: true, deviceName: "Hall iPad", animated: false)
        picker.setUsesColumns(true)
        picker.frame = CGRect(x: 0, y: 0, width: 640, height: picker.sizeThatFits(CGSize(width: 640, height: 10_000)).height)
        picker.layoutIfNeeded()
        let camera = try XCTUnwrap(find("guest-category-camera", in: picker, as: RelayAdminGuestCategoryRow.self))
        camera.sendActions(for: .touchUpInside)
        XCTAssertEqual(picker.state.listTitle, "Camera")
        XCTAssertEqual(camera.style, .selectable(selected: true))
        XCTAssertNotNil(find("guest-permission-camera.live", in: picker, as: RCCheckRow.self))
    }

    // MARK: Edit

    func testAConflictOffersReloadAndReloadStartsOverFromTheCurrentGrant() async throws {
        let (environment, harness, _) = makeEnvironment()
        await environment.relayAdmin.guests.refresh()
        await environment.relayAdmin.devices.refresh()
        let grant = try XCTUnwrap(environment.relayAdmin.guests.value?.first { $0.id == "gst_demo_neighbor" })
        let form = RelayAdminGuestEditViewController(environment: environment, grant: grant)
        _ = host([form])
        settle()
        let save = try XCTUnwrap(find("guest-save-permissions", in: form.view, as: RCButton.self))
        XCTAssertFalse(save.isEnabled, "Nothing to save until the selection changes")

        let touch = try XCTUnwrap(find("guest-permission-input.touch", in: form.view, as: RCCheckRow.self))
        touch.sendActions(for: .touchUpInside)
        form.renderer.renderNow()
        XCTAssertTrue(save.isEnabled)

        harness.service.fail("updateGuestPermissions", with: ControllerClientError.http(status: 409, code: "guest_permissions_changed"))
        form.submit()
        let conflict = try XCTUnwrap(find("guest-conflict", in: form.view, as: RCCallout.self))
        try await awaitCondition("the conflict is explained") { !conflict.isHidden }
        form.renderer.renderNow()
        XCTAssertFalse(save.isEnabled)
        XCTAssertEqual(conflict.text, RelayAdminGuestCopy.conflict)

        form.reload()
        try await awaitCondition("reload finishes") { conflict.isHidden }
        XCTAssertEqual(form.selection, Set(grant.permissions), "Reload resets the selection to the current grant")
        XCTAssertEqual(form.picker.state.summary, "3 of 46 selected", "The picker shows the reloaded selection")
        XCTAssertTrue(try XCTUnwrap(find("guest-permission-input.touch", in: form.view, as: RCCheckRow.self)).isChecked, "Touch is checked again")
    }

    func testSavingSendsTheLoadedRevisionAndReportsTheDisconnect() async throws {
        let (environment, harness, auth) = makeEnvironment()
        await environment.relayAdmin.guests.refresh()
        await environment.relayAdmin.devices.refresh()
        let grant = try XCTUnwrap(environment.relayAdmin.guests.value?.first { $0.id == "gst_demo_support" })
        let section = RelayAdminGuestAccessViewController(environment: environment, presentation: .pushed)
        let form = RelayAdminGuestEditViewController(environment: environment, grant: grant)
        let navigation = host([section, form])
        settle()
        form.picker.onChange?(["screen.view", "input.touch"])
        form.renderer.renderNow()
        form.submit()
        try await awaitCondition("the form closes after saving") { navigation.topViewController === section }
        XCTAssertEqual(auth.reasons, ["change permissions for “Support visit”"])
        XCTAssertEqual(harness.service.count("updateGuestPermissions"), 1)
        let stored = try await harness.service.relay.guestGrants()
        let saved = try XCTUnwrap(stored.first { $0.id == "gst_demo_support" })
        XCTAssertEqual(Set(saved.permissions), ["screen.view", "input.touch"])
        XCTAssertEqual(saved.authorizationRevision, grant.authorizationRevision + 1)
    }

    func testAnEndedGrantCannotBeEdited() async throws {
        let (environment, _, _) = makeEnvironment()
        await environment.relayAdmin.guests.refresh()
        let grant = try XCTUnwrap(environment.relayAdmin.guests.value?.first { $0.id == "gst_demo_support" })
        _ = try await environment.relayAdmin.guests.revoke(id: grant.id)
        await environment.relayAdmin.guests.refresh()
        let form = RelayAdminGuestEditViewController(environment: environment, grant: grant)
        _ = host([form])
        settle()
        let callout = try XCTUnwrap(find("guest-conflict", in: form.view, as: RCCallout.self))
        XCTAssertFalse(callout.isHidden)
        XCTAssertEqual(callout.text, RelayAdminGuestCopy.grantEnded)
        XCTAssertFalse(form.picker.isEnabled)
    }
}
