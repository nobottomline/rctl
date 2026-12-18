import Foundation
import RctlClient
import UIKit
import XCTest
@testable import Rctl

@MainActor
final class RelayAdminActivityTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let utc = TimeZone(identifier: "UTC")!
    private let us = Locale(identifier: "en_US")

    private func makeFixture() -> (
        entries: [RelayAdminAuditEntry],
        sessions: [RelayAdminBrowserSession],
        controllers: [RelayAdminController]
    ) {
        var liveSession = RelayAdminBrowserSession(id: "sess_live")
        liveSession.userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) Version/18.2 Safari/605.1.15"
        liveSession.ip = "198.51.100.24"

        var liveController = RelayAdminController(id: "ctl_live", name: "Studio iPhone", status: .active)
        liveController.platform = "ios"

        var e1 = RelayAdminAuditEntry(id: 5, event: "admin_device_approved")
        e1.timestamp = Int64(now.timeIntervalSince1970 - 120)
        e1.ip = "198.51.100.24"
        e1.method = "POST"
        e1.path = "/api/admin/devices/dev-studio/approve"
        e1.actorKind = .admin
        e1.actorID = "sess_live"
        e1.sessionID = "sess_live"
        e1.detail = #"{"device_id":"dev-studio"}"#

        var e2 = RelayAdminAuditEntry(id: 4, event: "webrtc_signal_open")
        e2.timestamp = Int64(now.timeIntervalSince1970 - 7_200)
        e2.ip = "203.0.113.5"
        e2.actorKind = .controller
        e2.actorID = "ctl_live"
        e2.actorLabel = "Studio iPhone"
        e2.detail = #"{"device_id":"dev-kitchen","media":"screen"}"#

        var e3 = RelayAdminAuditEntry(id: 3, event: "admin_logout")
        e3.timestamp = Int64(now.timeIntervalSince1970 - 3 * 86_400)
        e3.ip = "203.0.113.9"
        e3.actorKind = .admin
        e3.actorID = "sess_gone"
        e3.actorUserAgent = "Mozilla/5.0 (Windows NT 10.0) Chrome/131.0 Safari/537.36"

        var e4 = RelayAdminAuditEntry(id: 2, event: "controller_revoked")
        e4.timestamp = Int64(now.timeIntervalSince1970 - 10 * 86_400)
        e4.ip = "198.51.100.99"
        e4.actorKind = .controller
        e4.actorID = "ctl_deleted"
        e4.actorLabel = "Old iPad"
        e4.detail = #"{"controller_id":"ctl_deleted"}"#

        var e5 = RelayAdminAuditEntry(id: 1, event: "history_retention_applied")
        e5.timestamp = Int64(now.timeIntervalSince1970 - 40 * 86_400)
        e5.actorKind = .system
        e5.detail = #"{"controllers":2,"enrollments":5,"retention_seconds":2592000}"#

        return ([e1, e2, e3, e4, e5], [liveSession], [liveController])
    }

    // MARK: Pure view state

    func testEventAndActorFilterOptionsFollowSpecOrderingAndSuffixes() {
        let fixture = makeFixture()
        let state = RelayAdminActivityViewState(
            entries: fixture.entries,
            hasMore: true,
            isLoadingMore: false,
            filter: RelayAdminActivityFilter(),
            sessions: fixture.sessions,
            controllers: fixture.controllers,
            now: now,
            locale: us,
            timeZone: utc
        )

        XCTAssertEqual(
            state.eventOptions.map(\.label),
            ["Admin signed out", "Controller access revoked", "Device approved", "Live control session", "Old history auto-cleared"]
        )
        XCTAssertEqual(state.adminActorOptions.map(\.menuLabel), ["Safari · macOS", "Chrome · Windows · signed out"])
        XCTAssertEqual(state.adminActorOptions.map(\.isLive), [true, false], "Live admins appear before signed-out ones")
        XCTAssertEqual(state.controllerActorOptions.map(\.menuLabel), ["Studio iPhone", "Old iPad · deleted"])
        XCTAssertEqual(state.controllerActorOptions.map(\.isLive), [true, false], "Live controllers appear before deleted ones")
        XCTAssertEqual(state.controllerActorOptions.first?.hint, "IOS")
        XCTAssertEqual(state.controllerActorOptions.last?.hint, "deleted")
        XCTAssertEqual(state.rows.first?.detailLine, "2m ago · Safari · macOS")
        XCTAssertEqual(state.rows.first?.detailAccessory, "dev-studio · 198.51.100.24")
        XCTAssertEqual(state.rows.last?.detailLine, state.rows.last?.relativeTime)
        XCTAssertEqual(state.rows.last?.detailAccessory, "2 controllers · 5 tokens")
        XCTAssertEqual(state.rows.last?.summaryAndIP, "2 controllers · 5 tokens", "Handles relay's enrollments key")
    }

    func testSearchEventActorAndTimeFiltersCombineLocally() {
        let fixture = makeFixture()

        let byQuery = RelayAdminActivityViewState(
            entries: fixture.entries,
            hasMore: true,
            isLoadingMore: false,
            filter: RelayAdminActivityFilter(query: "  dev-kitchen  "),
            sessions: fixture.sessions,
            controllers: fixture.controllers,
            now: now
        )
        XCTAssertEqual(byQuery.rows.map(\.id), [4])
        XCTAssertEqual(byQuery.statusLine, "Showing 1 of 5 loaded events")
        XCTAssertTrue(byQuery.offersLoadOlderButton)

        let byActor = RelayAdminActivityViewState(
            entries: fixture.entries,
            hasMore: false,
            isLoadingMore: false,
            filter: RelayAdminActivityFilter(actorKey: "sess_live"),
            sessions: fixture.sessions,
            controllers: fixture.controllers,
            now: now
        )
        XCTAssertEqual(byActor.rows.map(\.id), [5])
        XCTAssertEqual(byActor.actorChipTitle, "Safari · macOS")
        XCTAssertFalse(byActor.offersLoadOlderButton)

        let byHour = RelayAdminActivityViewState(
            entries: fixture.entries,
            hasMore: true,
            isLoadingMore: false,
            filter: RelayAdminActivityFilter(timeRange: .lastHour),
            sessions: fixture.sessions,
            controllers: fixture.controllers,
            now: now
        )
        XCTAssertEqual(byHour.rows.map(\.id), [5])

        let by30Days = RelayAdminActivityViewState(
            entries: fixture.entries,
            hasMore: false,
            isLoadingMore: false,
            filter: RelayAdminActivityFilter(timeRange: .last30Days),
            sessions: fixture.sessions,
            controllers: fixture.controllers,
            now: now
        )
        XCTAssertEqual(by30Days.rows.map(\.id), [5, 4, 3, 2])

        let noMatches = RelayAdminActivityViewState(
            entries: fixture.entries,
            hasMore: true,
            isLoadingMore: false,
            filter: RelayAdminActivityFilter(query: "nonexistent-needle"),
            sessions: fixture.sessions,
            controllers: fixture.controllers,
            now: now
        )
        XCTAssertEqual(noMatches.emptyState, .noMatches(loadedCount: 5, hasMore: true))
        XCTAssertEqual(noMatches.emptyState?.title, "No activity matches these filters.")

        let emptyFeed = RelayAdminActivityViewState(
            entries: [],
            hasMore: false,
            isLoadingMore: false,
            filter: RelayAdminActivityFilter(),
            sessions: [],
            controllers: [],
            now: now
        )
        XCTAssertEqual(emptyFeed.emptyState, .noEvents)
        XCTAssertEqual(emptyFeed.emptyState?.title, "No activity recorded yet.")
    }

    func testActivityDetailStateExposesAllFieldsAndWrappingFlag() {
        let fixture = makeFixture()
        var entry = fixture.entries[0]
        entry.detail = #"{"device_id":"dev-studio","long_reason":"A very long diagnostic explanation that should wrap across lines cleanly","scopes":["screen.view","camera"]}"#

        let detail = RelayAdminActivityDetailState(
            entry: entry,
            sessions: fixture.sessions,
            controllers: fixture.controllers,
            now: now,
            locale: us,
            timeZone: utc
        )

        XCTAssertEqual(detail.title, "Device approved")
        XCTAssertEqual(detail.eventFields.map(\.label), ["Time", "IP address", "Request"])
        XCTAssertEqual(detail.eventFields.last?.value, "POST /api/admin/devices/dev-studio/approve")
        XCTAssertEqual(detail.eventFields.last?.wrapsValue, true)

        XCTAssertEqual(detail.actorFields.map(\.label), ["Kind", "Actor", "Actor ID"])
        XCTAssertEqual(detail.actorFields[0].value, "Browser admin")
        XCTAssertEqual(detail.actorFields[1].value, "Safari · macOS")
        XCTAssertEqual(detail.actorFields[2].value, "sess_live")
        XCTAssertEqual(detail.actorFields[2].isCopyable, true)
        XCTAssertEqual(detail.filterableActorKey, "sess_live")

        let detailLabels = detail.detailFields.map(\.label)
        XCTAssertEqual(detailLabels, ["Device ID", "Long reason", "Scopes"])
        XCTAssertEqual(detail.detailFields.first { $0.label == "Long reason" }?.wrapsValue, true)
        XCTAssertEqual(detail.detailFields.first { $0.label == "Scopes" }?.value, "screen.view, camera")
    }

    /// Long values (the request line, long details) wrap in full instead of
    /// truncating; short ones stay on one line.
    func testActivityDetailSheetWrapsLongValues() throws {
        let fixture = makeFixture()
        let detail = RelayAdminActivityDetailState(entry: fixture.entries[0], sessions: fixture.sessions,
                                                   controllers: fixture.controllers, now: now, locale: us, timeZone: utc)
        let sheet = RelayAdminActivityDetailSheetController(state: detail)
        RelayAdminOperationsTestSupport.host(sheet)

        let request = try XCTUnwrap(RelayAdminOperationsTestSupport.visibleView(identifier: "admin-activity-detail-request", in: sheet.view) as? RCKeyValueRow)
        XCTAssertTrue(request.content.wrapsValue)
        XCTAssertEqual(request.content.value, "POST /api/admin/devices/dev-studio/approve")
        let time = try XCTUnwrap(RelayAdminOperationsTestSupport.visibleView(identifier: "admin-activity-detail-time", in: sheet.view) as? RCKeyValueRow)
        XCTAssertFalse(time.content.wrapsValue)
    }

    // MARK: Screen tests

    func testActivityScreenLoadsPagesFiltersAndDisplaysDetailSheet() async throws {
        let (environment, harness, _) = RelayAdminOperationsTestSupport.makeEnvironment(testCase: self)
        let screen = RelayAdminActivityViewController(environment: environment, presentation: .pushed)
        RelayAdminOperationsTestSupport.host(screen)

        await harness.model.activity.refresh()
        await harness.model.sessions.refresh()
        await harness.model.controllers.refresh()
        screen.renderer.renderNow()
        screen.view.layoutIfNeeded()

        let statusLabel = try XCTUnwrap(
            RelayAdminOperationsTestSupport.visibleView(identifier: "admin-activity-status", in: screen.view) as? RCLabel
        )
        XCTAssertEqual(statusLabel.text, "100 loaded events · scroll for older")

        let search = try XCTUnwrap(
            RelayAdminOperationsTestSupport.visibleView(identifier: "admin-activity-search", in: screen.view) as? RCSearchField
        )
        search.text = "dev-studio"
        search.onChange?("dev-studio")
        screen.view.layoutIfNeeded()

        XCTAssertTrue(statusLabel.text?.hasPrefix("Showing ") == true, "Got \(statusLabel.text ?? "")")
        XCTAssertTrue(statusLabel.text?.contains("of 100 loaded events") == true)
        XCTAssertNotNil(RelayAdminOperationsTestSupport.visibleView(identifier: "admin-activity-load-more", in: screen.view))
        XCTAssertNotNil(RelayAdminOperationsTestSupport.visibleView(identifier: "admin-activity-filter-clear", in: screen.view))

        await harness.model.activity.loadMore()
        screen.renderer.renderNow()
        screen.view.layoutIfNeeded()
        XCTAssertTrue(statusLabel.text?.contains("of 196 loaded events") == true)
        XCTAssertNil(RelayAdminOperationsTestSupport.visibleView(identifier: "admin-activity-load-more", in: screen.view))

        let entry = try XCTUnwrap(harness.model.activity.entries.first)
        let detailState = RelayAdminActivityDetailState(
            entry: entry,
            sessions: harness.model.sessions.value ?? [],
            controllers: harness.model.controllers.value ?? [],
            now: Date()
        )
        let sheet = RelayAdminActivityDetailSheetController(state: detailState) { _ in }
        sheet.prepareFittingSize(width: 390)
        sheet.view.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
        sheet.view.layoutIfNeeded()
        XCTAssertNotNil(RelayAdminOperationsTestSupport.visibleView(identifier: "admin-activity-detail-time", in: sheet.view))
    }

    func testActivityScreenShowsRetryOnInitialFailure() async {
        let (environment, harness, _) = RelayAdminOperationsTestSupport.makeEnvironment(testCase: self)
        harness.service.fail("audit", with: URLError(.timedOut))
        let screen = RelayAdminActivityViewController(environment: environment, presentation: .pushed)
        RelayAdminOperationsTestSupport.host(screen)

        await harness.model.activity.refresh()
        screen.renderer.renderNow()
        screen.view.layoutIfNeeded()

        XCTAssertNotNil(RelayAdminOperationsTestSupport.visibleView(identifier: "admin-retry", in: screen.view))
    }
}
