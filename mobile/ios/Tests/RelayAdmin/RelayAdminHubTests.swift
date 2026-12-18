import RctlClient
import UIKit
import XCTest
@testable import Rctl

/// The hub's pure state and its adaptive container.
@MainActor
final class RelayAdminHubTests: XCTestCase {
    // MARK: State

    func testPendingAttentionSaysWhenDevicesMustConnectFirst() {
        func pending(_ id: String, online: Bool) -> RelayAdminDevice {
            var device = RelayAdminDevice(id: id, name: id, status: .pending)
            device.online = online
            return device
        }
        func detail(_ devices: [RelayAdminDevice]) -> String? {
            RelayAdminHubState.attention(status: nil, devices: devices, updates: nil).first { $0.id == "pending" }?.detail
        }
        XCTAssertEqual(detail([pending("a", online: true)]), "Review them in Devices")
        XCTAssertEqual(detail([pending("a", online: false)]), "Offline · turn it on to approve it")
        XCTAssertEqual(detail([pending("a", online: false), pending("b", online: false)]), "Offline · turn them on to approve them")
    }

    func testIdentityLineKeepsItsShapeWhileLoading() {
        var snapshot = RelayAdminHubSnapshot()
        snapshot.context = DemoRelayAdminService.context
        let loading = RelayAdminHubState(snapshot)
        XCTAssertEqual(loading.subtitle, "relay.example.net\nLoading relay status…")
        var status = RelayAdminStatus(version: "1.4.0")
        status.uptimeSeconds = 273_600 // 3 days 4 hours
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
        XCTAssertEqual(state.attention.first?.detail, "1 ready to approve · 1 offline", "Offline devices cannot be approved yet")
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

    // MARK: Transitions

    /// UIKit switches size classes inside a transition whose alongside block
    /// runs before its completion. The chosen area must stay on screen during
    /// the transition and move onto the stack only once it ended.
    func testCollapsingInsideAResizeMovesTheAreaAfterItEnds() throws {
        let environment = makeEnvironment()
        let hub = RelayAdminViewController(environment: environment, section: nil)
        let navigation = RCNavigationController(rootViewController: UIViewController())
        navigation.pushViewController(hub, animated: false)
        let host = TraitHost(child: navigation)
        defer { host.tearDown() }
        host.resize(width: 1024, horizontal: .regular)
        hub.select(.controllers, animated: false)
        let chosen = try XCTUnwrap(hub.detail)

        let coordinator = FakeTransitionCoordinator()
        hub.willTransition(to: UITraitCollection(horizontalSizeClass: .compact), with: coordinator)
        hub.viewWillTransition(to: CGSize(width: 390, height: 900), with: coordinator)
        coordinator.runAnimations()
        XCTAssertEqual(hub.layout, .compact)
        XCTAssertTrue(chosen.parent === hub, "Still shown above the hub while the resize runs")
        XCTAssertFalse(navigation.viewControllers.contains(chosen), "No stack edit inside the transition")

        host.resize(width: 390, horizontal: .compact)
        XCTAssertFalse(navigation.viewControllers.contains(chosen))
        coordinator.complete()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(navigation.viewControllers.last === chosen, "The chosen area is not lost")
        XCTAssertEqual(chosen.presentation, .pushed)
        XCTAssertNil(hub.detail)
    }

    /// Expanding while an area is pushed above the hub adopts that area once
    /// the resize ended, instead of embedding another one beside it.
    func testExpandingInsideAResizeAdoptsThePushedArea() throws {
        let environment = makeEnvironment()
        let hub = RelayAdminViewController(environment: environment, section: nil)
        let pushed = RelayAdminScreens.make(.controllers, environment: environment, presentation: .pushed)
        let navigation = RCNavigationController(rootViewController: UIViewController())
        navigation.setViewControllers([navigation.viewControllers[0], hub, pushed], animated: false)
        let host = TraitHost(child: navigation)
        defer { host.tearDown() }
        host.resize(width: 390, horizontal: .compact)
        hub.loadViewIfNeeded()

        let coordinator = FakeTransitionCoordinator()
        hub.willTransition(to: UITraitCollection(horizontalSizeClass: .regular), with: coordinator)
        hub.viewWillTransition(to: CGSize(width: 1024, height: 900), with: coordinator)
        coordinator.runAnimations()
        XCTAssertEqual(hub.layout, .regular)
        XCTAssertTrue(navigation.viewControllers.last === pushed, "Untouched until the resize ends")
        XCTAssertNil(hub.detail, "No second area embedded meanwhile")

        host.resize(width: 1024, horizontal: .regular)
        coordinator.complete()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(navigation.viewControllers.last === hub)
        XCTAssertTrue(hub.detail === pushed, "The same screen, with its state")
        XCTAssertEqual(pushed.presentation, .embedded)
    }

    /// A layout switch that lands while a real navigation transition runs
    /// (here an animated push; `viewWillAppear` during a pop is the same
    /// case) edits the stack only once that transition finished.
    func testALayoutSwitchDuringANavigationTransitionWaitsForIt() async throws {
        let environment = makeEnvironment()
        let hub = RelayAdminViewController(environment: environment, section: nil)
        let navigation = RCNavigationController(rootViewController: UIViewController())
        navigation.pushViewController(hub, animated: false)
        let host = TraitHost(child: navigation)
        defer { host.tearDown() }
        host.resize(width: 1024, horizontal: .regular)
        hub.select(.controllers, animated: false)
        let chosen = try XCTUnwrap(hub.detail)

        let drillDown = UIViewController()
        navigation.pushViewController(drillDown, animated: true)
        XCTAssertNotNil(navigation.transitionCoordinator, "A real push transition is running")
        host.resize(width: 390, horizontal: .compact)
        hub.viewWillAppear(false)
        XCTAssertEqual(hub.layout, .compact)
        if navigation.transitionCoordinator != nil {
            XCTAssertFalse(navigation.viewControllers.contains(chosen), "No stack edit while the transition runs")
        }
        let settled = await waitUntil { navigation.viewControllers.contains(chosen) && navigation.transitionCoordinator == nil }
        XCTAssertTrue(settled, "The chosen area is not lost: \(navigation.viewControllers)")
        let index = try XCTUnwrap(navigation.viewControllers.firstIndex(of: hub))
        XCTAssertTrue(navigation.viewControllers[index + 1] === chosen, "Right above the hub, below the drill-down")
        XCTAssertEqual(chosen.presentation, .pushed)
    }

    // MARK: Layout stability

    /// Attention items arrive after the reads settle; the area list must not
    /// move when they do.
    func testAttentionAppearsBelowTheAreasWithoutMovingThem() async throws {
        let environment = makeEnvironment()
        let hub = RelayAdminViewController(environment: environment, section: nil)
        let host = TraitHost(child: hub)
        defer { host.tearDown() }
        host.resize(width: 390, horizontal: .compact)
        let overview = try XCTUnwrap(hub.view.descendant(withIdentifier: RelayAdminSection.overview.accessibilityIdentifier))
        let updates = try XCTUnwrap(hub.view.descendant(withIdentifier: RelayAdminSection.updates.accessibilityIdentifier))
        let before = overview.convert(overview.bounds, to: hub.view)
        try await awaitCondition("attention shown") { hub.view.descendant(withIdentifier: "admin-attention-pending")?.window != nil }
        host.window.layoutIfNeeded()
        XCTAssertEqual(overview.convert(overview.bounds, to: hub.view).minY, before.minY, accuracy: 0.5)
        let attention = try XCTUnwrap(hub.view.descendant(withIdentifier: "admin-attention-pending"))
        XCTAssertGreaterThan(attention.convert(attention.bounds, to: hub.view).minY, updates.convert(updates.bounds, to: hub.view).maxY)
    }

    func testAreaRowsReserveTheirWidestTrailingContent() {
        let host = ListsTraitHost(category: .large)
        defer { host.tearDown() }
        let row = host.host(AdminSectionRow(section: .devices))
        row.reservedTrailing = RelayAdminViewController.reservedTrailing(for: .devices)
        row.setTrailing(.value("8"), animated: false)
        let count = row.makeLayout(width: 360)
        row.setTrailing(.badge("2 pending", .attention), animated: false)
        let badge = row.makeLayout(width: 360)
        XCTAssertEqual(count.title, badge.title, "The title keeps its width when a badge replaces the count")
        XCTAssertEqual(count.height, badge.height)
    }

    func testAreaRowsStackTheirTrailingContentAtAccessibilitySizes() {
        let host = ListsTraitHost(category: .accessibilityExtraLarge)
        defer { host.tearDown() }
        let row = host.host(AdminSectionRow(section: .devices))
        row.reservedTrailing = RelayAdminViewController.reservedTrailing(for: .devices)
        let empty = row.makeLayout(width: 360)
        XCTAssertTrue(row.isStacked, "The second line is kept before data arrives")
        row.setTrailing(.badge("2 pending", .attention), animated: false)
        let loaded = row.makeLayout(width: 360)
        XCTAssertEqual(empty.height, loaded.height, "Nothing grows when the badge arrives")
        XCTAssertGreaterThanOrEqual(loaded.trailing.minY, loaded.title.maxY, "The badge sits under the title")
        XCTAssertEqual(loaded.trailing.minX, loaded.title.minX)
    }

    /// The trailing slot is kept only while the title still fits beside it;
    /// a narrow column moves the value under the title instead.
    func testAreaRowsStackWhenTheTitleWouldNotFit() {
        let host = ListsTraitHost(category: .extraLarge)
        defer { host.tearDown() }
        let row = host.host(AdminSectionRow(section: .guests))
        row.reservedTrailing = RelayAdminViewController.reservedTrailing(for: .guests)
        row.setTrailing(.value("2"), animated: false)
        XCTAssertFalse(row.isStacked(width: 390))
        XCTAssertTrue(row.isStacked(width: 200))
        let narrow = row.makeLayout(width: 200)
        XCTAssertGreaterThanOrEqual(narrow.trailing.minY, narrow.title.maxY, "The value sits under the title")
        XCTAssertLessThanOrEqual(narrow.title.maxX, 200)
    }

    func testAreaRowsFollowTheLayoutDirectionAndTheirGroup() {
        let host = ListsTraitHost(category: .large)
        defer { host.tearDown() }
        let row = AdminSectionRow(section: .controllers)
        row.semanticContentAttribute = .forceRightToLeft
        let group = host.host(RCListGroupView())
        group.frame = CGRect(x: 0, y: 0, width: 360, height: 200)
        group.setItems([RCListGroupView.Item(id: "row", view: row)], animated: false)
        XCTAssertNotNil(row.groupHighlightHandler, "Separators can hide while the row is pressed")
        XCTAssertNotNil(row.groupSizeHandler)
        row.setTrailing(.value("3"), animated: false)
        group.layoutIfNeeded()
        row.layoutIfNeeded()
        XCTAssertEqual(row.valueAlignmentForTesting, .left, "Counts hug the trailing edge, which is the left in RTL")
        XCTAssertLessThan(row.valueFrameForTesting.midX, row.bounds.midX)
    }

    func testOverviewTilesUseOneColumnAtAccessibilitySizes() {
        XCTAssertEqual(AdminTileGridView.columns(width: 390, traits: UITraitCollection(preferredContentSizeCategory: .large)), 2)
        XCTAssertEqual(AdminTileGridView.columns(width: 600, traits: UITraitCollection(preferredContentSizeCategory: .large)), 3)
        XCTAssertEqual(AdminTileGridView.columns(width: 600, traits: UITraitCollection(preferredContentSizeCategory: .accessibilityMedium)), 1)
    }

    func testAttentionDetailsWrapToTwoLines() {
        let traits = UITraitCollection(traitsFrom: [UITraitCollection(preferredContentSizeCategory: .large),
                                                    UITraitCollection(layoutDirection: .leftToRight)])
        let content = RCListRow.Content(title: "1 device cannot connect", detail: "Protocol no longer supported",
                                        glyph: .triangleAlert, trailing: .chevron, detailLines: 2)
        let narrow = RCListRow.layout(for: content, width: 200, traits: traits)
        XCTAssertEqual(narrow.detailFrame.height, RCTypography.lineHeight(.footnote, compatibleWith: traits) * 2, "Wraps instead of truncating")
        var single = content
        single.detailLines = 1
        XCTAssertEqual(RCListRow.layout(for: single, width: 200, traits: traits).detailFrame.height,
                       max(RCTypography.lineHeight(.footnote, compatibleWith: traits), RCTypography.lineHeight(.monoSmall, compatibleWith: traits)))
    }

    // MARK: Section screens

    func testEmptyStatesShowTheirOwnGlyphAndColumnsCanWiden() throws {
        let environment = makeEnvironment()
        let screen = ProbeSectionViewController(environment: environment)
        let host = TraitHost(child: screen)
        defer { host.tearDown() }
        host.resize(width: 1366, horizontal: .regular)
        screen.phaseToShow = .empty(AdminEmptyState(glyph: .users, title: "No guests", message: "Invite someone."))
        screen.renderer.renderNow()
        XCTAssertEqual(screen.stateGlyphForTesting, .users)
        screen.phaseToShow = .failed(RelayAdminFailure(message: "The relay could not complete this request."))
        screen.renderer.renderNow()
        XCTAssertEqual(screen.stateGlyphForTesting, .circleAlert)

        XCTAssertEqual(ProbeSectionViewController(environment: environment).contentColumnWidth, RCLayout.maxContentWidth, "620 pt by default")
        screen.wideColumn = 2000
        XCTAssertEqual(screen.contentColumnWidth, AdminSectionViewController.maximumWideContentWidth)
        screen.wideColumn = 900
        screen.view.setNeedsLayout()
        screen.view.layoutIfNeeded()
        XCTAssertEqual(screen.contentView.bounds.width, 900, accuracy: 0.5, "A two-column screen gets its wider column")
    }

    // MARK: Closing

    /// Losing access closes a secret screen together with the dialog or
    /// share sheet it presented, and deletes outstanding package files.
    func testClosingAdministrationDismissesTheWholeChain() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rctl-share-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let environment = makeEnvironment(shareFiles: TemporaryShareFiles(root: root))
        let navigation = environment.router.makeRootNavigationController()
        let window = makeSceneWindow()
        window.rootViewController = navigation
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        let hub = RelayAdminViewController(environment: environment, section: nil)
        navigation.pushViewController(hub, animated: false)
        let secret = UIViewController()
        hub.present(secret, animated: false)
        let dialog = UIViewController()
        secret.present(dialog, animated: false)
        let file = try environment.shareFiles.makeFile(named: "rctl-device.deb")

        environment.router.closeRelayAdministration()
        let dismissed = await waitUntil { navigation.presentedViewController == nil && hub.presentedViewController == nil }
        XCTAssertTrue(dismissed, "The secret screen goes too, not only its dialog")
        let popped = await waitUntil { !navigation.viewControllers.contains(hub) }
        XCTAssertTrue(popped)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.directory.path))
    }

    private func makeEnvironment(shareFiles: TemporaryShareFiles? = nil) -> AppEnvironment {
        let suite = "rctl.tests.hub.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let harness = RelayAdminModelHarness()
        retained.append(harness)
        let files = shareFiles ?? TemporaryShareFiles(root: FileManager.default.temporaryDirectory
            .appendingPathComponent("rctl-share-test-\(UUID().uuidString)", isDirectory: true))
        return AppEnvironment(
            appModel: makeIsolatedControllerAppModel(),
            localDevices: LocalDevicesModel(defaults: defaults),
            appearance: RCAppearanceStore(defaults: defaults),
            relayAdmin: harness.model,
            deviceOwnerAuthentication: StubDeviceOwnerAuthentication(),
            shareFiles: files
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

/// A section screen whose phase the test sets.
@MainActor
private final class ProbeSectionViewController: AdminSectionViewController {
    var phaseToShow: AdminContentPhase = .content
    var wideColumn: CGFloat = RCLayout.maxContentWidth

    init(environment: AppEnvironment) {
        super.init(environment: environment, route: .relayAdminSection(.guests), section: .guests, title: "Probe", presentation: .pushed)
    }

    override func contentPhase() -> AdminContentPhase { phaseToShow }
    override var maximumContentWidth: CGFloat { wideColumn }
}

/// A transition coordinator the test drives: alongside animations run when
/// asked, completions when the transition "ends".
@MainActor
private final class FakeTransitionCoordinator: NSObject, UIViewControllerTransitionCoordinator {
    private var animations: [(UIViewControllerTransitionCoordinatorContext) -> Void] = []
    private var completions: [(UIViewControllerTransitionCoordinatorContext) -> Void] = []

    func runAnimations() {
        let pending = animations
        animations.removeAll()
        pending.forEach { $0(self) }
    }

    func complete() {
        let pending = completions
        completions.removeAll()
        pending.forEach { $0(self) }
    }

    func animate(alongsideTransition animation: ((UIViewControllerTransitionCoordinatorContext) -> Void)?,
                 completion: ((UIViewControllerTransitionCoordinatorContext) -> Void)? = nil) -> Bool {
        if let animation { animations.append(animation) }
        if let completion { completions.append(completion) }
        return true
    }

    func animateAlongsideTransition(in view: UIView?, animation: ((UIViewControllerTransitionCoordinatorContext) -> Void)?,
                                    completion: ((UIViewControllerTransitionCoordinatorContext) -> Void)? = nil) -> Bool {
        animate(alongsideTransition: animation, completion: completion)
    }

    func notifyWhenInteractionEnds(_ handler: @escaping (UIViewControllerTransitionCoordinatorContext) -> Void) {}
    func notifyWhenInteractionChanges(_ handler: @escaping (UIViewControllerTransitionCoordinatorContext) -> Void) {}

    var isAnimated: Bool { true }
    var presentationStyle: UIModalPresentationStyle { .none }
    var initiallyInteractive: Bool { false }
    var isInterruptible: Bool { false }
    var isInteractive: Bool { false }
    var isCancelled: Bool { false }
    var transitionDuration: TimeInterval { 0.3 }
    var percentComplete: CGFloat { 0 }
    var completionVelocity: CGFloat { 1 }
    var completionCurve: UIView.AnimationCurve { .easeInOut }
    func viewController(forKey key: UITransitionContextViewControllerKey) -> UIViewController? { nil }
    func view(forKey key: UITransitionContextViewKey) -> UIView? { nil }
    var containerView: UIView { UIView() }
    var targetTransform: CGAffineTransform { .identity }
}

private extension UIView {
    func descendant(withIdentifier identifier: String) -> UIView? {
        if accessibilityIdentifier == identifier { return self }
        for subview in subviews {
            if let match = subview.descendant(withIdentifier: identifier) { return match }
        }
        return nil
    }
}
