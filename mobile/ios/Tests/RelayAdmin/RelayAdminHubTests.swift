import RctlClient
import UIKit
import XCTest
@testable import Rctl

/// The hub's pure state and its adaptive container.
@MainActor
final class RelayAdminHubTests: XCTestCase {
    // MARK: State

    func testIdentityLineKeepsItsShapeWhileLoading() {
        var snapshot = RelayAdminHubSnapshot()
        snapshot.context = DemoRelayAdminService.context
        let loading = RelayAdminHubState(snapshot)
        XCTAssertEqual(loading.subtitle, "relay.example.net\nLoading relay status…")
        var status = RelayAdminStatus(version: "1.4.0")
        status.uptimeSeconds = 3 * 86_400 + 4 * 3_600
        status.protocolMajor = 1
        status.protocolMinor = 6
        snapshot.status = .loaded(status, at: Date())
        let loaded = RelayAdminHubState(snapshot)
        XCTAssertEqual(loaded.subtitle, "relay.example.net\nVersion 1.4.0 · up 3d 4h · protocol 1.6")
        XCTAssertEqual(loading.subtitle.components(separatedBy: "\n").count, loaded.subtitle.components(separatedBy: "\n").count,
                       "Same line count: nothing below moves when status arrives")
    }

    func testAttentionWaitsForItsReadsAndListsWhatNeedsAction() async throws {
        let service = DemoRelayAdminService(latency: 0)
        var snapshot = RelayAdminHubSnapshot()
        snapshot.context = DemoRelayAdminService.context
        snapshot.status = .loaded(try await service.status(), at: Date())
        XCTAssertFalse(RelayAdminHubState(snapshot).attentionSettled, "Devices and updates are still loading")
        snapshot.devices = .loaded(try await service.devices(), at: Date())
        snapshot.updates = .failed(RelayAdminFailure(message: "Not managed", status: 503, code: "host_updates_not_managed"), previous: nil)
        let state = RelayAdminHubState(snapshot)
        XCTAssertTrue(state.attentionSettled, "A failed read counts as settled")
        XCTAssertEqual(state.attention.map(\.id), ["pending", "device-updates", "incompatible"])
        XCTAssertEqual(state.attention.first?.title, "2 devices awaiting approval")
        XCTAssertEqual(state.attention.first?.section, .devices)

        snapshot.updates = .loaded(try await service.hostUpdates(), at: Date())
        let withUpdate = RelayAdminHubState(snapshot)
        XCTAssertEqual(withUpdate.attention.last?.title, "Relay update available")
        XCTAssertEqual(withUpdate.attention.last?.section, .updates)
        XCTAssertEqual(withUpdate.rows.first { $0.section == .updates }?.trailing, .badge("Available", .signal))
        XCTAssertEqual(withUpdate.rows.first { $0.section == .devices }?.trailing, .badge("2 pending", .signal))
        XCTAssertEqual(withUpdate.rows.map(\.section), RelayAdminSection.hubOrder)
    }

    func testAreaCountsAppearOnceLoaded() async throws {
        let service = DemoRelayAdminService(latency: 0)
        var snapshot = RelayAdminHubSnapshot()
        XCTAssertEqual(RelayAdminHubState.trailing(for: .controllers, snapshot: snapshot), .none)
        snapshot.controllers = try await service.controllers()
        snapshot.enrollments = try await service.enrollments()
        snapshot.guests = try await service.guestGrants()
        XCTAssertEqual(RelayAdminHubState.trailing(for: .controllers, snapshot: snapshot), .value("3"))
        XCTAssertEqual(RelayAdminHubState.trailing(for: .enrollment, snapshot: snapshot), .value("2"))
        XCTAssertEqual(RelayAdminHubState.trailing(for: .guests, snapshot: snapshot), .value("2"))
        XCTAssertEqual(RelayAdminHubState.trailing(for: .activity, snapshot: snapshot), .none)
    }

    func testOverviewTiles() async throws {
        let status = try await DemoRelayAdminService(latency: 0).status()
        let state = RelayAdminOverviewState(status: status, now: Date())
        XCTAssertEqual(state.tiles.map(\.id), ["online", "pending", "sessions", "version", "protocol", "rootful", "rootless", "retention"])
        XCTAssertEqual(state.tiles.first?.value, "5 / 8")
        XCTAssertEqual(state.tiles.first { $0.id == "retention" }?.value, "30 days")
        var unconfigured = status
        unconfigured.updateConfigured = false
        XCTAssertEqual(RelayAdminOverviewState(status: unconfigured, now: Date()).tiles.first { $0.id == "rootful" }?.value, "Off")
    }

    // MARK: Container

    func testWidthChangesSwitchLayoutWithoutRecreatingScreens() throws {
        let environment = makeEnvironment()
        let hub = RelayAdminViewController(environment: environment, section: .devices)
        let host = TraitHost(child: hub)
        defer { host.tearDown() }

        host.resize(width: 1024, horizontal: .regular)
        XCTAssertEqual(hub.layout, .regular)
        let detail = try XCTUnwrap(hub.detail)
        XCTAssertTrue(detail is RelayAdminDevicesViewController)
        XCTAssertEqual(detail.presentation, .embedded)
        XCTAssertTrue(detail.parent === hub)
        let hubContent = hub.view.subviews

        host.resize(width: 390, horizontal: .compact)
        XCTAssertEqual(hub.layout, .compact)
        XCTAssertNil(hub.detail?.parent, "The area leaves the column")

        host.resize(width: 1024, horizontal: .regular)
        XCTAssertEqual(hub.layout, .regular)
        XCTAssertTrue(hub.detail === detail, "The same screen comes back, with its state")
        XCTAssertTrue(hub.view.subviews.elementsEqual(hubContent, by: ===), "The hub's own views are never rebuilt")

        hub.select(.sessions, animated: false)
        XCTAssertTrue(hub.detail is RelayAdminSessionsViewController)
        XCTAssertTrue(detail.parent == nil, "The previous area is detached")
    }

    func testARegularSizeClassIsNotEnoughOnANarrowWindow() {
        let environment = makeEnvironment()
        let hub = RelayAdminViewController(environment: environment, section: nil)
        let host = TraitHost(child: hub)
        defer { host.tearDown() }
        host.resize(width: 678, horizontal: .regular)
        XCTAssertEqual(hub.layout, .compact, "Half of a large iPad stays one column")
        XCTAssertNil(hub.detail)
        host.resize(width: 834, horizontal: .regular)
        XCTAssertEqual(hub.layout, .regular)
        XCTAssertTrue(hub.detail is RelayAdminOverviewViewController, "Overview is the default area")
    }

    func testCollapsingMovesAChosenAreaOntoTheStack() throws {
        let environment = makeEnvironment()
        let hub = RelayAdminViewController(environment: environment, section: nil)
        let navigation = RCNavigationController(rootViewController: UIViewController())
        navigation.pushViewController(hub, animated: false)
        let host = TraitHost(child: navigation)
        defer { host.tearDown() }
        host.resize(width: 1024, horizontal: .regular)
        XCTAssertEqual(hub.layout, .regular)
        hub.select(.controllers, animated: false)
        let chosen = try XCTUnwrap(hub.detail)

        host.resize(width: 390, horizontal: .compact)
        XCTAssertEqual(hub.layout, .compact)
        XCTAssertTrue(navigation.viewControllers.last === chosen, "The chosen area stays on screen")
        XCTAssertEqual(chosen.presentation, .pushed)

        host.resize(width: 1024, horizontal: .regular)
        XCTAssertTrue(navigation.viewControllers.last === hub, "Expanding takes it back into the column")
        XCTAssertTrue(hub.detail === chosen)
        XCTAssertEqual(chosen.presentation, .embedded)
    }

    private func makeEnvironment() -> AppEnvironment {
        let suite = "rctl.tests.hub.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let harness = RelayAdminModelHarness()
        retained.append(harness)
        return AppEnvironment(
            appModel: makeIsolatedControllerAppModel(),
            localDevices: LocalDevicesModel(defaults: defaults),
            appearance: RCAppearanceStore(defaults: defaults),
            relayAdmin: harness.model,
            deviceOwnerAuthentication: StubDeviceOwnerAuthentication()
        )
    }

    private var retained: [RelayAdminModelHarness] = []
}

/// Hosts a controller in a window with a forced horizontal size class.
@MainActor
private final class TraitHost {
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

    func resize(width: CGFloat, horizontal: UIUserInterfaceSizeClass) {
        parent.setOverrideTraitCollection(UITraitCollection(horizontalSizeClass: horizontal), forChild: child)
        window.frame = CGRect(x: 0, y: 0, width: width, height: 900)
        parent.view.frame = window.bounds
        child.view.frame = parent.view.bounds
        window.layoutIfNeeded()
        // Layout switches made while visible land on the next turn.
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        window.layoutIfNeeded()
    }

    func tearDown() {
        window.isHidden = true
        window.rootViewController = nil
    }
}
