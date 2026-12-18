import Foundation
import RctlClient
import UIKit
import XCTest
@testable import Rctl

@MainActor
final class RelayAdminSessionsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let utc = TimeZone(identifier: "UTC")!
    private let us = Locale(identifier: "en_US")

    private func makeSession(
        id: String,
        createdAgo: TimeInterval,
        seenAgo: TimeInterval = 120,
        expiresIn: TimeInterval = 86_400,
        ip: String = "198.51.100.24",
        userAgent: String = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) Version/18.2 Safari/605.1.15",
        hints: String? = nil,
        touchPoints: Int? = 0
    ) -> RelayAdminBrowserSession {
        var session = RelayAdminBrowserSession(id: id)
        session.createdAt = Int64(now.timeIntervalSince1970 - createdAgo)
        session.lastSeenAt = Int64(now.timeIntervalSince1970 - seenAgo)
        session.expiresAt = Int64(now.timeIntervalSince1970 + expiresIn)
        session.ip = ip
        session.userAgent = userAgent
        session.clientHints = hints
        session.touchPoints = touchPoints
        return session
    }

    // MARK: Pure view state

    func testRecentSignInBoundaryAndAvailabilityRules() {
        let justUnder = makeSession(id: "s-under", createdAgo: 599, touchPoints: 5)
        let exactBoundary = makeSession(id: "s-exact", createdAgo: 600, ip: "")
        let older = makeSession(id: "s-old", createdAgo: 3_600)

        let state = RelayAdminSessionsViewState(
            sessions: [justUnder, exactBoundary, older],
            pendingMutations: ["revoke:s-old"],
            now: now,
            locale: us,
            timeZone: utc
        )

        XCTAssertEqual(state.subtitle, "3 active")
        XCTAssertTrue(state.showsSignOutAll)
        XCTAssertTrue(state.canSignOutAll)
        XCTAssertEqual(state.recentCount, 1)
        XCTAssertEqual(state.revocableCount, 2)
        XCTAssertEqual(state.footnote, RelayAdminSessionsViewState.recentSignInExplanation)

        XCTAssertEqual(state.rows[0].clientLabel, "Safari · iPad")
        XCTAssertTrue(state.rows[0].isRecentlySignedIn)
        XCTAssertFalse(state.rows[0].canSignOut)

        XCTAssertEqual(state.rows[1].detail, "unknown IP · seen 2m ago")
        XCTAssertFalse(state.rows[1].isRecentlySignedIn, "Exactly 10 minutes old is revocable")
        XCTAssertTrue(state.rows[1].canSignOut)

        XCTAssertTrue(state.rows[2].isRevoking)
        XCTAssertFalse(state.rows[2].canSignOut, "In-flight revocation disables repeat sign-out")
    }

    func testSignOutAllDisabledWhenOnlyRecentSessionsExistOrPending() {
        let onlyRecent = RelayAdminSessionsViewState(
            sessions: [makeSession(id: "s-1", createdAgo: 120)],
            pendingMutations: [],
            now: now
        )
        XCTAssertTrue(onlyRecent.showsSignOutAll)
        XCTAssertFalse(onlyRecent.canSignOutAll)

        let pendingAll = RelayAdminSessionsViewState(
            sessions: [makeSession(id: "s-1", createdAgo: 3_600)],
            pendingMutations: ["revoke-all"],
            now: now
        )
        XCTAssertTrue(pendingAll.isSigningOutAll)
        XCTAssertFalse(pendingAll.canSignOutAll)

        let empty = RelayAdminSessionsViewState(sessions: [], pendingMutations: [], now: now)
        XCTAssertFalse(empty.showsSignOutAll)
        XCTAssertFalse(empty.canSignOutAll)
        XCTAssertNil(empty.footnote)
    }

    func testConfirmationAndToastCopy() {
        let single = RelayAdminSessionsViewState.signOutConfirmation(for: "Safari · macOS")
        XCTAssertEqual(single.title, "Sign out session?")
        XCTAssertTrue(single.message.contains("“Safari · macOS”"))
        XCTAssertTrue(single.isDestructive)
        XCTAssertFalse(single.message.contains("!"))
        // Revocation stops new requests; sockets the session opened stay up until they close.
        for message in [single.message, RelayAdminSessionsViewState.signOutAllConfirmation(recentCount: 0).message] {
            XCTAssertFalse(message.localizedCaseInsensitiveContains("disconnect"), message)
            XCTAssertFalse(message.localizedCaseInsensitiveContains("immediately"), message)
            XCTAssertTrue(message.contains("may keep working until they close"), message)
        }

        let allWithRecent = RelayAdminSessionsViewState.signOutAllConfirmation(recentCount: 1)
        XCTAssertEqual(allWithRecent.title, "Sign out all browser sessions?")
        XCTAssertTrue(allWithRecent.message.contains("1 recent sign-in"))
        XCTAssertTrue(allWithRecent.isDestructive)

        let allNoRecent = RelayAdminSessionsViewState.signOutAllConfirmation(recentCount: 0)
        XCTAssertTrue(allNoRecent.message.contains("last ten minutes"))

        XCTAssertEqual(RelayAdminSessionsViewState.signOutAllToast(revokedCount: 2).title, "Signed out 2 browser sessions")
        XCTAssertEqual(RelayAdminSessionsViewState.signOutAllToast(revokedCount: 1).title, "Signed out 1 browser session")
        XCTAssertEqual(RelayAdminSessionsViewState.signOutAllToast(revokedCount: 0).tone, .info)
        XCTAssertEqual(RelayAdminSessionsViewState.sessionRevokedToast.title, "Session revoked")
    }

    func testDetailStateLimitsSessionActivityToFirstEightAndGuardsRecentSessions() {
        let session = makeSession(
            id: "sess_target",
            createdAgo: 200,
            seenAgo: 60,
            expiresIn: 5 * 3_600,
            ip: "203.0.113.9",
            userAgent: "Mozilla/5.0 (Windows NT 10.0; Win64; x64) Chrome/131.0 Safari/537.36"
        )
        var entries: [RelayAdminAuditEntry] = []
        for idx in (1...12).reversed() {
            var match = RelayAdminAuditEntry(id: Int64(idx * 2), event: "admin_device_approved")
            match.timestamp = Int64(now.timeIntervalSince1970) - Int64(idx * 60)
            match.actorKind = .admin
            match.actorID = "sess_target"
            match.detail = #"{"device_id":"dev-studio"}"#
            entries.append(match)

            var other = RelayAdminAuditEntry(id: Int64(idx * 2 + 1), event: "admin_login_succeeded")
            other.timestamp = Int64(now.timeIntervalSince1970) - Int64(idx * 60)
            other.actorKind = .admin
            other.actorID = "sess_other"
            entries.append(other)
        }

        let detail = RelayAdminSessionDetailViewState(
            session: session,
            auditEntries: entries,
            activityHasLoaded: true,
            activityFailed: false,
            pendingMutations: [],
            now: now,
            locale: us,
            timeZone: utc
        )

        XCTAssertEqual(detail.clientLabel, "Chrome · Windows")
        XCTAssertEqual(detail.ipSubtitle, "203.0.113.9")
        XCTAssertTrue(detail.isRecentlySignedIn)
        XCTAssertFalse(detail.canSignOut)
        XCTAssertNotNil(detail.recentSignInNote)
        XCTAssertEqual(detail.facts.map(\.label), ["IP address", "Signed in", "Last seen", "Auto sign-out"])
        XCTAssertEqual(detail.facts.first?.value, "203.0.113.9")
        XCTAssertEqual(detail.facts.first?.isCopyable, true)
        XCTAssertEqual(detail.facts.last?.value, "in 5h")
        XCTAssertEqual(detail.recentActivity.count, 8, "Only the first 8 entries for this session appear")
        XCTAssertEqual(detail.recentActivity.map(\.id), [24, 22, 20, 18, 16, 14, 12, 10])
        XCTAssertTrue(detail.hasUserAgent)
    }

    // MARK: Screen tests

    func testSessionsScreenLoadsDemoRowsAndHandlesFailureAndEmpty() async throws {
        let (environment, harness, _) = RelayAdminOperationsTestSupport.makeEnvironment(testCase: self)
        let screen = RelayAdminSessionsViewController(environment: environment, presentation: .pushed)
        RelayAdminOperationsTestSupport.host(screen)

        await harness.model.sessions.refresh()
        screen.renderer.renderNow()
        screen.view.layoutIfNeeded()

        XCTAssertNotNil(RelayAdminOperationsTestSupport.visibleView(identifier: "admin-session-sess_demo_laptop", in: screen.view))
        XCTAssertNotNil(RelayAdminOperationsTestSupport.visibleView(identifier: "admin-session-sess_demo_desktop", in: screen.view))
        let recentRow = try XCTUnwrap(
            RelayAdminOperationsTestSupport.visibleView(identifier: "admin-session-sess_demo_tablet", in: screen.view) as? RCListRow
        )
        XCTAssertEqual(recentRow.accessibilityValue?.contains("Signed in recently"), true)

        let signOutAll = try XCTUnwrap(
            RelayAdminOperationsTestSupport.visibleView(identifier: "admin-sessions-sign-out-all", in: screen.view) as? RCButton
        )
        XCTAssertTrue(signOutAll.isEnabled)

        // Revoking all older sessions leaves only the recent sign-in, disabling "Sign out all".
        let revoked = try await harness.model.sessions.revokeAll()
        XCTAssertEqual(revoked, 2)
        await harness.model.sessions.refresh()
        screen.renderer.renderNow()
        screen.view.layoutIfNeeded()

        XCTAssertNil(RelayAdminOperationsTestSupport.visibleView(identifier: "admin-session-sess_demo_laptop", in: screen.view))
        XCTAssertNotNil(RelayAdminOperationsTestSupport.visibleView(identifier: "admin-session-sess_demo_tablet", in: screen.view))
        XCTAssertFalse(signOutAll.isEnabled)
    }

    func testSessionsScreenShowsRetryOnInitialFailure() async {
        let (environment, harness, _) = RelayAdminOperationsTestSupport.makeEnvironment(testCase: self)
        harness.service.fail("browserSessions", with: URLError(.notConnectedToInternet))
        let screen = RelayAdminSessionsViewController(environment: environment, presentation: .pushed)
        RelayAdminOperationsTestSupport.host(screen)

        await harness.model.sessions.refresh()
        screen.renderer.renderNow()
        screen.view.layoutIfNeeded()

        XCTAssertNotNil(RelayAdminOperationsTestSupport.visibleView(identifier: "admin-retry", in: screen.view))
    }

    func testSessionDetailScreenRendersFactsActivityUserAgentAndWideLayout() async throws {
        let (environment, harness, _) = RelayAdminOperationsTestSupport.makeEnvironment(testCase: self)
        await harness.model.sessions.refresh()
        await harness.model.activity.refresh()

        let recentScreen = RelayAdminSessionDetailViewController(environment: environment, sessionID: "sess_demo_tablet")
        RelayAdminOperationsTestSupport.host(recentScreen, size: CGSize(width: 390, height: 844))
        try await Task.sleep(seconds: 0.02)
        recentScreen.view.layoutIfNeeded()

        XCTAssertNotNil(RelayAdminOperationsTestSupport.visibleView(identifier: "admin-session-fact-ip", in: recentScreen.view))
        let userAgentView = try XCTUnwrap(
            RelayAdminOperationsTestSupport.visibleView(identifier: "admin-session-user-agent", in: recentScreen.view)
        )
        XCTAssertEqual(userAgentView.accessibilityLabel, "User agent")
        XCTAssertNotNil(RelayAdminOperationsTestSupport.visibleView(identifier: "admin-session-recent-note", in: recentScreen.view))
        let disabledSignOut = try XCTUnwrap(
            RelayAdminOperationsTestSupport.visibleView(identifier: "admin-session-sign-out", in: recentScreen.view) as? RCButton
        )
        XCTAssertFalse(disabledSignOut.isEnabled)

        // Wide iPad width switches cleanly without overlapping columns.
        let wide = RelayAdminOperationsTestSupport.host(recentScreen, size: CGSize(width: 1024, height: 768), horizontalSizeClass: .regular)
        defer { _ = wide }
        let ipRow = try XCTUnwrap(RelayAdminOperationsTestSupport.visibleView(identifier: "admin-session-fact-ip", in: recentScreen.view))
        XCTAssertLessThan(ipRow.convert(ipRow.bounds, to: recentScreen.view).maxX, 560, "Facts sit in the left column on wide iPad")
        let title = recentScreen.largeTitle.convert(recentScreen.largeTitle.bounds, to: recentScreen.view)
        XCTAssertEqual(title.minX, ipRow.convert(ipRow.bounds, to: recentScreen.view).minX, accuracy: 0.5, "The title shares the wide column's edge")

        // Older session enables Sign out session and transitions to Session ended once revoked.
        let olderScreen = RelayAdminSessionDetailViewController(environment: environment, sessionID: "sess_demo_laptop")
        RelayAdminOperationsTestSupport.host(olderScreen)
        try await Task.sleep(seconds: 0.02)
        olderScreen.view.layoutIfNeeded()

        let enabledSignOut = try XCTUnwrap(
            RelayAdminOperationsTestSupport.visibleView(identifier: "admin-session-sign-out", in: olderScreen.view) as? RCButton
        )
        XCTAssertTrue(enabledSignOut.isEnabled)
        XCTAssertNil(RelayAdminOperationsTestSupport.visibleView(identifier: "admin-session-recent-note", in: olderScreen.view))

        try await harness.model.sessions.revoke(id: "sess_demo_laptop")
        await harness.model.sessions.refresh()
        try await Task.sleep(seconds: 0.02)
        olderScreen.view.layoutIfNeeded()

        XCTAssertNil(RelayAdminOperationsTestSupport.visibleView(identifier: "admin-session-sign-out", in: olderScreen.view))
    }
}
