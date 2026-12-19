import RctlProtocol
import RctlRealtime
import XCTest
@testable import Rctl

/// Ports the browser client's `web/tests/link.test.mjs` cases to the native
/// inputs (connection state instead of status strings).
final class RemoteLinkHealthTests: XCTestCase {
    private func live(rtt: Double?, route: RctlMediaRoute = .direct, local: Bool = true, freeze: Bool = false) -> RemoteLinkHealth {
        var diagnostics = RctlRealtimeDiagnostics()
        diagnostics.roundTripMilliseconds = rtt
        diagnostics.route = route
        return RemoteLinkHealth(.init(state: .connected, videoHealth: .flowing, videoAvailable: true,
                                      diagnostics: diagnostics, isLocal: local, recentFreeze: freeze))
    }

    func testShortLANRoundTripIsGoodAndSaysNothingMore() {
        let health = live(rtt: 12)
        XCTAssertEqual(health.level, .good)
        XCTAssertEqual(health.route, .lan)
        XCTAssertEqual(health.latency, "12 ms")
        XCTAssertNil(health.reason)
        XCTAssertEqual(health.summary, "Connected · Local network")
        XCTAssertFalse(health.isTrouble)
    }

    func testSubMillisecondRoundTripReadsLessThanOne() {
        XCTAssertEqual(RemoteLinkHealth.formatLatency(0), "<1 ms")
        XCTAssertEqual(RemoteLinkHealth.formatLatency(0.4), "<1 ms")
        XCTAssertEqual(RemoteLinkHealth.formatLatency(1), "1 ms")
        XCTAssertEqual(RemoteLinkHealth.formatLatency(999), "999 ms")
        XCTAssertEqual(RemoteLinkHealth.formatLatency(1240), "1.2 s")
        XCTAssertEqual(live(rtt: 0).latency, "<1 ms")
    }

    func testRouteSaysHowMediaTravelsNotHowTheSessionWasOpened() {
        XCTAssertEqual(live(rtt: 30, route: .direct, local: false).route, .direct)
        XCTAssertEqual(live(rtt: 30, route: .turn, local: false).route, .relay)
        XCTAssertEqual(live(rtt: 30, route: .turn, local: true).route, .lan, "A LAN session is the local network")
        XCTAssertNil(live(rtt: 30, route: .unknown, local: false).route, "No measured pair: the route is not claimed")
        XCTAssertEqual(live(rtt: 30, route: .unknown, local: false).routeDetail, "—")
        XCTAssertEqual(live(rtt: 30, route: .turn, local: false).summary, "Connected · Through the relay")
    }

    func testLatencyAndNewFreezesDegradeTheLevelWithOneLineReason() {
        let fair = live(rtt: 120, local: false)
        XCTAssertEqual(fair.level, .fair)
        XCTAssertEqual(fair.reason, "Long round trip · 120 ms")
        XCTAssertEqual(live(rtt: 240, local: false).level, .poor)
        let froze = live(rtt: 20, local: false, freeze: true)
        XCTAssertEqual(froze.level, .fair)
        XCTAssertEqual(froze.reason, "The video froze a moment ago")
        let frozeSlow = live(rtt: 120, local: false, freeze: true)
        XCTAssertEqual(frozeSlow.level, .poor)
        XCTAssertEqual(frozeSlow.reason, "Video froze · 120 ms round trip")
        let settled = live(rtt: 20, local: false, freeze: false)
        XCTAssertEqual(settled.level, .good, "Old freezes alone do not keep the status amber")
        XCTAssertNil(settled.reason)
    }

    func testStillScreenWithFewFramesIsNotDegraded() {
        var diagnostics = RctlRealtimeDiagnostics()
        diagnostics.framesPerSecond = 1
        diagnostics.roundTripMilliseconds = 20
        let health = RemoteLinkHealth(.init(state: .connected, videoHealth: .flowing, videoAvailable: true, diagnostics: diagnostics, isLocal: true))
        XCTAssertEqual(health.level, .good)
    }

    func testTransportStatesWinOverStaleSamples() {
        var diagnostics = RctlRealtimeDiagnostics()
        diagnostics.roundTripMilliseconds = 12
        let reconnecting = RemoteLinkHealth(.init(state: .failed, reconnecting: true, diagnostics: diagnostics, isLocal: true))
        XCTAssertEqual(reconnecting.level, .fair)
        XCTAssertNil(reconnecting.latency)
        XCTAssertEqual(reconnecting.reason, "Reconnecting to the device")
        let connecting = RemoteLinkHealth(.init(state: .signaling, diagnostics: diagnostics, isLocal: true))
        XCTAssertEqual(connecting.level, .connecting)
        XCTAssertEqual(connecting.summary, "Connecting")
        XCTAssertNil(connecting.reason)
        XCTAssertEqual(RemoteLinkHealth(.init(state: .failed, isLocal: true)).level, .down)
        XCTAssertEqual(RemoteLinkHealth(.init(state: .disconnected, isLocal: false)).reason, "Not connected")
        XCTAssertEqual(RemoteLinkHealth(.init(state: .closed, isLocal: false)).reason, "Session ended")
        let waiting = RemoteLinkHealth(.init(state: .connected, videoHealth: .waiting, videoAvailable: false, diagnostics: diagnostics, isLocal: true))
        XCTAssertEqual(waiting.level, .connecting, "Before the first frame the link is not good yet")
        XCTAssertEqual(waiting.summary, "Waiting for video")
    }

    func testStalledVideoIsPoorWhileItLasts() {
        let stalled = RemoteLinkHealth(.init(state: .connected, videoHealth: .stalled, videoAvailable: false, isLocal: true))
        XCTAssertEqual(stalled.level, .poor)
        XCTAssertEqual(stalled.reason, "Video paused · no fresh frames")
        XCTAssertTrue(stalled.isTrouble)
    }

    func testUnknownRoundTripShowsNoNumber() {
        XCTAssertNil(live(rtt: nil).latency)
        XCTAssertNil(live(rtt: .nan).latency)
        XCTAssertEqual(live(rtt: nil).level, .good)
    }

    func testFreezeKeepsAmberForTenSecondsAndSurvivesReconnect() {
        var tracker = RemoteFreezeTracker()
        tracker.observe(.waiting, at: 0)
        tracker.observe(.flowing, at: 1)
        XCTAssertFalse(tracker.recentFreeze(at: 1))
        tracker.observe(.stalled, at: 5)
        XCTAssertTrue(tracker.recentFreeze(at: 5))
        XCTAssertTrue(tracker.recentFreeze(at: 14.9))
        XCTAssertFalse(tracker.recentFreeze(at: 15))
        XCTAssertEqual(tracker.freezeWindowEnd(), 15)
        // A reconnect starts from waiting again; the earlier freeze keeps its time.
        tracker.observe(.waiting, at: 6)
        tracker.observe(.flowing, at: 7)
        XCTAssertTrue(tracker.recentFreeze(at: 8))
        // Waiting → stalled (never flowed) is not a freeze of a live picture.
        var fresh = RemoteFreezeTracker()
        fresh.observe(.waiting, at: 0)
        fresh.observe(.stalled, at: 3)
        XCTAssertFalse(fresh.recentFreeze(at: 3))
    }

    func testNoticeShowsNewTroubleForSixSecondsAndIgnoresChangingNumbers() {
        var policy = RemoteLinkNoticePolicy()
        XCTAssertNil(policy.update(live(rtt: 12), at: 0))
        XCTAssertEqual(policy.update(live(rtt: 120, local: false), at: 1), "Long round trip · 120 ms")
        // Same kind with a new figure updates the text without restarting the timer.
        XCTAssertEqual(policy.update(live(rtt: 95, local: false), at: 5), "Long round trip · 95 ms")
        XCTAssertNil(policy.update(live(rtt: 95, local: false), at: 7.1), "The notice fades after six seconds")
        // A new kind of trouble shows again.
        XCTAssertEqual(policy.update(live(rtt: 95, local: false, freeze: true), at: 8), "Video froze · 95 ms round trip")
        // Recovery clears it, and the same trouble later is news again.
        XCTAssertNil(policy.update(live(rtt: 12), at: 9))
        XCTAssertEqual(policy.update(live(rtt: 120, local: false), at: 10), "Long round trip · 120 ms")
        XCTAssertEqual(RemoteLinkNoticePolicy.kind(of: "Long round trip · 12 ms"), RemoteLinkNoticePolicy.kind(of: "Long round trip · 120 ms"))
    }

    func testConnectingIsNeverANotice() {
        var policy = RemoteLinkNoticePolicy()
        XCTAssertNil(policy.update(RemoteLinkHealth(.init(state: .signaling, isLocal: true)), at: 0))
    }

    func testCompatibilityNoticeOnlyForMinorDifferences() {
        let app = WireProtocolVersion(major: 1, minor: 1)
        XCTAssertNil(RemoteCompatibilityNotice.message(device: nil, app: app))
        XCTAssertNil(RemoteCompatibilityNotice.message(device: app, app: app))
        XCTAssertNil(RemoteCompatibilityNotice.message(device: WireProtocolVersion(major: 2, minor: 0), app: app),
                     "A major mismatch never connects; it is not a notice")
        let newer = RemoteCompatibilityNotice.message(device: WireProtocolVersion(major: 1, minor: 2), app: app)
        XCTAssertEqual(newer, "The device is newer than this app (feature level 2, app 1). Update the app for every tool.")
        let older = RemoteCompatibilityNotice.message(device: WireProtocolVersion(major: 1, minor: 0), app: app)
        XCTAssertEqual(older, "The device software is older than this app (feature level 0, app 1). Some tools may be unavailable.")
        XCTAssertNil(RemoteCompatibilityNotice.version(major: nil, minor: 1))
        XCTAssertNil(RemoteCompatibilityNotice.version(major: 0, minor: 1))
        XCTAssertEqual(RemoteCompatibilityNotice.version(major: 1, minor: 3), WireProtocolVersion(major: 1, minor: 3))
    }
}
