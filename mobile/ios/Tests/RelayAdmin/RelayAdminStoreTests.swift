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

    /// A poll that brings nothing new (here a silent failure, which leaves
    /// no value) waits a full interval instead of spinning on the main actor.
    func testASilentlyFailingPollWaitsAFullInterval() async throws {
        let harness = RelayAdminModelHarness()
        var calls = 0
        let store = RelayAdminResourceStore<Int>(section: .devices, service: harness.service, pollingInterval: 0.2) { _ in
            calls += 1
            throw CancellationError()
        }
        harness.model.register(store)
        let token = store.beginPolling()
        try await Task.sleep(seconds: 0.5)
        token.end()
        XCTAssertGreaterThanOrEqual(calls, 2, "Polling continued")
        XCTAssertLessThanOrEqual(calls, 4, "One attempt per interval, not a tight loop (\(calls) calls)")
        XCTAssertEqual(store.state, .idle)
    }

    /// Stopping polling also stops the load a poll started, so an inactive
    /// store changes nothing when that answer arrives.
    func testStoppingPollingCancelsThePollsLoad() async throws {
        let harness = RelayAdminModelHarness()
        let store = harness.model.sessions
        harness.service.hold("browserSessions")
        let token = store.beginPolling()
        try await awaitCondition("poll running") { harness.service.isWaiting("browserSessions") }
        harness.active.send(false)
        harness.service.release("browserSessions")
        try await Task.sleep(seconds: 0.05)
        XCTAssertEqual(store.state, .idle, "The cancelled poll stored nothing")
        token.end()
    }

    /// A load awaited by a screen is not the poll's to cancel.
    func testStoppingPollingKeepsALoadAScreenAwaits() async throws {
        let harness = RelayAdminModelHarness()
        let store = harness.model.sessions
        harness.service.hold("browserSessions")
        let token = store.beginPolling()
        try await awaitCondition("poll running") { harness.service.isWaiting("browserSessions") }
        let waiting = Task { await store.refreshIfStale(maxAge: 60) }
        try await Task.sleep(seconds: 0.02)
        token.end()
        harness.service.release("browserSessions")
        await waiting.value
        XCTAssertNotNil(store.value)
    }

    /// A refresh that ends silently restores exactly what was shown,
    /// including the notice that the last refresh failed.
    func testASilentEndKeepsTheFailureNotice() async {
        let harness = RelayAdminModelHarness()
        let store = harness.model.devices
        await store.refresh()
        harness.service.fail("devices", with: ControllerClientError.http(status: 502, code: "device_unreachable"))
        await store.refresh()
        let failed = store.state
        XCTAssertEqual(failed.failure?.code, "device_unreachable")
        harness.service.fail("devices", with: CancellationError())
        await store.refresh()
        XCTAssertEqual(store.state, failed, "Still stale, still failed")
    }

    func testReplacingTheValueKeepsTheFailureNotice() async throws {
        let harness = RelayAdminModelHarness()
        let activity = harness.model.activity
        await activity.refresh()
        harness.service.fail("audit", with: URLError(.timedOut))
        await activity.refresh()
        XCTAssertNotNil(activity.state.failure)
        await activity.loadMore()
        XCTAssertEqual(activity.entries.count, 196, "The older page arrived")
        XCTAssertNotNil(activity.state.failure, "…and the stale notice stays")
    }

    /// A refresh that replaced the tail while an older page loaded would
    /// leave a gap: that page is dropped and can be loaded again.
    func testAnOlderPageIsDroppedWhenTheTailChanged() async throws {
        let harness = RelayAdminModelHarness()
        let activity = harness.model.activity
        await activity.refresh()
        let feed = try XCTUnwrap(activity.value)
        harness.service.hold("audit")
        let more = Task { await activity.loadMore() }
        try await awaitCondition("older page requested") { harness.service.isWaiting("audit") }
        let replaced = RelayAdminActivityFeed(entries: Array(feed.entries.prefix(50)), hasMore: true)
        activity.replaceValue(replaced)
        harness.service.release("audit")
        await more.value
        XCTAssertEqual(activity.value, replaced, "No page appended below a different tail")
        XCTAssertFalse(activity.isLoadingMore)
        await activity.loadMore()
        XCTAssertGreaterThan(activity.entries.count, 50, "The user can page back again")
    }

    /// A superseded zero-delay refresh neither loads nor clears the entry of
    /// the refresh that replaced it.
    func testASupersededRefreshDoesNotLoad() async throws {
        let harness = RelayAdminModelHarness()
        await harness.model.devices.refresh()
        let before = harness.service.count("devices")
        harness.model.refresh([.devices])
        harness.model.refresh([.devices])
        try await awaitCondition("refreshed") { harness.service.count("devices") > before }
        try await Task.sleep(seconds: 0.05)
        XCTAssertEqual(harness.service.count("devices"), before + 1)
    }

    /// A refresh scheduled for one relay never loads an area on the next.
    func testARefreshScheduledBeforeARelaySwitchDoesNotRun() async throws {
        let harness = RelayAdminModelHarness()
        await harness.model.devices.refresh()
        let before = harness.service.count("devices")
        harness.model.refresh([.devices])
        harness.context.send(RelayAdminModelHarness.otherRelay)
        try await Task.sleep(seconds: 0.05)
        XCTAssertEqual(harness.service.count("devices"), before)
        XCTAssertEqual(harness.model.devices.state, .idle)
    }

    /// Check and install restart polling for the state they return; the
    /// next merge must see that state as known, not restart again.
    func testUpdateActionsSyncTheBusyState() async throws {
        let checking = RelayAdminModelHarness()
        await checking.model.updates.refresh()
        XCTAssertFalse(checking.model.updates.lastBusy)
        let checked = try await checking.model.updates.check()
        XCTAssertTrue(checked.phase.isBusy)
        XCTAssertTrue(checking.model.updates.lastBusy, "The restart already followed the result")

        let installing = RelayAdminModelHarness()
        await installing.model.updates.refresh()
        let latest = try XCTUnwrap(installing.model.updates.value?.latest)
        let started = try await installing.model.updates.install(version: latest)
        XCTAssertTrue(started.phase.isBusy)
        XCTAssertTrue(installing.model.updates.lastBusy)
    }

    /// The package carries an enrollment credential: any failure deletes
    /// the share file and its directory, also when a finished download is
    /// discarded because the relay changed.
    func testAFailedPackageDownloadRemovesTheShareFile() async throws {
        let harness = RelayAdminModelHarness()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rctl-share-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = TemporaryShareFiles(root: root)
        let request = RelayAdminPackageRequest(deviceName: "Hall iPad", architecture: .rootful, ttlSeconds: 1800)

        let refused = try files.makeFile(named: "download.part")
        harness.service.fail("downloadDevicePackage", with: ControllerClientError.http(status: 429, code: "device_package_busy"))
        do {
            _ = try await harness.model.enrollment.downloadPackage(request, to: refused)
            XCTFail("The relay refused")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: refused.directory.path))

        let discarded = try files.makeFile(named: "download.part")
        harness.service.hold("downloadDevicePackage")
        let download = Task { try await harness.model.enrollment.downloadPackage(request, to: discarded) }
        try await awaitCondition("download running") { harness.service.isWaiting("downloadDevicePackage") }
        harness.context.send(RelayAdminModelHarness.otherRelay)
        harness.service.release("downloadDevicePackage")
        do {
            _ = try await download.value
            XCTFail("A download for the previous relay is discarded")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: discarded.directory.path))
    }

    /// A poll's load that stopped with polling is not joined: a caller who
    /// wants the value starts a load of its own.
    func testRefreshIfStaleDoesNotJoinACancelledPoll() async throws {
        let harness = RelayAdminModelHarness()
        let store = harness.model.sessions
        harness.service.hold("browserSessions")
        let token = store.beginPolling()
        try await awaitCondition("poll running") { harness.service.isWaiting("browserSessions") }
        token.end()
        let refresh = Task { await store.refreshIfStale(maxAge: 60) }
        try await awaitCondition("a second load started") { harness.service.count("browserSessions") == 2 }
        harness.service.release("browserSessions")
        await refresh.value
        XCTAssertTrue(store.hasLoaded, "The caller got a value")
    }

    /// An action confirmed on one relay is dropped by the store after a
    /// switch, before anything is sent, whatever service backs it.
    func testAConfirmedActionIsDroppedAfterARelaySwitch() async throws {
        let harness = RelayAdminModelHarness()
        await harness.model.devices.refresh()
        let relay = try XCTUnwrap(harness.model.context)
        harness.context.send(RelayAdminModelHarness.otherRelay)
        do {
            try await harness.model.run(on: relay) { try await harness.model.devices.revoke(id: "dev-studio") }
            XCTFail("The relay changed")
        } catch {
            XCTAssertTrue(RelayAdminFailure(error).isSilent)
        }
        XCTAssertEqual(harness.service.count("revokeDevice"), 0)
        // Bound to the relay inside the call too: a store cannot be asked to
        // send it to the relay selected since.
        await RelayAdminActionScope.confirmedRelay.withValue(relay) {
            do {
                try await harness.model.devices.revoke(id: "dev-studio")
                XCTFail("The store refuses another relay's action")
            } catch {}
        }
        XCTAssertEqual(harness.service.count("revokeDevice"), 0)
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
        XCTAssertEqual(harness.service.lastPermissionScopes, ["screen.view", "camera", "relay.admin"],
                       "The complete set, device scopes in order, relay.admin kept")

        let peer = try XCTUnwrap(harness.model.controllers.controller(id: "ctl_demo_field"))
        _ = try await harness.model.controllers.updatePermissions(of: peer, deviceScopes: [.screenView, .relayAdmin])
        XCTAssertEqual(harness.service.lastPermissionScopes, ["screen.view"], "A controller never adds relay.admin")
    }

    /// The relay replaces the whole set, so scopes only a newer relay knows
    /// must travel back unchanged or the edit would revoke them.
    func testPermissionEditsKeepUnrecognizedScopes() async throws {
        let harness = RelayAdminModelHarness()
        await harness.model.controllers.refresh()
        var peer = try XCTUnwrap(harness.model.controllers.controller(id: "ctl_demo_field"))
        peer.unrecognizedScopes = ["files.sync", "future.scope"]
        peer.scopes.append(.relayAdmin)
        let wire = RelayAdminControllersStore.wireScopes(for: peer, deviceScopes: [.camera, .screenView])
        XCTAssertEqual(wire, ["screen.view", "camera", "relay.admin", "files.sync", "future.scope"])

        let plain = try XCTUnwrap(harness.model.controllers.controller(id: "ctl_demo_family"))
        XCTAssertEqual(RelayAdminControllersStore.wireScopes(for: plain, deviceScopes: [.screenView]), ["screen.view"])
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
