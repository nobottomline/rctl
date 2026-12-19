import RctlClient
import XCTest
@testable import Rctl

/// The Devices section, the device detail, diagnostics and the local access
/// sheet over the scripted demo relay, found by accessibility identifier.
@MainActor
final class RelayAdminDevicesScreenTests: XCTestCase {
    private var harness: RelayAdminModelHarness!
    private var auth: StubDeviceOwnerAuthentication!
    private var hosts: [ScreenHost] = []

    override func setUp() async throws {
        harness = RelayAdminModelHarness()
        auth = StubDeviceOwnerAuthentication(result: .authorized)
    }

    override func tearDown() async throws {
        hosts.forEach { $0.tearDown() }
        hosts = []
    }

    private func makeEnvironment() -> AppEnvironment {
        let suite = "rctl.tests.admin-devices.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return AppEnvironment(
            appModel: makeIsolatedControllerAppModel(),
            localDevices: LocalDevicesModel(defaults: defaults),
            appearance: RCAppearanceStore(defaults: defaults),
            relayAdmin: harness.model,
            deviceOwnerAuthentication: auth
        )
    }

    private func host(_ controller: UIViewController, width: CGFloat = 390, regular: Bool = false) -> ScreenHost {
        let host = ScreenHost(child: controller)
        host.resize(width: width, regular: regular)
        hosts.append(host)
        return host
    }

    private func views(in root: UIView) -> [UIView] { [root] + root.subviews.flatMap(views(in:)) }

    private func visible(_ identifier: String, in root: UIView) -> UIView? {
        views(in: root).first { $0.accessibilityIdentifier == identifier && !hidden($0) }
    }

    private func hidden(_ view: UIView) -> Bool {
        var current: UIView? = view
        while let candidate = current {
            if candidate.isHidden || candidate.alpha == 0 { return true }
            current = candidate.superview
        }
        return false
    }

    private func loadDevices() async {
        await harness.model.devices.refresh()
        await harness.model.overview.refresh()
    }

    private func settle(_ host: ScreenHost) {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        host.window.layoutIfNeeded()
    }

    // MARK: List

    func testListGroupsDevicesWithNoticesAndSpokenStatus() async throws {
        await loadDevices()
        let screen = RelayAdminDevicesViewController(environment: makeEnvironment(), presentation: .pushed)
        let host = host(screen)
        settle(host)

        XCTAssertNotNil(visible("admin-devices-banner-pending", in: screen.view))
        XCTAssertNotNil(visible("admin-devices-banner-incompatible", in: screen.view))
        XCTAssertNil(visible("admin-devices-banner-legacy", in: screen.view), "The legacy notice gives way to the rejection notice")
        for group in ["pending", "approved", "revoked"] {
            XCTAssertNotNil(visible("admin-devices-group-\(group)", in: screen.view), group)
        }
        let pendingGroup = try XCTUnwrap(visible("admin-devices-group-pending", in: screen.view))
        XCTAssertNotNil(views(in: pendingGroup).first { $0.accessibilityIdentifier == "admin-device-dev-hall" })

        let kitchen = try XCTUnwrap(visible("admin-device-dev-kitchen", in: screen.view) as? RCListRow)
        XCTAssertEqual(kitchen.accessibilityLabel, "Kitchen iPad")
        XCTAssertEqual(kitchen.accessibilityValue, "rctl 0.4.1 → 0.4.2, Update available")
        let lent = try XCTUnwrap(visible("admin-device-dev-lent", in: screen.view) as? RCListRow)
        XCTAssertFalse(lent.content.appearsEnabled)
        XCTAssertLessThanOrEqual(kitchen.convert(kitchen.bounds, to: screen.view).maxX, screen.view.bounds.width)
    }

    func testRowMenusAndVoiceOverActionsOfferTheDeviceActions() async throws {
        await loadDevices()
        let screen = RelayAdminDevicesViewController(environment: makeEnvironment(), presentation: .pushed)
        let host = host(screen)
        settle(host)

        let pendingMenu = try XCTUnwrap(screen.contextMenus["dev-hall"]?.provider())
        XCTAssertEqual(pendingMenu.flatMap(\.items).map(\.title), ["View details", "Approve device", "Copy device ID", "Delete device"])
        XCTAssertEqual(pendingMenu.last?.items.map(\.role), [.destructive], "Destructive actions sit apart, last")

        let rootlessMenu = try XCTUnwrap(screen.contextMenus["dev-rootless"]?.provider())
        XCTAssertTrue(rootlessMenu.flatMap(\.items).contains { $0.title == "Update device…" }, "The rootless lane has a newer release")

        let row = try XCTUnwrap(visible("admin-device-dev-hall", in: screen.view))
        XCTAssertEqual(row.accessibilityCustomActions?.map(\.name), ["Approve device", "Copy device ID", "Delete device"])
        let studio = try XCTUnwrap(visible("admin-device-dev-studio", in: screen.view))
        XCTAssertEqual(studio.accessibilityCustomActions?.map(\.name), ["Revoke access", "Local network access", "Copy device ID", "Delete device"])
    }

    /// An offline pending device would lose its credential if approved
    /// (the relay can deliver it only to a connected device), so Approve
    /// stays visible but disabled, with the reason, in the menu and the detail.
    func testOfflinePendingDeviceShowsApprovalDisabledWithTheReason() async throws {
        await loadDevices()
        let screen = RelayAdminDevicesViewController(environment: makeEnvironment(), presentation: .pushed)
        settle(host(screen))

        let menu = try XCTUnwrap(screen.contextMenus["dev-guestroom"]?.provider())
        let approve = try XCTUnwrap(menu.flatMap(\.items).first { $0.title == "Approve device" })
        XCTAssertFalse(approve.isEnabled)
        XCTAssertEqual(approve.subtitle, RelayAdminDeviceCopy.approvalNeedsConnectionShort)
        let onlineApprove = try XCTUnwrap(screen.contextMenus["dev-hall"]?.provider()?.flatMap(\.items).first { $0.title == "Approve device" })
        XCTAssertTrue(onlineApprove.isEnabled, "An online pending device can be approved")
        XCTAssertNil(onlineApprove.subtitle)
        let row = try XCTUnwrap(visible("admin-device-dev-guestroom", in: screen.view))
        XCTAssertEqual(row.accessibilityCustomActions?.map(\.name), ["Copy device ID", "Delete device"], "VoiceOver offers only what can run")

        let detail = RelayAdminDeviceDetailViewController(environment: makeEnvironment(), deviceID: "dev-guestroom")
        settle(host(detail))
        let action = try XCTUnwrap(visible("admin-device-action-approve", in: detail.view) as? RCListRow)
        XCTAssertFalse(action.isEnabled)
        XCTAssertFalse(action.content.appearsEnabled)
        XCTAssertEqual(action.content.detail, RelayAdminDeviceCopy.approvalNeedsConnection)

        // A stale menu or a device that dropped off still never reaches the relay.
        let device = try XCTUnwrap(harness.model.devices.device(id: "dev-guestroom"))
        let approved = await RelayAdminDeviceActions(host: detail).approve(device)
        XCTAssertFalse(approved)
        XCTAssertEqual(harness.service.count("approveDevice"), 0)
        XCTAssertTrue(auth.reasons.isEmpty, "No device-owner prompt for an approval that cannot run")
    }

    /// Approving, updating and respringing ask for the device owner after the
    /// confirmation; revoking and deleting only confirm.
    func testOwnerIsAskedForGrantsButNotForRemovals() async throws {
        await loadDevices()
        let screen = RelayAdminDevicesViewController(environment: makeEnvironment(), presentation: .pushed)
        let host = host(screen)
        settle(host)
        let actions = RelayAdminDeviceActions(host: screen)
        func run(_ title: String, _ action: @escaping @MainActor () async -> Void) async throws {
            let task = Task { await action() }
            try await confirmDialog(title, in: host.window)
            await task.value
        }
        let hall = try XCTUnwrap(harness.model.devices.device(id: "dev-hall"))
        try await run("Approve device") { await actions.approve(hall) }
        XCTAssertEqual(auth.reasons, ["approve “Hall iPad”"])
        let kitchen = try XCTUnwrap(harness.model.devices.device(id: "dev-kitchen"))
        try await run("Start update") { _ = await actions.update(kitchen) }
        let studio = try XCTUnwrap(harness.model.devices.device(id: "dev-studio"))
        try await run("Restart SpringBoard") { await actions.respring(studio) }
        XCTAssertEqual(auth.reasons.count, 3)
        try await run("Revoke access") { await actions.revoke(studio) }
        let lent = try XCTUnwrap(harness.model.devices.device(id: "dev-lent"))
        try await run("Delete device") { await actions.delete(lent) }
        XCTAssertEqual(auth.reasons.count, 3, "Removals are never slowed down by a prompt")
        XCTAssertEqual(harness.service.count("revokeDevice"), 1)
        XCTAssertEqual(harness.service.count("deleteDevice"), 1)
    }

    /// Taps the dialog button titled `title` once the dialog is on screen.
    private func confirmDialog(_ title: String, in window: UIWindow) async throws {
        var button: RCButton?
        try await awaitCondition("dialog with \(title)") {
            button = self.views(in: window).compactMap { $0 as? RCButton }.first { $0.title == title && $0.window != nil && !self.hidden($0) }
            return button != nil
        }
        try await Task.sleep(seconds: 0.4)
        button?.sendActions(for: .touchUpInside)
        try await Task.sleep(seconds: 0.6)
    }

    func testARunningMutationShowsProgressOnItsRowAndBlocksOtherActions() async throws {
        await loadDevices()
        let screen = RelayAdminDevicesViewController(environment: makeEnvironment(), presentation: .pushed)
        let host = host(screen)
        settle(host)

        harness.service.hold("approveDevice")
        let approval = Task { try? await harness.model.devices.approve(id: "dev-hall") }
        try await awaitCondition("approval is waiting") { self.harness.service.isWaiting("approveDevice") }
        screen.renderer.renderNow()
        let row = try XCTUnwrap(visible("admin-device-dev-hall", in: screen.view) as? RCListRow)
        XCTAssertEqual(row.content.trailing, .badgeAndChevron(text: "Pending", tone: .attention, busy: true))
        let menu = try XCTUnwrap(screen.contextMenus["dev-hall"]?.provider())
        XCTAssertFalse(menu.flatMap(\.items).first { $0.title == "Delete device" }?.isEnabled ?? true, "No second action while one runs")
        XCTAssertEqual(row.accessibilityCustomActions?.map(\.name), ["Copy device ID"])

        harness.service.release("approveDevice")
        await approval.value
        try await awaitCondition("the list reloads") { self.harness.model.devices.device(id: "dev-hall")?.status == .approved }
        screen.renderer.renderNow()
        settle(host)
        let approvedGroup = try XCTUnwrap(visible("admin-devices-group-approved", in: screen.view))
        XCTAssertNotNil(views(in: approvedGroup).first { $0.accessibilityIdentifier == "admin-device-dev-hall" }, "The device moves to Approved")
    }

    func testCopyingTheIDStaysOnThisPhoneAndExpires() async throws {
        await loadDevices()
        let screen = RelayAdminDevicesViewController(environment: makeEnvironment(), presentation: .pushed)
        _ = host(screen)
        let pasteboard = RecordingPasteboard()
        let device = try XCTUnwrap(harness.model.devices.device(id: "dev-studio"))
        RelayAdminDeviceActions(host: screen).copyID(device, to: pasteboard)
        XCTAssertEqual(pasteboard.items.first?[SecretPasteboard.plainTextType] as? String, "dev-studio")
        XCTAssertEqual(pasteboard.options[.localOnly] as? Bool, true)
        XCTAssertNotNil(pasteboard.options[.expirationDate] as? Date)
    }

    func testEmptyAndFailedListsUseTheSectionStates() async {
        harness.service.fail("devices", with: ControllerClientError.http(status: 502, code: "device_unreachable"))
        await harness.model.devices.refresh()
        let screen = RelayAdminDevicesViewController(environment: makeEnvironment(), presentation: .pushed)
        _ = host(screen)
        guard case let .failed(failure) = screen.contentPhase() else { return XCTFail("A first load failure shows the error") }
        XCTAssertFalse(failure.message.contains("_"))

        await harness.model.devices.refresh()
        XCTAssertEqual(screen.contentPhase(), .content)
        harness.service.fail("devices", with: URLError(.notConnectedToInternet))
        await harness.model.devices.refresh()
        XCTAssertEqual(screen.contentPhase(), .content, "A later failure keeps the list")
        XCTAssertNotNil(screen.staleResourceDate(), "and marks it stale")
    }

    // MARK: Detail

    func testDetailOffersTheDevicesActionsAndLoadsLiveInfo() async throws {
        await loadDevices()
        let environment = makeEnvironment()
        let screen = RelayAdminDeviceDetailViewController(environment: environment, deviceID: "dev-kitchen")
        let host = host(screen)
        try await awaitCondition("live info loads") { screen.detail.info.hasLoaded }
        screen.renderer.renderNow()
        settle(host)

        for action in ["localAccess", "update", "respring", "revoke", "delete"] {
            XCTAssertNotNil(visible("admin-device-action-\(action)", in: screen.view), action)
        }
        XCTAssertNil(visible("admin-device-action-approve", in: screen.view))
        XCTAssertNil(visible("admin-device-action-openRemote", in: screen.view), "This phone does not have the device in its own list")
        XCTAssertNotNil(visible("admin-device-live-model", in: screen.view))
        XCTAssertNotNil(visible("admin-device-diagnostics", in: screen.view))
        let badges = try XCTUnwrap(visible("admin-device-badges", in: screen.view))
        XCTAssertEqual(badges.accessibilityLabel, "Approved, Online, Update available")
        let danger = try XCTUnwrap(visible("admin-device-danger", in: screen.view))
        XCTAssertNotNil(views(in: danger).first { $0.accessibilityIdentifier == "admin-device-action-respring" }, "Respring sits in the danger zone")
    }

    func testDetailOfAnOfflineDeviceDoesNotReadTheDevice() async throws {
        await loadDevices()
        let screen = RelayAdminDeviceDetailViewController(environment: makeEnvironment(), deviceID: "dev-workshop")
        let host = host(screen)
        settle(host)
        try await Task.sleep(seconds: 0.1)
        XCTAssertEqual(harness.service.count("deviceInfo"), 0, "An offline device is not asked for live info")
        let notice = try XCTUnwrap(visible("admin-device-live-notice", in: screen.view))
        XCTAssertEqual(notice.accessibilityLabel, "Device is offline — live info unavailable.")
        XCTAssertNil(visible("admin-device-action-respring", in: screen.view))
    }

    func testDetailOfADeletedDeviceSaysSo() async throws {
        await loadDevices()
        let screen = RelayAdminDeviceDetailViewController(environment: makeEnvironment(), deviceID: "dev-lent")
        _ = host(screen)
        try await harness.model.devices.delete(id: "dev-lent")
        try await awaitCondition("the list reloads") { self.harness.model.devices.device(id: "dev-lent") == nil }
        guard case let .empty(empty) = screen.contentPhase() else { return XCTFail("Expected the removed state") }
        XCTAssertEqual(empty.title, "Device removed")
    }

    func testDetailSplitsFactsAndActionsOnWideWindows() async throws {
        await loadDevices()
        let screen = RelayAdminDeviceDetailViewController(environment: makeEnvironment(), deviceID: "dev-studio")
        let host = host(screen, width: 1180, regular: true)
        try await awaitCondition("live info loads") { screen.detail.info.hasLoaded }
        screen.renderer.renderNow()
        settle(host)
        let live = try XCTUnwrap(visible("admin-device-live", in: screen.view))
        let actions = try XCTUnwrap(visible("admin-device-actions", in: screen.view))
        let liveFrame = live.convert(live.bounds, to: screen.view)
        let actionsFrame = actions.convert(actions.bounds, to: screen.view)
        XCTAssertGreaterThan(actionsFrame.minX, liveFrame.maxX, "Actions sit to the right of the facts")
        let badges = try XCTUnwrap(visible("admin-device-badges", in: screen.view))
        XCTAssertEqual(actionsFrame.minY, badges.convert(badges.bounds, to: screen.view).minY, accuracy: 1, "Both columns start at the top")
        XCTAssertLessThanOrEqual(actionsFrame.maxX, screen.view.bounds.width - RCLayout.gutter + 0.5)

        host.resize(width: 600, regular: true)
        settle(host)
        let narrowLive = live.convert(live.bounds, to: screen.view)
        let narrowActions = actions.convert(actions.bounds, to: screen.view)
        XCTAssertEqual(narrowActions.minX, narrowLive.minX, accuracy: 0.5, "A narrow window stacks one column")
        XCTAssertGreaterThan(narrowActions.minY, narrowLive.maxY)
    }

    func testDiagnosticsListsReportedCategoriesAndCopiesIdentifiers() async throws {
        await loadDevices()
        let detail = harness.model.devices.detail(for: "dev-studio")
        let screen = RelayAdminDeviceDiagnosticsViewController(environment: makeEnvironment(), deviceID: "dev-studio", detail: detail)
        let host = host(screen)
        try await awaitCondition("diagnostics load") { detail.info.hasLoaded && detail.diagnostics.hasLoaded }
        screen.renderer.renderNow()
        settle(host)
        for identifier in ["admin-diagnostics-hardware", "admin-diagnostics-system", "admin-diagnostics-identity",
                           "admin-diagnostics-network", "admin-diagnostics-capture", "admin-diagnostics-daemon"] {
            XCTAssertNotNil(visible(identifier, in: screen.view), identifier)
        }
        let udid = try XCTUnwrap(visible("admin-diagnostics-identity-udid", in: screen.view) as? RCKeyValueRow)
        XCTAssertTrue(udid.isCopyable)
        XCTAssertNil(visible("admin-diagnostics-status", in: screen.view), "No placeholder once categories arrived")
    }

    // MARK: Local network access

    private func makeSheet(_ deviceID: String, host screen: AdminSectionViewController) throws -> (RelayAdminDeviceLocalAccessViewController, RelayAdminDeviceDetail) {
        let device = try XCTUnwrap(harness.model.devices.device(id: deviceID))
        let detail = harness.model.devices.detail(for: deviceID)
        let sheet = RelayAdminDeviceLocalAccessViewController(device: device, detail: detail, host: screen, onApplied: nil)
        sheet.loadViewIfNeeded()
        sheet.view.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
        sheet.view.layoutIfNeeded()
        return (sheet, detail)
    }

    private func tap(_ identifier: String, in sheet: UIViewController) throws {
        let control = try XCTUnwrap(views(in: sheet.view).first { $0.accessibilityIdentifier == identifier } as? UIControl, identifier)
        control.sendActions(for: .touchUpInside)
    }

    func testUnchangedModeClosesWithoutARequest() async throws {
        await loadDevices()
        let screen = RelayAdminDevicesViewController(environment: makeEnvironment(), presentation: .pushed)
        _ = host(screen)
        let (sheet, detail) = try makeSheet("dev-studio", host: screen)
        let lan = try XCTUnwrap(views(in: sheet.view).first { $0.accessibilityIdentifier == "admin-local-access-lan" })
        try await awaitCondition("the current mode loads and selects LAN") {
            detail.localAccess.hasLoaded && lan.accessibilityTraits.contains(.selected)
        }
        XCTAssertTrue(lan.accessibilityTraits.contains(.selected), "The current mode starts selected")
        try tap("admin-local-access-apply", in: sheet)
        try await Task.sleep(seconds: 0.05)
        XCTAssertEqual(harness.service.count("setDeviceLocalAccess"), 0)
        XCTAssertTrue(auth.reasons.isEmpty, "Nothing changes, so nothing asks for the owner")
    }

    func testRelayOnlyAsksForTheOwnerAndExplainsARefusal() async throws {
        await loadDevices()
        let screen = RelayAdminDevicesViewController(environment: makeEnvironment(), presentation: .pushed)
        _ = host(screen)
        let (sheet, detail) = try makeSheet("dev-studio", host: screen)
        try await awaitCondition("the current mode loads") { detail.localAccess.hasLoaded }
        try tap("admin-local-access-relay-only", in: sheet)
        let warning = try XCTUnwrap(views(in: sheet.view).first { $0.accessibilityIdentifier == "admin-local-access-warning" })
        XCTAssertFalse(warning.isHidden, "Relay only explains what stops working")

        auth.result = .cancelled
        try tap("admin-local-access-apply", in: sheet)
        try await awaitCondition("the owner was asked") { self.auth.reasons.count == 1 }
        try await Task.sleep(seconds: 0.05)
        XCTAssertEqual(harness.service.count("setDeviceLocalAccess"), 0, "Cancelling the prompt aborts quietly")
        XCTAssertEqual(auth.reasons.first, "change local network access on “Studio iPad Pro”")

        auth.result = .authorized
        harness.service.fail("setDeviceLocalAccess", with: ControllerClientError.http(status: 409, code: "approved_relay_required"))
        try tap("admin-local-access-apply", in: sheet)
        let error = try XCTUnwrap(views(in: sheet.view).first { $0.accessibilityIdentifier == "admin-local-access-error" } as? RCCallout)
        try await awaitCondition("the refusal is explained") { !error.isHidden }
        XCTAssertTrue(error.text.contains("approved relay"))
        XCTAssertFalse(error.text.contains("_"))
        XCTAssertEqual(harness.service.count("setDeviceLocalAccess"), 1, "No automatic retry")
        // The request may have reached the device: the mode is read again
        // before Apply is offered, and the pick returns to what it reports.
        try await awaitCondition("the mode was read again") { self.harness.service.count("deviceLocalAccess") >= 2 }
        let apply = try XCTUnwrap(views(in: sheet.view).first { $0.accessibilityIdentifier == "admin-local-access-apply" } as? UIControl)
        try await awaitCondition("Apply is offered again") { apply.isEnabled }
    }

    /// The relay's answer is the new mode: the detail shows it at once,
    /// before the delayed re-read.
    func testAppliedModeIsShownFromTheRelaysAnswer() async throws {
        await loadDevices()
        let screen = RelayAdminDevicesViewController(environment: makeEnvironment(), presentation: .pushed)
        _ = host(screen)
        let (sheet, detail) = try makeSheet("dev-studio", host: screen)
        try await awaitCondition("the current mode loads") { detail.localAccess.hasLoaded }
        let reads = harness.service.count("deviceLocalAccess")
        try tap("admin-local-access-relay-only", in: sheet)
        try tap("admin-local-access-apply", in: sheet)
        try await awaitCondition("applied") { self.harness.service.count("setDeviceLocalAccess") == 1 }
        try await awaitCondition("the answer is stored") { detail.localAccess.value?.enabled == false }
        XCTAssertEqual(harness.service.count("deviceLocalAccess"), reads, "No read needed to show the new mode")
    }

    /// A failed apply may have reached the device; if reading the mode again
    /// fails too, the stored mode is not trusted and Apply always sends.
    func testAFailedApplyAndRereadNeverSkipTheRequest() async throws {
        await loadDevices()
        let screen = RelayAdminDevicesViewController(environment: makeEnvironment(), presentation: .pushed)
        _ = host(screen)
        let (sheet, detail) = try makeSheet("dev-studio", host: screen)
        try await awaitCondition("the current mode loads") { detail.localAccess.hasLoaded }
        let stored = detail.localAccess.value?.enabled ?? true
        harness.service.fail("setDeviceLocalAccess", with: URLError(.timedOut))
        harness.service.fail("deviceLocalAccess", with: URLError(.timedOut))
        try tap(stored ? "admin-local-access-relay-only" : "admin-local-access-lan", in: sheet)
        try tap("admin-local-access-apply", in: sheet)
        try await awaitCondition("apply failed") { self.harness.service.count("setDeviceLocalAccess") == 1 }
        try await awaitCondition("reread finished") { detail.localAccess.state.failure != nil && !detail.localAccess.state.isLoading }
        // Picking the mode the store still remembers must send, not close.
        try tap(stored ? "admin-local-access-lan" : "admin-local-access-relay-only", in: sheet)
        let apply = try XCTUnwrap(views(in: sheet.view).first { $0.accessibilityIdentifier == "admin-local-access-apply" } as? UIControl)
        try await awaitCondition("Apply is offered again") { apply.isEnabled }
        try tap("admin-local-access-apply", in: sheet)
        try await awaitCondition("sent again") { self.harness.service.count("setDeviceLocalAccess") == 2 }
    }
}

/// Hosts a screen in a window with a chosen width and horizontal size class.
@MainActor
private final class ScreenHost {
    let window: UIWindow
    private let parent = UIViewController()
    private let child: UIViewController

    init(child: UIViewController) {
        self.child = child
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
        } else {
            window = UIWindow(frame: .zero)
        }
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        parent.addChild(child)
        parent.view.addSubview(child.view)
        child.didMove(toParent: parent)
        window.rootViewController = parent
        window.isHidden = false
    }

    func resize(width: CGFloat, regular: Bool) {
        parent.setOverrideTraitCollection(UITraitCollection(horizontalSizeClass: regular ? .regular : .compact), forChild: child)
        window.frame = CGRect(x: 0, y: 0, width: width, height: 900)
        parent.view.frame = window.bounds
        child.view.frame = parent.view.bounds
        window.layoutIfNeeded()
    }

    func tearDown() {
        window.isHidden = true
        window.rootViewController = nil
    }
}

/// Records what would reach the system pasteboard.
@MainActor
private final class RecordingPasteboard: SecretPasteboardWriting {
    private(set) var items: [[String: Any]] = []
    private(set) var options: [UIPasteboard.OptionsKey: Any] = [:]

    func setItems(_ items: [[String: Any]], options: [UIPasteboard.OptionsKey: Any]) {
        self.items = items
        self.options = options
    }
}
