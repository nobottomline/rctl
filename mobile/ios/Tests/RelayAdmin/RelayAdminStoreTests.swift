import Foundation
import RctlClient
import XCTest
@testable import Rctl

/// Per-area stores against the scripted relay: loading, stale retention,
/// polling scope, reset on relay change, and mutations that refresh.
@MainActor
final class RelayAdminStoreTests: XCTestCase {
    func testLoadStoresTheValue() async {
        let harness = RelayAdminModelHarness()
        let store = harness.model.devices
        XCTAssertEqual(store.state, .idle)
        await store.refresh()
        XCTAssertEqual(store.value?.count, 8)
        XCTAssertNotNil(store.loadedAt)
        XCTAssertNil(store.state.failure)
    }

    func testAFailedRefreshKeepsTheLastValue() async {
        let harness = RelayAdminModelHarness()
        let store = harness.model.devices
        await store.refresh()
        let loaded = store.value
        harness.service.fail("devices", with: ControllerClientError.http(status: 502, code: "device_unreachable"))
        await store.refresh()
        XCTAssertEqual(store.value, loaded, "Stale data stays on screen")
        XCTAssertEqual(store.state.failure?.code, "device_unreachable")
        XCTAssertFalse(store.state.failure?.message.contains("_") ?? true)
        await store.refresh()
        XCTAssertNil(store.state.failure, "The next success clears the notice")
    }

    func testAFirstLoadFailureHasNoValue() async {
        let harness = RelayAdminModelHarness()
        harness.service.fail("status", with: URLError(.notConnectedToInternet))
        await harness.model.overview.refresh()
        XCTAssertNil(harness.model.overview.value)
        XCTAssertEqual(AdminContentPhase.from(harness.model.overview.state), .failed(harness.model.overview.state.failure!))
    }

    func testPollingRunsOnlyWhileVisibleActiveAndAllowed() async throws {
        let harness = RelayAdminModelHarness()
        let store = harness.model.sessions
        XCTAssertFalse(store.isPolling)
        let token = store.beginPolling()
        XCTAssertTrue(store.isPolling)
        try await awaitCondition("first poll") { harness.service.count("browserSessions") == 1 }

        harness.active.send(false)
        XCTAssertFalse(store.isPolling, "An inactive scene stops polling")
        harness.active.send(true)
        XCTAssertTrue(store.isPolling)

        token.end()
        XCTAssertFalse(store.isPolling, "Ending the last token stops polling")
        let calls = harness.service.count("browserSessions")
        try await Task.sleep(seconds: 0.05)
        XCTAssertEqual(harness.service.count("browserSessions"), calls)
    }

    func testDroppingATokenEndsPolling() async throws {
        let harness = RelayAdminModelHarness()
        let store = harness.model.sessions
        var token: RelayAdminPollingToken? = store.beginPolling()
        XCTAssertTrue(store.isPolling)
        withExtendedLifetime(token) {}
        token = nil
        try await awaitCondition("token released") { !store.isPolling }
    }

    func testPollingWaitsForAvailability() async throws {
        let harness = RelayAdminModelHarness()
        harness.context.send(nil)
        let store = harness.model.overview
        let token = store.beginPolling()
        XCTAssertFalse(store.isPolling, "No administration, no requests")
        harness.context.send(DemoRelayAdminService.context)
        XCTAssertTrue(store.isPolling)
        token.end()
    }

    func testARelayChangeResetsEveryStoreAndDropsLateResults() async throws {
        let harness = RelayAdminModelHarness()
        await harness.model.devices.refresh()
        await harness.model.controllers.refresh()
        XCTAssertTrue(harness.model.devices.hasLoaded)

        harness.service.hold("devices")
        let late = Task { await harness.model.devices.refresh() }
        try await awaitCondition("held request") { harness.service.isWaiting("devices") }
        harness.context.send(RelayAdminModelHarness.otherRelay)
        XCTAssertEqual(harness.model.devices.state, .idle)
        XCTAssertEqual(harness.model.controllers.state, .idle)
        harness.service.release("devices")
        await late.value
        XCTAssertEqual(harness.model.devices.state, .idle, "An answer for the previous relay never lands")
    }

    func testLosingAdministrationResetsStores() async {
        let harness = RelayAdminModelHarness()
        await harness.model.enrollment.refresh()
        harness.context.send(nil)
        XCTAssertFalse(harness.model.isAvailable)
        XCTAssertEqual(harness.model.enrollment.state, .idle)
    }

    func testARenamedControllerKeepsTheStores() async {
        let harness = RelayAdminModelHarness()
        await harness.model.devices.refresh()
        var renamed = DemoRelayAdminService.context
        renamed.controllerName = "Renamed phone"
        harness.context.send(renamed)
        XCTAssertTrue(harness.model.devices.hasLoaded, "A display change is not a different relay")
        XCTAssertEqual(harness.model.context?.controllerName, "Renamed phone")
    }

    func testAMutationRefreshesItsAreaAndLoadedDependents() async throws {
        let harness = RelayAdminModelHarness()
        await harness.model.devices.refresh()
        await harness.model.activity.refresh()
        let devicesBefore = harness.service.count("devices")
        let auditBefore = harness.service.count("audit")
        try await harness.model.devices.approve(id: "dev-hall")
        try await awaitCondition("devices reloaded") { harness.model.devices.device(id: "dev-hall")?.status == .approved }
        try await awaitCondition("activity reloaded") { harness.model.activity.entries.first?.event == "admin_device_approved" }
        XCTAssertEqual(harness.service.count("devices"), devicesBefore + 1)
        XCTAssertEqual(harness.service.count("audit"), auditBefore + 1)
        XCTAssertEqual(harness.service.count("status"), 0, "Areas nobody loaded are not fetched")
    }

    func testASecondRunOfTheSameMutationIsRefused() async throws {
        let harness = RelayAdminModelHarness()
        harness.service.hold("approveDevice")
        let first = Task { try await harness.model.devices.approve(id: "dev-hall") }
        try await awaitCondition("first approve running") { harness.service.isWaiting("approveDevice") }
        XCTAssertTrue(harness.model.devices.isPending("approve:dev-hall"))
        do {
            try await harness.model.devices.approve(id: "dev-hall")
            XCTFail("A duplicate tap must not send a second request")
        } catch let failure as RelayAdminFailure {
            XCTAssertTrue(failure.isSilent)
        }
        harness.service.release("approveDevice")
        try await first.value
        XCTAssertFalse(harness.model.devices.isPending("approve:dev-hall"))
        XCTAssertEqual(harness.service.count("approveDevice"), 1)
    }

    func testMutationFailuresCarryUserCopy() async {
        let harness = RelayAdminModelHarness()
        do {
            try await harness.model.enrollment.delete(id: "enr_demo_hall")
            XCTFail("Deleting an active token is refused")
        } catch let failure as RelayAdminFailure {
            XCTAssertEqual(failure.code, "enrollment_active")
            XCTAssertEqual(failure.message, "Revoke the token before deleting it.")
        } catch {
            XCTFail("Unexpected \(error)")
        }
    }

    func testPermissionEditsKeepRelayAdminMembership() async throws {
        let harness = RelayAdminModelHarness()
        await harness.model.controllers.refresh()
        let admin = try XCTUnwrap(harness.model.controllers.controller(id: "ctl_demo_this"))
        XCTAssertTrue(admin.hasRelayAdmin)
        _ = try await harness.model.controllers.updatePermissions(of: admin, deviceScopes: [.screenView, .relayAdmin, .camera])
        XCTAssertEqual(harness.service.lastPermissionScopes, [.screenView, .camera, .relayAdmin],
                       "The complete set, device scopes in order, relay.admin kept")

        let peer = try XCTUnwrap(harness.model.controllers.controller(id: "ctl_demo_field"))
        _ = try await harness.model.controllers.updatePermissions(of: peer, deviceScopes: [.screenView, .relayAdmin])
        XCTAssertEqual(harness.service.lastPermissionScopes, [.screenView], "A controller never adds relay.admin")
    }

    func testStalePermissionEditsReportAConflict() async throws {
        let harness = RelayAdminModelHarness()
        await harness.model.controllers.refresh()
        var peer = try XCTUnwrap(harness.model.controllers.controller(id: "ctl_demo_field"))
        peer.authorizationRevision = 1
        do {
            _ = try await harness.model.controllers.updatePermissions(of: peer, deviceScopes: [.screenView])
            XCTFail("A stale revision is refused")
        } catch let failure as RelayAdminFailure {
            XCTAssertTrue(failure.isConflict)
        }
    }

    func testClosingAClaimedPairingIsNotAnError() async throws {
        let harness = RelayAdminModelHarness()
        try await harness.model.controllers.closePairing(id: "pair_unknown")
    }

    func testRecentBrowserSessionsCannotBeRevokedFromAController() async throws {
        let harness = RelayAdminModelHarness()
        await harness.model.sessions.refresh()
        let sessions = try XCTUnwrap(harness.model.sessions.value)
        let recent = try XCTUnwrap(sessions.first { harness.model.sessions.isRecentlySignedIn($0) })
        do {
            try await harness.model.sessions.revoke(id: recent.id)
            XCTFail("A fresh browser sign-in outranks the phone")
        } catch let failure as RelayAdminFailure {
            XCTAssertEqual(failure.code, "session_recently_authenticated")
            XCTAssertTrue(failure.message.contains("ten minutes"))
        }
        let revoked = try await harness.model.sessions.revokeAll()
        XCTAssertEqual(revoked, sessions.count - 1, "revoke-all skips sessions younger than ten minutes")
    }

    func testActivityMergesNewRowsAndPagesBack() async throws {
        let harness = RelayAdminModelHarness()
        let activity = harness.model.activity
        await activity.refresh()
        XCTAssertEqual(activity.entries.count, RelayAdminActivityStore.pageSize)
        XCTAssertEqual(activity.value?.hasMore, true)
        await activity.loadMore()
        XCTAssertEqual(activity.entries.count, 196)
        XCTAssertEqual(activity.value?.hasMore, false)
        XCTAssertEqual(Set(activity.entries.map(\.id)).count, activity.entries.count, "No duplicates across pages")

        try await harness.model.devices.revoke(id: "dev-lent")
        try await awaitCondition("activity refreshed") { activity.entries.first?.event == "admin_device_revoked" }
        XCTAssertEqual(activity.entries.count, 197, "New rows join the pages already loaded")
    }

    func testActivityMergeDropsRowsWhenAGapAppears() {
        func entries(_ ids: ClosedRange<Int64>) -> [RelayAdminAuditEntry] {
            ids.reversed().map { RelayAdminAuditEntry(id: $0, event: "device_connected") }
        }
        let shown = RelayAdminActivityFeed(entries: entries(1...10), hasMore: false)
        let overlapping = RelayAdminActivityFeed(entries: entries(8...15), hasMore: true)
        XCTAssertEqual(RelayAdminActivityStore.merge(overlapping, into: shown).entries.map(\.id), Array((1...15).reversed()))
        let gap = RelayAdminActivityFeed(entries: entries(20...25), hasMore: true)
        XCTAssertEqual(RelayAdminActivityStore.merge(gap, into: shown), gap)
    }

    func testUpdatesPollFasterWhileBusy() async throws {
        let harness = RelayAdminModelHarness()
        let updates = harness.model.updates
        await updates.refresh()
        XCTAssertEqual(updates.pollingInterval, 30)
        _ = try await updates.install(version: "1.5.0")
        XCTAssertTrue(updates.isBusy || updates.value?.phase.isBusy == true)
        XCTAssertEqual(updates.pollingInterval, 5)
    }

    func testGuestEligibilityFollowsDevices() async {
        let harness = RelayAdminModelHarness()
        XCTAssertTrue(harness.model.guests.eligibleDevices.isEmpty)
        await harness.model.devices.refresh()
        let eligible = harness.model.guests.eligibleDevices.map(\.id)
        XCTAssertTrue(eligible.contains("dev-studio"))
        XCTAssertFalse(eligible.contains("dev-hall"), "Pending devices cannot host guests")
        XCTAssertFalse(eligible.contains("dev-workshop"), "Offline devices cannot host guests")
    }

    func testDeviceDetailStoresResetWithTheRelay() async {
        let harness = RelayAdminModelHarness()
        let detail = harness.model.devices.detail(for: "dev-studio")
        await detail.info.refresh()
        XCTAssertNotNil(detail.info.value?.model)
        harness.context.send(RelayAdminModelHarness.otherRelay)
        XCTAssertEqual(detail.info.state, .idle)
    }
}
