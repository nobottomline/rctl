import Combine
import Foundation
import RctlClient
import RctlRealtime
import UIKit
import XCTest
@testable import Rctl

/// Targeted regression, parity, thread-safety, lifecycle, and leak tests
/// covering the Phase 2 performance and reliability improvements.
@MainActor
final class AppPerformanceAndLifecycleRegressionTests: XCTestCase {
    private let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)
    private let utc = TimeZone(identifier: "UTC")!
    private let us = Locale(identifier: "en_US")

    // MARK: - Formatting & Fast-Path Parity

    func testBytesFormattingMatchesReferenceFormatterAcrossRanges() {
        let posix = Locale(identifier: "en_US_POSIX")
        let units = ["B", "KB", "MB", "GB", "TB"]
        func reference(_ count: Int64?) -> String {
            guard let count, count > 0 else { return "—" }
            var value = Double(count)
            var unit = 0
            while value >= 1024, unit < units.count - 1 {
                value /= 1024
                unit += 1
            }
            let digits = value >= 100 || unit == 0 ? 0 : 1
            return String(format: "%.\(digits)f %@", locale: posix, value, units[unit])
        }

        let cases: [Int64?] = [
            nil, -100, 0, 1, 512, 1023, 1024, 1025, 1_536, 1_999,
            10_240, 102_348, 102_349, 102_400, 102_401,
            1_048_575, 1_048_576, 1_572_864, 104_857_599, 104_857_600,
            240 * 1_048_576, 1_073_741_824, 3_500_000_000,
            1_099_511_627_776, 150 * 1_099_511_627_776, Int64.max,
        ]
        for value in cases {
            XCTAssertEqual(RelayAdminFormat.bytes(value), reference(value), "Mismatch for \(String(describing: value))")
        }
    }

    func testDescribeClientHintsParityAndPriority() {
        let chromeWin = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/131.0 Safari/537.36"
        XCTAssertEqual(
            RelayAdminFormat.describeClient(userAgent: chromeWin, hints: #""BRAVE";v="131", "Google Chrome";v="131""#),
            "Brave · Windows"
        )
        XCTAssertEqual(
            RelayAdminFormat.describeClient(userAgent: chromeWin, hints: #""Opera";v="116", "Microsoft Edge";v="131""#),
            "Edge · Windows",
            "Edge takes precedence over Opera"
        )
        XCTAssertEqual(
            RelayAdminFormat.describeClient(userAgent: chromeWin, hints: #""OPR";v="116", "Google Chrome";v="131""#),
            "Opera · Windows"
        )
        XCTAssertEqual(
            RelayAdminFormat.describeClient(userAgent: chromeWin, hints: #""google chrome";v="131""#),
            "Chrome · Windows"
        )
        XCTAssertEqual(
            RelayAdminFormat.describeClient(userAgent: chromeWin, hints: #"unclosed"Brave"#),
            "Brave · Windows",
            "Matches components(separatedBy: \"\\\"\") behavior for trailing odd segment"
        )
        XCTAssertEqual(
            RelayAdminFormat.describeClient(userAgent: "Mozilla/5.0 (Windows NT 10.0)", hints: #""Brave";v="131""#),
            "Brave",
            "Without a recognized browser token in UA, preserves brand-only output"
        )
    }

    func testDeviceIsCodeEdgeCases() {
        for valid in ["a", "a_1", "protocol_major_mismatch", "z09_"] {
            XCTAssertTrue(RelayAdminDeviceDisplay.isCode(valid), valid)
        }
        for invalid in ["", "1abc", "_abc", "Abc", "a-b", "a b", "a\n", "hello.", "é_code"] {
            XCTAssertFalse(RelayAdminDeviceDisplay.isCode(invalid), invalid.debugDescription)
        }
    }

    func testActivityFastDetailParserMatchesJSONSerializationFallbackOnAllEdgeCases() {
        let detailPayloads: [String?] = [
            nil,
            "",
            "{}",
            #"{"device_id":"dev-studio","status":"approved"}"#,
            #"{"device_id":"dev-studio","count":42,"ok":true,"fail":false,"empty":null}"#,
            #"{"controller_id":"ctl_abcdefghijklmnopqrstuvwxyz","controller_name":"Phone","session_id":"sess_1"}"#,
            #"{"a":"1","a":null}"#,
            #"{"a":null,"a":"hello"}"#,
            #"{"a":null,"a":null}"#,
            #"{"a":"1","a":"2"}"#,
            #"{"escaped":"hello \"world\"","unicode":"\u0041\u0042"}"#,
            #"{"nested":{"x":1},"arr":["a","b"],"flat":"ok"}"#,
            #"{"float":1.5,"neg":-7,"negzero":-0,"huge":12345678901234567890}"#,
            #"{"invalid":1} trailing"#,
            "not json at all",
            #"{"\u0063ontroller_id":"ctl_escaped"}"#,
        ]

        func referenceSummary(for entry: RelayAdminAuditEntry) -> String {
            let fields = entry.detailFields
            guard !fields.isEmpty else { return "" }
            let hidden: Set<String> = ["controller_name", "session_id", "current_session_id", "retention_seconds"]
            return fields.keys.sorted().filter { !hidden.contains($0) }.compactMap { key in
                guard let value = fields[key], !value.isEmpty else { return nil }
                return value.count > 20 ? RelayAdminFormat.shortID(value, head: 10, tail: 4) : value
            }.joined(separator: " · ")
        }

        for (index, payload) in detailPayloads.enumerated() {
            var entry = RelayAdminAuditEntry(id: Int64(index), event: "admin_device_approved")
            entry.detail = payload
            XCTAssertEqual(
                RelayAdminActivityFormat.summary(for: entry),
                referenceSummary(for: entry),
                "Summary mismatch for payload: \(String(describing: payload))"
            )
            XCTAssertEqual(
                RelayAdminActivityFormat.fastDetailFields(for: entry),
                entry.detailFields,
                "Detail fields mismatch for payload: \(String(describing: payload))"
            )
        }

        // Escaped controller_id must still match concernsController via JSON fallback.
        var escaped = RelayAdminAuditEntry(id: 99, event: "controller_renamed")
        escaped.detail = #"{"\u0063ontroller_id":"ctl_escaped"}"#
        XCTAssertTrue(RelayAdminActivityFormat.concernsController(escaped, controllerID: "ctl_escaped"))
        XCTAssertFalse(RelayAdminActivityFormat.concernsController(escaped, controllerID: "ctl_other"))

        // Retention keys: both real `enrollments` and demo `tokens`.
        var demoRetention = RelayAdminAuditEntry(id: 100, event: "history_retention_applied")
        demoRetention.detail = #"{"controllers":3,"tokens":7}"#
        XCTAssertEqual(RelayAdminActivityPresentation.summary(for: demoRetention), "3 controllers · 7 tokens")
    }

    func testActivitySearchParityAcrossSpacesAndUnicodeCaseFolding() {
        var entry = RelayAdminAuditEntry(id: 1, event: "admin_device_approved")
        entry.timestamp = Int64(fixedNow.timeIntervalSince1970 - 60)
        entry.ip = "198.51.100.7"
        entry.detail = #"{"device_id":"İstanbul-iPad"}"#
        entry.actorKind = .admin
        entry.actorID = "sess_1"
        entry.actorUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) Version/18.2 Safari/605.1.15"

        func count(query: String) -> Int {
            RelayAdminActivityViewState(
                entries: [entry],
                hasMore: false,
                isLoadingMore: false,
                filter: RelayAdminActivityFilter(query: query),
                sessions: [],
                controllers: [],
                now: fixedNow,
                locale: us,
                timeZone: utc
            ).rows.count
        }

        XCTAssertEqual(count(query: "safari · macos"), 1, "Latin-1 middle dot + ASCII match")
        XCTAssertEqual(count(query: "approved 198.51"), 1, "Cross-field space-separated match")
        XCTAssertEqual(count(query: "istanbul"), 0, "Turkish dotted İ lowercases to i + combining dot, not plain i+s")
        XCTAssertEqual(count(query: "i"), 1, "Exotic uppercase İ still matches ASCII 'i' via fallback")
        XCTAssertEqual(count(query: "nonexistent"), 0)

        // NFD combining marks, Unicode Prepend, and CRLF grapheme clusters must not be split by ASCII fast path.
        var nfdEntry = RelayAdminAuditEntry(id: 2, event: "admin_device_approved")
        nfdEntry.timestamp = Int64(fixedNow.timeIntervalSince1970 - 60)
        nfdEntry.detail = "{\"device_id\":\"cafe\u{0301}\"}"
        func nfdResult(_ query: String) -> Int {
            RelayAdminActivityViewState(
                entries: [nfdEntry],
                hasMore: false,
                isLoadingMore: false,
                filter: RelayAdminActivityFilter(query: query),
                sessions: [],
                controllers: [],
                now: fixedNow,
                locale: us,
                timeZone: utc
            ).rows.count
        }
        XCTAssertEqual(nfdResult("cafe"), 0, "NFD 'cafe\\u{0301}' must not false-match 'cafe'")
        XCTAssertEqual(nfdResult("caf"), 1, "Prefix before combining cluster still matches")

        var prependEntry = RelayAdminAuditEntry(id: 3, event: "admin_device_approved")
        prependEntry.timestamp = Int64(fixedNow.timeIntervalSince1970 - 60)
        prependEntry.detail = "{\"device_id\":\"\u{0600}123\"}"
        let prependMatches = RelayAdminActivityViewState(
            entries: [prependEntry],
            hasMore: false,
            isLoadingMore: false,
            filter: RelayAdminActivityFilter(query: "123"),
            sessions: [],
            controllers: [],
            now: fixedNow,
            locale: us,
            timeZone: utc
        ).rows.count
        XCTAssertEqual(prependMatches, 0, "Unicode Prepend grapheme '\\u{0600}1' must not be split by '123'")

        // Direct fieldMatches parity for CRLF grapheme boundaries (trimmedQuery strips edge newlines).
        XCTAssertFalse(
            RelayAdminActivityViewState.fieldMatches("line1\r\nline2", queryLower: "line1\r", queryASCIIBytes: Array("line1\r".utf8)),
            "Query ending in CR must not split CRLF grapheme"
        )
        XCTAssertFalse(
            RelayAdminActivityViewState.fieldMatches("line1\r\nline2", queryLower: "\nline2", queryASCIIBytes: Array("\nline2".utf8)),
            "Query starting with LF must not split CRLF grapheme"
        )
        XCTAssertTrue(
            RelayAdminActivityViewState.fieldMatches("line1\r\nline2", queryLower: "line1\r\nline2", queryASCIIBytes: Array("line1\r\nline2".utf8)),
            "Full CRLF grapheme still matches"
        )
    }

    func testUpdatesUTCHourConversionAcrossTimeZonesAndPre1970() throws {
        let ny = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let chatham = try XCTUnwrap(TimeZone(identifier: "Pacific/Chatham"))
        let dates = [
            Date(timeIntervalSince1970: 1_797_560_520), // Dec 18, 2026 (EST)
            Date(timeIntervalSince1970: 1_784_000_000), // Jul 14, 2026 (EDT)
            Date(timeIntervalSince1970: -86_400 * 5),   // Dec 27, 1969
        ]
        var refCal = Calendar(identifier: .gregorian)
        refCal.timeZone = utc

        for date in dates {
            for tz in [utc, ny, chatham] {
                let refFormatter = DateFormatter()
                refFormatter.locale = us
                refFormatter.timeZone = tz
                refFormatter.dateStyle = .none
                refFormatter.timeStyle = .short

                let options = RelayAdminUpdatesViewState.hourMenuOptions(selectedHourUTC: 5, now: date, locale: us, timeZone: tz)
                XCTAssertEqual(options.count, 24)
                for hour in 0..<24 {
                    var comps = refCal.dateComponents([.year, .month, .day], from: date)
                    comps.hour = hour
                    comps.minute = 0
                    comps.second = 0
                    let expectedDate = try XCTUnwrap(refCal.date(from: comps))
                    let expectedShort = refFormatter.string(from: expectedDate)
                    XCTAssertEqual(options[hour].localSubtitle, "\(expectedShort) local")
                    XCTAssertEqual(RelayAdminUpdatesViewState.localTimeShort(forHourUTC: hour, now: date, locale: us, timeZone: tz), expectedShort)
                }
            }
        }
    }

    // MARK: - Concurrent Thread-Safety Stress Tests

    func testSharedFormattersAreThreadSafeUnderConcurrentLoad() async {
        let locales = [Locale(identifier: "en_US"), Locale(identifier: "en_GB"), Locale(identifier: "de_DE")]
        let zones = [TimeZone(identifier: "UTC")!, TimeZone(identifier: "Asia/Kolkata")!, TimeZone(identifier: "America/New_York")!]
        let now = fixedNow

        await withTaskGroup(of: Int.self) { group in
            for worker in 0..<8 {
                group.addTask {
                    var total = 0
                    var diag = RctlRealtimeDiagnostics()
                    diag.framesPerSecond = 59.8
                    diag.bitsPerSecond = 4_200_000
                    diag.packetLossPercent = 0.1
                    diag.roundTripMilliseconds = 14
                    diag.route = .direct
                    for i in 0..<150 {
                        let locale = locales[(worker + i) % locales.count]
                        let tz = zones[(worker + i) % zones.count]
                        let abs = RelayAdminFormat.absolute(1_797_560_520 + Int64(i * 60), locale: locale, timeZone: tz)
                        let hour = RelayAdminUpdatesViewState.localTimeShort(forHourUTC: i % 24, now: now, locale: locale, timeZone: tz)
                        let metrics = RemoteDiagnosticsPresentation(diag, locale: locale)
                        total &+= abs.utf8.count &+ hour.utf8.count &+ metrics.bitrate.value.utf8.count
                    }
                    return total
                }
            }
            var sum = 0
            for await partial in group {
                XCTAssertGreaterThan(partial, 0)
                sum &+= partial
            }
            XCTAssertGreaterThan(sum, 0)
        }
    }

    // MARK: - DesignSystem Batching, Caching & Icon Lazy Path

    func testRCLabelBatchUpdatesRebuildsAtMostOnce() {
        let label = RCLabel("Initial", style: .body, color: RCColor.text)
        let before = label.rebuildCount

        label.performBatchUpdates {
            label.text = "Initial"
            label.style = .body
            label.color = RCColor.text
        }
        XCTAssertEqual(label.rebuildCount, before, "Unchanged batch must not rebuild")

        label.performBatchUpdates {
            label.text = "Updated"
            label.style = .monoSmall
            label.color = RCColor.textSecondary
            label.lineBreakMode = .byTruncatingMiddle
            label.textAlignment = .right
        }
        XCTAssertEqual(label.rebuildCount, before + 1, "Multi-property batch rebuilds exactly once")
        XCTAssertEqual(label.text, "Updated")
        XCTAssertEqual(label.style, .monoSmall)
    }

    func testListTextMetricsCacheInvalidatesCleanly() {
        let traits = UITraitCollection(preferredContentSizeCategory: .large)
        let first = ListTextMetrics.naturalWidth("Studio iPad", style: .bodyStrong, traits: traits)
        let second = ListTextMetrics.naturalWidth("Studio iPad", style: .bodyStrong, traits: traits)
        XCTAssertEqual(first, second)
        RCTypography.invalidateCache()
        let after = ListTextMetrics.naturalWidth("Studio iPad", style: .bodyStrong, traits: traits)
        XCTAssertEqual(first, after)
    }

    func testCollectionListFastPathClearsAccessibilityActionsWhenProviderBecomesNil() {
        struct Item: Identifiable, Hashable, Sendable {
            let id: String
            var title: String
        }
        let host = ListsTraitHost(category: .large)
        defer { host.tearDown() }

        let list = RCCollectionList<Item> { RCListRow.Content(title: $0.title) }
        list.frame = CGRect(x: 0, y: 0, width: 390, height: 400)
        host.host(list)
        let items = [Item(id: "a", title: "Alpha")]
        list.accessibilityActionsProvider = { _ in
            [UIAccessibilityCustomAction(name: "Filter", target: nil, selector: #selector(NSObject.description))]
        }
        list.apply(items: items, animated: false)
        list.collectionView.layoutIfNeeded()
        XCTAssertEqual(list.collectionView.cellForItem(at: IndexPath(item: 0, section: 0))?.accessibilityCustomActions?.count, 1)

        list.accessibilityActionsProvider = nil
        list.apply(items: items, animated: false)
        XCTAssertNil(list.collectionView.cellForItem(at: IndexPath(item: 0, section: 0))?.accessibilityCustomActions)
    }

    func testIconViewDetachedDuringAnimationDeallocatesWithoutLeak() {
        let host = PrimitiveTestHost()
        defer { host.tearDown() }
        weak var weakIcon: RCIconView?
        autoreleasepool {
            let icon = RCIconView(.refreshCw, pointSize: 20)
            weakIcon = icon
            host.add(icon, frame: CGRect(x: 10, y: 10, width: 32, height: 32))
            icon.drawIn(duration: 1.0)
            XCTAssertFalse(icon.isShowingBitmap)
            icon.removeFromSuperview()
        }
        XCTAssertNil(weakIcon, "Removing an animating RCIconView from its window must cancel pending settle selectors")
    }

    func testListGroupResetsSharedBadgeStackingWhenWidthDropsToZero() {
        let host = ListsTraitHost(category: .large)
        defer { host.tearDown() }

        let rowA = RCListRow(content: RCListRow.Content(
            title: "Very long studio device name that forces stacking in narrow widths",
            detail: "192.168.1.25:8080",
            trailing: .badgeAndChevron(text: "Connected", tone: .success, busy: false)
        ))
        let rowB = RCListRow(content: RCListRow.Content(
            title: "Short",
            trailing: .badgeAndChevron(text: "Online", tone: .success, busy: false)
        ))
        let group = host.host(RCListGroupView())
        group.setItems([
            RCListGroupView.Item(id: "a", view: rowA),
            RCListGroupView.Item(id: "b", view: rowB),
        ], animated: false)

        let narrowFit = CGSize(width: 240, height: CGFloat.greatestFiniteMagnitude)
        let unstackedBHeight = rowB.sizeThatFits(narrowFit).height
        _ = group.sizeThatFits(narrowFit)
        let stackedBHeight = rowB.sizeThatFits(narrowFit).height
        XCTAssertGreaterThan(stackedBHeight, unstackedBHeight, "Narrow sibling must force shared badge stacking on rowB")

        _ = group.sizeThatFits(CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        let resetBHeight = rowB.sizeThatFits(narrowFit).height
        XCTAssertEqual(resetBHeight, unstackedBHeight, "Zero width must reset shared badge stacking on every row")
    }

    func testListRowFlashHighlightClearsOnImmediateDetachAndReattach() {
        let host = ListsTraitHost(category: .large)
        defer { host.tearDown() }

        let row = host.host(RCListRow(content: RCListRow.Content(title: "Studio iPad", trailing: .chevron)))
        row.frame = CGRect(x: 0, y: 0, width: 360, height: 56)
        row.layoutIfNeeded()

        // Fast tap triggers a flashed highlight without `isHighlighted` staying true.
        row.sendActions(for: .touchUpInside)
        XCTAssertTrue(row.isHighlightVisible)

        // Detaching immediately (e.g., non-animated navigation or column switch) must clear highlight.
        row.removeFromSuperview()
        XCTAssertFalse(row.isHighlightVisible, "Detaching during flash must clear highlight immediately")

        // Re-attaching the row must not present a stuck highlight.
        host.host(row)
        XCTAssertFalse(row.isHighlightVisible, "Re-attached row must remain unhighlighted")
    }

    func testAmbientBackgroundViewRebuildsOnReattachAfterCancelledLiveResize() async throws {
        let host = PrimitiveTestHost()
        defer { host.tearDown() }

        let ambient = RCAmbientBackgroundView()
        host.add(ambient, frame: CGRect(x: 0, y: 0, width: 320, height: 640))
        ambient.layoutIfNeeded()
        XCTAssertEqual(ambient.composition?.size, CGSize(width: 320, height: 640))

        // First resize updates immediately and records `lastResizeTime`; second resize enters deferred live-resize.
        ambient.frame = CGRect(x: 0, y: 0, width: 340, height: 640)
        ambient.layoutIfNeeded()
        XCTAssertEqual(ambient.composition?.size, CGSize(width: 340, height: 640))

        ambient.frame = CGRect(x: 0, y: 0, width: 360, height: 640)
        ambient.layoutIfNeeded()
        XCTAssertEqual(ambient.composition?.size, CGSize(width: 340, height: 640))

        // Detaching cancels `settleResize`; waiting proves it stays idle while detached.
        ambient.removeFromSuperview()
        try await Task.sleep(seconds: 0.22)
        XCTAssertEqual(ambient.composition?.size, CGSize(width: 340, height: 640))

        // Re-attaching with unchanged bounds must schedule layout and rebuild to current bounds.
        host.container.addSubview(ambient)
        ambient.layoutIfNeeded()
        XCTAssertEqual(ambient.composition?.size, CGSize(width: 360, height: 640))
    }

    func testCachedFormattersClearOnLocaleTimeZoneAndSignificantTimeChangeNotifications() {
        var diag = RctlRealtimeDiagnostics()
        diag.framesPerSecond = 60.0
        diag.bitsPerSecond = 4_000_000
        diag.packetLossPercent = 0.0
        diag.roundTripMilliseconds = 12
        diag.route = .direct

        func populateAll() {
            _ = RelayAdminFormat.absolute(1_797_560_520, locale: us, timeZone: utc)
            _ = RelayAdminUpdatesViewState.localTimeShort(forHourUTC: 5, now: fixedNow, locale: us, timeZone: utc)
            _ = RemoteDiagnosticsPresentation(diag, locale: us)
        }

        populateAll()
        XCTAssertGreaterThan(RelayAdminFormat.cachedFormatterCountForTesting, 0)
        XCTAssertGreaterThan(RelayAdminUpdatesViewState.cachedTimeFormatterCountForTesting, 0)
        XCTAssertGreaterThan(RemoteDiagnosticsPresentation.cachedLocaleFormatterCountForTesting, 0)

        NotificationCenter.default.post(name: NSLocale.currentLocaleDidChangeNotification, object: nil)
        XCTAssertEqual(RelayAdminFormat.cachedFormatterCountForTesting, 0)
        XCTAssertEqual(RelayAdminUpdatesViewState.cachedTimeFormatterCountForTesting, 0)
        XCTAssertEqual(RemoteDiagnosticsPresentation.cachedLocaleFormatterCountForTesting, 0)

        populateAll()
        NotificationCenter.default.post(name: .NSSystemTimeZoneDidChange, object: nil)
        XCTAssertEqual(RelayAdminFormat.cachedFormatterCountForTesting, 0)
        XCTAssertEqual(RelayAdminUpdatesViewState.cachedTimeFormatterCountForTesting, 0)

        populateAll()
        NotificationCenter.default.post(name: UIApplication.significantTimeChangeNotification, object: nil)
        XCTAssertEqual(RelayAdminFormat.cachedFormatterCountForTesting, 0)
        XCTAssertEqual(RelayAdminUpdatesViewState.cachedTimeFormatterCountForTesting, 0)
    }

    // MARK: - Remote Session & Touch Tracker

    func testRemoteSessionSuppressesRedundantAnd1HzDiagnosticsObjectWillChange() {
        let model = RemoteSessionModel(appModel: makeIsolatedControllerAppModel(), deviceID: "dev-1")
        defer { model.disconnect() }
        model.handle(.connection(.connected))
        model.handle(.channel(label: "control", state: .open))
        model.handle(.videoHealth(.flowing))

        var willChangeEvents = 0
        var diagnosticsEvents = 0
        let c1 = model.objectWillChange.sink { _ in willChangeEvents += 1 }
        let c2 = model.diagnosticsDidChange.sink { _ in diagnosticsEvents += 1 }
        defer { c1.cancel(); c2.cancel() }

        // Identical state events must not fire objectWillChange.
        model.handle(.connection(.connected))
        model.handle(.channel(label: "control", state: .open))
        model.handle(.videoHealth(.flowing))
        XCTAssertEqual(willChangeEvents, 0)

        // Changing 1Hz diagnostics must emit on diagnosticsDidChange, never objectWillChange.
        var diag = RctlRealtimeDiagnostics()
        diag.framesPerSecond = 60.0
        diag.bitsPerSecond = 4_500_000
        diag.route = .direct
        model.handle(.diagnostics(diag))
        model.handle(.diagnostics(diag)) // Identical duplicate
        XCTAssertEqual(willChangeEvents, 0)
        XCTAssertEqual(diagnosticsEvents, 1)
        XCTAssertEqual(model.diagnostics.framesPerSecond, 60.0)
    }

    // MARK: - Lifecycle, Battery ("Idle Means Idle") & Leak Regressions

    func testAppEnvironmentDeallocatesCleanlyWhenPresenceTaskIsActive() async throws {
        let suite = "rctl.tests.presence.dealloc.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let profiles = ControllerProfileStore(defaults: defaults)
        let controller = PairedController(id: "ctl_leak", name: "Phone", platform: "ios", scopes: [.screenView])
        try profiles.save(ControllerProfile(origin: "https://relay.example", relayID: "relay_leak", controller: controller))

        weak var weakEnv: AppEnvironment?
        weak var weakAppModel: ControllerAppModel?
        do {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [CoreRequestStub.self]
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            let keychain = KeychainControllerStore(namespace: suite, preferSecureEnclave: false)
            let appModel = ControllerAppModel(api: ControllerAPIClient(session: session), keychain: keychain, profiles: profiles)
            let env = AppEnvironment(
                appModel: appModel,
                localDevices: LocalDevicesModel(defaults: defaults),
                appearance: RCAppearanceStore(defaults: defaults)
            )
            weakEnv = env
            weakAppModel = appModel
            env.lifecycle.setActive(true)
            await Task.yield()
            _ = env
        }
        // Allow cancelled task teardown to settle on the main actor.
        for _ in 0..<10 where weakEnv != nil || weakAppModel != nil {
            try await Task.sleep(seconds: 0.02)
        }
        XCTAssertNil(weakEnv, "AppEnvironment must not leak")
        XCTAssertNil(weakAppModel, "PresenceCoordinator task must not retain ControllerAppModel after dealloc")
    }

    func testPairingCodeScreenPausesTickerAndRestoresIdleTimerOnBackgrounding() async throws {
        let suite = "rctl.tests.pairing.lifecycle.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            UIApplication.shared.isIdleTimerDisabled = false
        }

        let harness = RelayAdminModelHarness()
        let env = AppEnvironment(
            appModel: makeIsolatedControllerAppModel(),
            localDevices: LocalDevicesModel(defaults: defaults),
            appearance: RCAppearanceStore(defaults: defaults),
            relayAdmin: harness.model,
            deviceOwnerAuthentication: StubDeviceOwnerAuthentication()
        )
        env.lifecycle.setActive(true)

        let pairing = try await harness.model.controllers.createPairing(name: "Phone", scopes: RelayAdminScopeCatalog.everyday, ttlSeconds: 300)
        let relay = try XCTUnwrap(harness.model.context)

        let nav = env.router.makeRootNavigationController()
        let window = makeSceneWindow()
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = nav
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        window.layoutIfNeeded()
        try await Task.sleep(seconds: 0.05)

        weak var weakScreen: RelayAdminPairingCodeViewController?
        do {
            let screen = RelayAdminPairingCodeViewController(
                environment: env,
                pairing: pairing,
                relay: relay,
                scopes: RelayAdminScopeCatalog.everyday,
                knownControllerIDs: []
            )
            weakScreen = screen
            nav.pushViewController(screen, animated: false)
            window.layoutIfNeeded()
            try await awaitCondition("pairing code visible") { screen.isTickerRunningForTesting }
            XCTAssertTrue(UIApplication.shared.isIdleTimerDisabled)

            // Scene deactivates / backgrounds: must stop timer and allow device sleep.
            env.lifecycle.setActive(false)
            XCTAssertFalse(screen.isTickerRunningForTesting, "Backgrounding must stop the pairing ticker")
            XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled, "Backgrounding must restore idle timer")

            // Scene returns to foreground while visible: resumes cleanly.
            env.lifecycle.setActive(true)
            XCTAssertTrue(screen.isTickerRunningForTesting)
            XCTAssertTrue(UIApplication.shared.isIdleTimerDisabled)

            nav.popViewController(animated: false)
            window.layoutIfNeeded()
        }
        try await awaitCondition("pairing code screen deallocates") { weakScreen == nil }
        XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled)
    }

    func testGuestInvitationScreenPausesTickerOnBackgroundingAndDeallocatesCleanly() async throws {
        let suite = "rctl.tests.guest.lifecycle.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let harness = RelayAdminModelHarness()
        let env = AppEnvironment(
            appModel: makeIsolatedControllerAppModel(),
            localDevices: LocalDevicesModel(defaults: defaults),
            appearance: RCAppearanceStore(defaults: defaults),
            relayAdmin: harness.model,
            deviceOwnerAuthentication: StubDeviceOwnerAuthentication()
        )
        env.lifecycle.setActive(true)

        let nowSec = Int64(Date().timeIntervalSince1970)
        let invitation = RelayAdminGuestInvitation(
            id: "g_1",
            invitationURL: "https://relay.example/share/demo-token",
            expiresAt: nowSec + 3_600,
            claimDeadline: nowSec + 600
        )

        let nav = env.router.makeRootNavigationController()
        let window = makeSceneWindow()
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = nav
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        window.layoutIfNeeded()
        try await Task.sleep(seconds: 0.05)

        weak var weakScreen: RelayAdminGuestInvitationViewController?
        do {
            let screen = RelayAdminGuestInvitationViewController(
                environment: env,
                invitation: invitation,
                label: "Guest",
                device: "Studio iPad"
            )
            weakScreen = screen
            nav.pushViewController(screen, animated: false)
            window.layoutIfNeeded()
            try await awaitCondition("guest ticker running") { screen.isTickerRunningForTesting }

            env.lifecycle.setActive(false)
            XCTAssertFalse(screen.isTickerRunningForTesting, "Backgrounding must stop guest countdown ticker")

            env.lifecycle.setActive(true)
            XCTAssertTrue(screen.isTickerRunningForTesting, "Foregrounding must resume guest countdown ticker")

            nav.popViewController(animated: false)
            window.layoutIfNeeded()
        }
        try await awaitCondition("guest invitation screen deallocates") { weakScreen == nil }
    }

    func testPairingAndGuestScreensStayIdleWhenAppearingWhileSceneInactive() async throws {
        let suite = "rctl.tests.inactive.appear.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            UIApplication.shared.isIdleTimerDisabled = false
        }

        let harness = RelayAdminModelHarness()
        let env = AppEnvironment(
            appModel: makeIsolatedControllerAppModel(),
            localDevices: LocalDevicesModel(defaults: defaults),
            appearance: RCAppearanceStore(defaults: defaults),
            relayAdmin: harness.model,
            deviceOwnerAuthentication: StubDeviceOwnerAuthentication()
        )
        // Scene starts inactive (`env.lifecycle.isActive == false`).
        XCTAssertFalse(env.lifecycle.isActive)

        let pairing = try await harness.model.controllers.createPairing(name: "Phone", scopes: RelayAdminScopeCatalog.everyday, ttlSeconds: 300)
        let relay = try XCTUnwrap(harness.model.context)

        let nav = env.router.makeRootNavigationController()
        let window = makeSceneWindow()
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = nav
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        window.layoutIfNeeded()
        try await Task.sleep(seconds: 0.05)

        let pairingScreen = RelayAdminPairingCodeViewController(
            environment: env,
            pairing: pairing,
            relay: relay,
            scopes: RelayAdminScopeCatalog.everyday,
            knownControllerIDs: []
        )
        nav.pushViewController(pairingScreen, animated: false)
        window.layoutIfNeeded()
        try await awaitCondition("pairing screen appeared", timeout: 10) { pairingScreen.isViewVisibleForTesting }
        XCTAssertFalse(pairingScreen.isTickerRunningForTesting, "Pairing ticker must not start while scene is inactive")
        XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled, "Idle timer must not be disabled while scene is inactive")

        env.lifecycle.setActive(true)
        XCTAssertTrue(pairingScreen.isTickerRunningForTesting, "Pairing ticker starts once scene becomes active")
        XCTAssertTrue(UIApplication.shared.isIdleTimerDisabled, "Idle timer activates once scene becomes active")

        env.lifecycle.setActive(false)
        XCTAssertFalse(pairingScreen.isTickerRunningForTesting)
        XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled)
        nav.popViewController(animated: false)
        window.layoutIfNeeded()
        try await awaitCondition("pairing screen dismissed", timeout: 10) { !pairingScreen.isViewVisibleForTesting }

        let nowSec = Int64(Date().timeIntervalSince1970)
        let invitation = RelayAdminGuestInvitation(
            id: "g_inactive",
            invitationURL: "https://relay.example/share/demo-token",
            expiresAt: nowSec + 3_600,
            claimDeadline: nowSec + 600
        )
        let guestScreen = RelayAdminGuestInvitationViewController(
            environment: env,
            invitation: invitation,
            label: "Guest",
            device: "Studio iPad"
        )
        nav.pushViewController(guestScreen, animated: false)
        window.layoutIfNeeded()
        try await awaitCondition("guest screen appeared", timeout: 10) { guestScreen.isViewVisibleForTesting }
        XCTAssertFalse(guestScreen.isTickerRunningForTesting, "Guest ticker must not start while scene is inactive")

        env.lifecycle.setActive(true)
        XCTAssertTrue(guestScreen.isTickerRunningForTesting, "Guest ticker starts once scene becomes active")

        nav.popViewController(animated: false)
        window.layoutIfNeeded()
    }

    func testLocalDevicesModelBatchesReachabilityUpdatesOnCancel() throws {
        let suite = "rctl.tests.local.batch.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let profiles = try (0..<12).map { i in
            LocalDeviceProfile(id: UUID(), name: "iPad \(i)", address: try LocalDeviceAddress("192.168.1.\(10 + i):8080"))
        }
        defaults.set(try JSONEncoder().encode(profiles), forKey: "rctl.controller.local-devices.v1")
        let model = LocalDevicesModel(defaults: defaults)
        model.setForeground(true)

        var emissions = 0
        let cancellable = model.objectWillChange.sink { _ in emissions += 1 }
        defer { cancellable.cancel() }

        let probeTask = Task { await model.probeReachability() }
        model.cancelReachabilityProbe()
        probeTask.cancel()
        // At most a small bounded number of emissions (never O(N) per-device loop emissions).
        XCTAssertLessThanOrEqual(emissions, 2)
    }

    func testRemoteDiagnosticsMatchesNumberFormatterAcrossLocales() {
        let locales = ["en_US", "de_DE", "fr_FR", "es_ES", "en_IN", "ar_EG"].map(Locale.init(identifier:))
        let samples: [(Double?, Double?, Double?, Double?)] = [
            (0, 0, 0, 0),
            (59.84, 4_812_345, 0.25, 18.4),
            (120.0, 1_000_000, 12.5, 1_234),
            (999.9, 1_500_000_000, 100.0, 999_999),
            (-1.2, -5_000, .nan, .infinity),
        ]
        for locale in locales {
            let whole = NumberFormatter()
            whole.locale = locale
            whole.numberStyle = .decimal
            whole.usesGroupingSeparator = true
            whole.minimumFractionDigits = 0
            whole.maximumFractionDigits = 0
            whole.roundingMode = .halfEven

            let tenths = NumberFormatter()
            tenths.locale = locale
            tenths.numberStyle = .decimal
            tenths.usesGroupingSeparator = true
            tenths.minimumFractionDigits = 1
            tenths.maximumFractionDigits = 1
            tenths.roundingMode = .halfEven

            func ref(_ value: Double?, _ fmt: NumberFormatter, suffix: String) -> String {
                guard let value, value.isFinite, let text = fmt.string(from: NSNumber(value: value)) else { return "Unavailable" }
                return text + suffix
            }

            for (fps, bps, loss, rtt) in samples {
                var diag = RctlRealtimeDiagnostics()
                diag.framesPerSecond = fps
                diag.bitsPerSecond = bps
                diag.packetLossPercent = loss
                diag.roundTripMilliseconds = rtt
                diag.route = .direct
                let actual = RemoteDiagnosticsPresentation(diag, locale: locale)
                XCTAssertEqual(actual.framesPerSecond.value, ref(fps, tenths, suffix: ""), "fps \(locale.identifier)")
                XCTAssertEqual(actual.bitrate.value, ref(bps.map { $0 / 1000 }, whole, suffix: " kbps"), "bps \(locale.identifier)")
                XCTAssertEqual(actual.packetLoss.value, ref(loss, tenths, suffix: "%"), "loss \(locale.identifier)")
                XCTAssertEqual(actual.roundTrip.value, ref(rtt, whole, suffix: " ms"), "rtt \(locale.identifier)")
            }
        }
    }

    func testRemoteAudioRegistryPrunesDeadServicesAndViewControllerDeallocates() async throws {
        weak var weakServices: RemoteDeviceServices?
        weak var weakController: RemoteAudioController?
        weak var weakVC: RemoteAudioViewController?

        do {
            let context = RemoteFeatureContext(
                isLocal: true, scopes: nil,
                deviceFeatures: ["audio.playback", "audio.room_mic", "audio.virtual_mic"],
                channels: ["control": .open, "audio": .open, "room-mic": .open, "mic-in": .open],
                connected: true
            )
            let services = RemoteDeviceServices(
                http: nil, realtime: RctlRealtimeSession { _ in },
                deviceName: "Audio iPad", featureContext: context, isDemo: true
            )
            weakServices = services
            let controller = RemoteAudioController.controller(for: services)
            weakController = controller
            let vc = RemoteAudioViewController(controller: controller, shareFiles: TemporaryShareFiles())
            weakVC = vc
            let host = ListsTraitHost(category: .large)
            defer { host.tearDown() }
            vc.view.frame = CGRect(x: 0, y: 0, width: 393, height: 600)
            host.host(vc.view)
            controller.setListen(true)
            try await Task.sleep(seconds: 0.05)
            vc.view.removeFromSuperview()
            // Intentionally drop services without calling invalidate() to prove registry pruning works.
        }

        try await awaitCondition("audio services and view controller deallocate") {
            weakServices == nil && weakVC == nil
        }

        // Trigger pruning via lookup on a fresh services instance.
        let probe = RemoteDeviceServices(
            http: nil, realtime: RctlRealtimeSession { _ in },
            deviceName: "Probe", featureContext: RemoteFeatureContext(isLocal: true, scopes: nil, deviceFeatures: nil, channels: [:], connected: false),
            isDemo: true
        )
        defer { probe.invalidate() }
        XCTAssertNil(RemoteAudioController.existingController(for: probe))
        try await awaitCondition("dead audio controller pruned and deallocated") { weakController == nil }
    }

    func testRemoteFormattersByteCountMatchesReferenceAcrossBoundaries() {
        let units = ["B", "KB", "MB", "GB", "TB"]
        func reference(_ bytes: Int64) -> String {
            guard bytes >= 0 else { return "0 B" }
            var value = Double(bytes)
            var index = 0
            while value >= 1024, index < units.count - 1 {
                value /= 1024
                index += 1
            }
            if index == 0 { return "\(bytes) B" }
            let formatted = value >= 10 ? String(format: "%.0f", value) : String(format: "%.1f", value)
            return "\(formatted) \(units[index])"
        }

        let cases: [Int64] = [
            -50, -1, 0, 1, 512, 1_023, 1_024, 1_025, 1_536, 9_900,
            10_188, 10_189, 10_239, 10_240, 10_241, 102_400,
            1_048_575, 1_048_576, 1_572_864, 10_433_331, 10_485_760,
            1_073_741_824, 10_737_418_240, 1_099_511_627_776, Int64.max,
        ]
        for bytes in cases {
            XCTAssertEqual(RemoteFormatters.byteCount(bytes), reference(bytes), "Mismatch for \(bytes)")
        }
    }

    func testRemoteFilePresentationGlyphMatchesNSStringPathExtension() throws {
        let names = [
            "photo.JPG", "clip.m4v", "song.OPUS", "pkg.deb", "App.SWIFT",
            "Info.PLIST", "notes.txt", "archive.tar.gz", "a.m", "header.H",
            ".swift", ".gitignore", "trailing.", "noext", "café.png", "file.unknownext",
        ]
        for name in names {
            let entry = try DeviceFileEntry(name: name, isDirectory: false, size: 10)
            let ext = (name as NSString).pathExtension.lowercased()
            let expected: RCIconGlyph
            switch ext {
            case "jpg", "jpeg", "png", "heic", "heif", "gif", "webp", "bmp", "tiff", "svg": expected = .fileImage
            case "mov", "mp4", "m4v", "mkv", "avi", "webm": expected = .fileVideo
            case "m4a", "mp3", "wav", "aac", "flac", "ogg", "opus", "caf": expected = .fileAudio
            case "zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "deb", "ipa", "dmg": expected = .fileArchive
            case "swift", "m", "mm", "h", "c", "cpp", "ts", "tsx", "js", "jsx", "py", "go", "sh", "json", "plist", "xml", "yaml", "yml": expected = .fileCode
            case "txt", "md", "log", "csv", "conf", "cfg", "ini", "rtf", "pdf": expected = .fileText
            default: expected = .file
            }
            XCTAssertEqual(RemoteFilePresentation.glyph(for: entry), expected, "Glyph mismatch for \(name)")
        }
        let dir = try DeviceFileEntry(name: "folder.swift", isDirectory: true, size: 0)
        XCTAssertEqual(RemoteFilePresentation.glyph(for: dir), .folder)
    }

    func testRemoteFilesASCIINaturalSortStrictWeakOrderAndSearchParity() throws {
        let samples = ["file1.txt", "file2.txt", "file10.txt", "file01.txt", "File2.txt", "IMG_9.HEIC", "IMG_10.HEIC", "a_b", "a-b", "alpha", "Alpha", "100", "20"]
        // Verify irreflexivity, antisymmetry, and transitivity across all triples.
        for a in samples {
            XCTAssertEqual(RemoteFilesModel.compareASCIINatural(a, a), .orderedSame, a)
            for b in samples {
                let ab = RemoteFilesModel.compareASCIINatural(a, b)
                let ba = RemoteFilesModel.compareASCIINatural(b, a)
                XCTAssertEqual(ab.rawValue, -ba.rawValue, "Antisymmetry failed for \(a) vs \(b)")
                if ab == .orderedAscending {
                    for c in samples where RemoteFilesModel.compareASCIINatural(b, c) == .orderedAscending {
                        XCTAssertEqual(RemoteFilesModel.compareASCIINatural(a, c), .orderedAscending, "Transitivity failed for \(a) < \(b) < \(c)")
                    }
                }
            }
        }
        XCTAssertEqual(RemoteFilesModel.compareASCIINatural("file2.txt", "file10.txt"), .orderedAscending)
        XCTAssertEqual(RemoteFilesModel.compareASCIINatural("IMG_9.HEIC", "IMG_10.HEIC"), .orderedAscending)
        XCTAssertTrue(RemoteFilesModel.containsASCIICaseInsensitive("Report-2026_12.PDF", lowerNeedle: Array("report-2026".utf8)))
        XCTAssertFalse(RemoteFilesModel.containsASCIICaseInsensitive("Report-2026_12.PDF", lowerNeedle: Array("2027".utf8)))
    }

    func testRemotePhotoGridCellLazyAccessibilityAndViewerSkipsReloadOnTransferTick() async throws {
        let demo = DemoRemotePhotosService(itemCount: 4)
        let page = try await demo.listMedia(filter: .all, query: "", cursor: 0, limit: 4, refresh: false)
        let asset = try XCTUnwrap(page.items.first)
        let cache = RemotePhotoThumbnailCache()
        let thumbData = try await demo.thumbnailData(id: asset.id)
        let thumbImage = try XCTUnwrap(RemotePhotoThumbnailCache.downsample(data: thumbData, maxPixelSize: 200))
        cache.store(thumbImage, id: asset.id, generation: 0, maxPixelSize: 200)

        let cell = RemotePhotoGridCell(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        var actionsInvocations = 0
        cell.accessibilityActionsProvider = {
            actionsInvocations += 1
            return [UIAccessibilityCustomAction(name: "Save") { _ in true }]
        }
        cell.configure(asset: asset, generation: 0, pixelSize: 200, cache: cache, service: demo)
        XCTAssertEqual(actionsInvocations, 0, "Configuring a grid cell must not eagerly construct VoiceOver custom actions")
        XCTAssertEqual(cell.accessibilityCustomActions?.count, 1)
        XCTAssertEqual(actionsInvocations, 1)
        XCTAssertTrue(cell.accessibilityLabel?.contains(asset.name) == true)

        // Viewer must not reloadData when activeTransfer updates during a download.
        let context = RemoteFeatureContext(
            isLocal: true, scopes: nil, deviceFeatures: ["media.library"],
            channels: ["control": .open], connected: true
        )
        let services = RemoteDeviceServices(
            http: nil, realtime: RctlRealtimeSession { _ in },
            deviceName: "Test iPad", featureContext: context, isDemo: true
        )
        defer { services.invalidate() }
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("rctl-photo-viewer-reg-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let slowService = SlowProgressPhotosService(items: page.items)
        let model = RemotePhotosModel(services: services, service: slowService, fileStore: RemoteTransferFileStore(root: tempRoot))
        model.start()
        try await awaitCondition("photos loaded") { model.phase == .loaded && model.items.count == 4 }

        let viewer = RemotePhotoViewerViewController(model: model, initialIndex: 0)
        let window = makeSceneWindow()
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = viewer
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        window.layoutIfNeeded()
        let reloadsBeforeTransfer = viewer.pagerReloadCountForTesting
        XCTAssertEqual(reloadsBeforeTransfer, 1)

        model.downloadForExport(asset, onReady: { _ in }, onFailure: { _ in })
        try await awaitCondition("transfer active") { model.activeTransfer != nil }
        try await Task.sleep(seconds: 0.08)
        XCTAssertEqual(viewer.pagerReloadCountForTesting, reloadsBeforeTransfer, "Transfer progress ticks must not reload the photo viewer pager")
        model.cancelActiveTransfer()
    }

    func testRemotePointerProtocolFastParserAndEncoderEdgeCases() {
        let owner = String(repeating: "ab", count: 16)
        // Verify number formatting edge cases match wire contract exactly.
        XCTAssertEqual(RemotePointerRequest.number(-0.0004, limit: 2048), "0")
        XCTAssertEqual(RemotePointerRequest.number(1.005, limit: 2048), "1.005")
        XCTAssertEqual(RemotePointerRequest.number(-1.5, limit: 2048), "-1.5")
        XCTAssertEqual(RemotePointerRequest.number(0, limit: 2048), "0")
        let move = RemotePointerRequest.move(owner: owner, sequence: 7, dx: -0.05, dy: 12.3456, wheel: 0.5)
        XCTAssertEqual(
            String(decoding: move.encoded(id: 11), as: UTF8.self),
            "{\"id\":11,\"action\":\"move\",\"owner\":\"\(owner)\",\"sequence\":7,\"dx\":-0.05,\"dy\":12.346,\"wheel\":0.5}"
        )

        // Verify fast parser and JSONSerialization fallback agree on edge cases.
        let edgeCases: [(String, RemotePointerReply?)] = [
            ("{\"id\":1,\"ok\":true,\"pointer_version\":1,\"active\":false,\"lease_ms\":1500,\"sequence\":0}", .success(id: 1, active: false, sequence: 0)),
            (" { \"id\" : 9 , \"error\" : \"pointer_busy\" } ", .failure(id: 9, code: "pointer_busy")),
            ("{\"id\":2,\"error\":\"bad\\u0020code\"}", .failure(id: 2, code: "bad code")),
            ("{\"id\":3,\"error\":\"\(String(repeating: "x", count: 80))\"}", .failure(id: 3, code: String(repeating: "x", count: 64))),
            ("{\"id\":4,\"ok\":true,\"pointer_version\":1,\"active\":true,\"lease_ms\":1500,\"sequence\":5,\"extra\":\"ok\"}", .success(id: 4, active: true, sequence: 5)),
            ("{\"id\":4,\"ok\":true,\"pointer_version\":1,\"active\":true,\"lease_ms\":1500,\"sequence\":5} trailing", nil),
            ("{\"id\":01,\"error\":\"x\"}", nil),
            ("{\"id\":4,\"ok\":true,\"pointer_version\":1,\"active\":true,\"lease_ms\":1500,\"sequence\":-1}", .failure(id: 4, code: "invalid_pointer_response")),
            ("{\"id\":4,\"ok\":true,\"pointer_version\":1,\"active\":true,\"lease_ms\":1500,\"sequence\":1.5}", .failure(id: 4, code: "invalid_pointer_response")),
            ("{\"id\":4,\"ok\":null,\"pointer_version\":1,\"active\":true,\"lease_ms\":1500,\"sequence\":0}", .failure(id: 4, code: "invalid_pointer_response")),
        ]
        for (raw, expected) in edgeCases {
            XCTAssertEqual(RemotePointerReply.parse(Data(raw.utf8)), expected, "Failed for: \(raw)")
        }
    }

    func testRemotePointerClientNextTickDelayUsesKeepaliveWhenIdle() {
        let transport = RegPointerTransport()
        let client = RemotePointerClient(transport: transport, makeOwner: { String(repeating: "aa", count: 16) })
        XCTAssertNil(client.nextTickDelay(now: 0))

        client.start(now: 0)
        // Connecting: pending acquire request has 1.4s timeout.
        let connectingDelay = client.nextTickDelay(now: 0)
        XCTAssertNotNil(connectingDelay)

        client.receive(Data("{\"id\":1,\"ok\":true,\"pointer_version\":1,\"active\":true,\"lease_ms\":1500,\"sequence\":0}".utf8), now: 0)
        // Active and idle: sleeps until keepalive (~0.3s) instead of waking at 16 ms.
        let idleDelay = client.nextTickDelay(now: 0) ?? 0
        XCTAssertEqual(idleDelay, RemotePointerClient.keepaliveInterval, accuracy: 0.005)

        // Pending motion switches immediately back to 16 ms coalescing tick.
        client.move(dx: 2, dy: -1, now: 0.01)
        XCTAssertEqual(client.nextTickDelay(now: 0.01), RemotePointerClient.tickInterval)

        // After flushing motion, drops back to remaining keepalive window.
        client.tick(now: 0.026)
        let afterFlush = client.nextTickDelay(now: 0.026) ?? 0
        XCTAssertGreaterThan(afterFlush, 0.25)

        client.stop(now: 0.05)
        XCTAssertNil(client.nextTickDelay(now: 0.05))
    }

    func testRemoteInputControllerIdleTrackpadAndMacroPlaybackBoundedUpdates() async throws {
        let context = RemoteFeatureContext(
            isLocal: true, scopes: nil, deviceFeatures: ["screen.webrtc"],
            channels: ["control": .open, "pointer": .open, "pointer-motion": .open],
            connected: true
        )
        weak var weakController: RemoteInputController?
        do {
            let services = RemoteDeviceServices(
                http: nil, realtime: RctlRealtimeSession { _ in },
                deviceName: "Input iPad", featureContext: context, isDemo: true
            )
            defer { services.invalidate() }
            let suite = "rctl.tests.input.reg.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }

            let controller = RemoteInputController(services: services, model: nil, demoControl: { true }, store: RemoteMacroStore(defaults: defaults))
            weakController = controller

            controller.setTrackpad(true)
            try await awaitCondition("demo trackpad activates") {
                if case let .trackpad(status) = controller.activity { return status.mode == .active }
                return false
            }
            // Active & idle trackpad must NOT run at 62.5 Hz fast cadence.
            XCTAssertTrue(controller.isTickTimerRunningForTesting)
            XCTAssertFalse(controller.isTickTimerFastForTesting, "Idle trackpad should sleep at keepalive cadence instead of 16 ms")

            // Moving raises timer to fast 16 ms cadence, then drops back to idle after flush.
            controller.indirectMove(dx: 4, dy: 2)
            XCTAssertTrue(controller.isTickTimerFastForTesting)
            try await awaitCondition("trackpad returns to idle cadence after motion flushes") {
                !controller.isTickTimerFastForTesting
            }
            controller.setTrackpad(false)
            XCTAssertFalse(controller.isTickTimerRunningForTesting)

            // Macro with 40 rapid events over 0.2s must NOT fire onChange 40 times.
            var events: [RemoteMacroEvent] = []
            for i in 0..<40 {
                events.append(RemoteMacroEvent(time: Double(i) * 0.005, input: .touch(phase: i == 0 ? 0 : (i == 39 ? 2 : 1), finger: 0, x: 0.5, y: 0.5)))
            }
            let macro = RemoteMacro(name: "Rapid", events: events)
            var changeCount = 0
            controller.onChange = { changeCount += 1 }
            controller.play(macro)
            try await awaitCondition("macro finishes") { !controller.isPlaying }
            XCTAssertLessThan(changeCount, 12, "Macro playback should throttle UI activity updates to clockTimer + state transitions, got \(changeCount)")
        }
        try await awaitCondition("input controller deallocates cleanly") { weakController == nil }
    }

    func testRemoteToolsGrid1HzDiagnosticsTicksDoNotTriggerLayoutPasses() throws {
        let lanContext = RemoteFeatureContext(
            isLocal: true, scopes: nil,
            deviceFeatures: ["screen.webrtc", "camera.live", "audio.playback", "files.streaming", "media.library", "terminal.pty"],
            channels: ["control": .open, "pointer": .open, "pointer-motion": .open, "audio": .open],
            connected: true
        )
        let addr = try LocalDeviceAddress("192.168.1.42:8080")
        let path = RemoteAccessPathPresentation(.lan(addr))
        let entries = RemoteToolEntryPresentation.all(in: lanContext)
        var initialDiag = RctlRealtimeDiagnostics()
        initialDiag.framesPerSecond = 60
        initialDiag.bitsPerSecond = 4_000_000
        initialDiag.roundTripMilliseconds = 12
        initialDiag.route = .direct

        let initial = RemoteToolsPresentation(
            diagnostics: RemoteDiagnosticsPresentation(initialDiag, locale: us),
            actionsEnabled: true,
            tools: entries,
            link: RemoteLinkHealth(level: .good, route: .lan, latency: "12 ms", summary: "Connected · Local network", reason: nil)
        )

        let host = ListsTraitHost(category: .large)
        defer { host.tearDown() }
        let vc = RemoteToolsViewController(deviceName: "Studio iPad", path: path, tools: initial)
        vc.view.frame = CGRect(x: 0, y: 0, width: 393, height: 700)
        host.host(vc.view)
        vc.view.setNeedsLayout()
        vc.view.layoutIfNeeded()

        let baselineLayouts = vc.contentLayoutPassCountForTesting
        for i in 1...60 {
            var d = initialDiag
            d.framesPerSecond = 58.0 + Double(i % 10) * 0.2
            d.bitsPerSecond = 4_000_000 + Double(i * 10_000)
            d.roundTripMilliseconds = 10.0 + Double(i % 9)
            vc.update(RemoteToolsPresentation(
                diagnostics: RemoteDiagnosticsPresentation(d, locale: us),
                actionsEnabled: true,
                tools: entries,
                link: RemoteLinkHealth(level: .good, route: .lan, latency: "\(10 + (i % 9)) ms", summary: "Connected · Local network", reason: nil)
            ))
            vc.view.layoutIfNeeded()
        }
        XCTAssertEqual(vc.contentLayoutPassCountForTesting, baselineLayouts, "1 Hz diagnostics/latency ticks must not trigger full Tools sheet layout passes at standard text sizes")
    }

    func testScreenshotPreviewControllerDeallocatesAfterDismissalWithoutRetryCycle() async throws {
        weak var weakPreview: CapturedImagePreviewViewController?
        weak var weakShareFiles: TemporaryShareFiles?
        do {
            let context = RemoteFeatureContext(
                isLocal: true, scopes: nil, deviceFeatures: ["screen.webrtc"],
                channels: ["control": .open], connected: true
            )
            let services = RemoteDeviceServices(
                http: nil, realtime: RctlRealtimeSession { _ in },
                deviceName: "Screenshot iPad", featureContext: context, isDemo: true
            )
            defer { services.invalidate() }
            let host = UIViewController()
            let window = makeSceneWindow()
            window.rootViewController = host
            window.isHidden = false
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }
            window.layoutIfNeeded()

            let shareFiles = TemporaryShareFiles(
                root: FileManager.default.temporaryDirectory.appendingPathComponent("rctl-screenshot-leak-\(UUID().uuidString)", isDirectory: true)
            )
            weakShareFiles = shareFiles
            let preview = CapturedImagePreviewViewController(
                initialState: .loading(title: "Screenshot", message: "Capturing…"),
                photoSaver: DemoRemotePhotoLibrarySaver(),
                shareFiles: shareFiles
            )
            weakPreview = preview
            var activeTask: Task<Void, Never>?
            let runCapture: @MainActor () -> Void = { [weak preview] in
                guard let preview else { return }
                activeTask?.cancel()
                preview.update(state: .loading(title: "Screenshot", message: "Retrying…"))
                activeTask = Task { @MainActor [weak preview] in
                    preview?.update(state: .failed(title: "Screenshot", message: "Done"))
                }
            }
            preview.onRetry = runCapture
            preview.onDismissCleanup = {
                activeTask?.cancel()
                activeTask = nil
                shareFiles.removeAll()
            }
            _ = preview.view
            runCapture()
            try await Task.sleep(seconds: 0.02)
            preview.finishDismissal()
            XCTAssertNil(preview.onRetry, "finishDismissal must break retry closure references")
        }
        try await awaitCondition("screenshot preview and shareFiles deallocate") {
            weakPreview == nil && weakShareFiles == nil
        }
    }

    func testRemoteSystemModelBoundsPackageMetaCacheAndFormatParity() async throws {
        // Verify DevicePackage.isUserPackage case-insensitive role matching without allocation.
        XCTAssertFalse(DevicePackage(id: "a", name: "A", role: "cydia").isUserPackage)
        XCTAssertFalse(DevicePackage(id: "b", name: "B", role: "DEVELOPER").isUserPackage)
        XCTAssertFalse(DevicePackage(id: "c", name: "C", role: "Hacker").isUserPackage)
        XCTAssertTrue(DevicePackage(id: "d", name: "D", role: "enduser").isUserPackage)
        XCTAssertTrue(DevicePackage(id: "e", name: "E", role: "").isUserPackage)

        // Verify formatBytes exact parity with String(format: "%.1f MB").
        for bytes: Int64 in [0, 512, 1024, 524_288, 1_048_576, 1_572_864, 12_345_678, 104_857_600] {
            let expected: String
            if bytes <= 0 { expected = "" }
            else if bytes < 1024 { expected = "\(bytes) B" }
            else if bytes < 1_048_576 { expected = "\(Int((Double(bytes) / 1024.0).rounded())) KB" }
            else { expected = String(format: "%.1f MB", locale: Locale(identifier: "en_US_POSIX"), Double(bytes) / 1_048_576.0) }
            XCTAssertEqual(RemoteSystemPresentation.formatBytes(bytes), expected, "Mismatch for \(bytes)")
        }

        // Verify packageMetaCache is bounded at maxPackageMetaCacheEntries.
        let context = RemoteFeatureContext(
            isLocal: true, scopes: nil, deviceFeatures: ["destructive.confirmation"],
            channels: ["control": .open], connected: true
        )
        let services = RemoteDeviceServices(
            http: nil, realtime: RctlRealtimeSession { _ in },
            deviceName: "Sys iPad", featureContext: context, isDemo: true
        )
        defer { services.invalidate() }
        let model = RemoteSystemModel(services: services, service: RegSystemService())
        let total = RemoteSystemModel.maxPackageMetaCacheEntries + 25
        for i in 0..<total {
            _ = await model.loadPackageMeta(id: "com.example.pkg.\(i)")
        }
        XCTAssertLessThanOrEqual(
            model.packageMetaCache.count,
            RemoteSystemModel.maxPackageMetaCacheEntries,
            "packageMetaCache must remain bounded"
        )
    }
}

private final class RegSystemService: RemoteSystemServicing, @unchecked Sendable {
    func packages() async throws -> [DevicePackage] { [] }
    func packageMeta(id: String) async throws -> DevicePackageMeta {
        DevicePackageMeta(description: "Meta for \(id)")
    }
    func packageFiles(id: String) async throws -> [String] { [] }
    func packageOwner(path: String) async throws -> String? { nil }
    func removePackage(id: String) async throws -> DevicePackageRemoveResult {
        DevicePackageRemoveResult(ok: true, output: "")
    }
    func tweaks() async throws -> [DeviceTweak] { [] }
    func toggleTweak(path: String, enabled: Bool) async throws -> DeviceTweakToggleResult {
        DeviceTweakToggleResult(ok: true, enabled: enabled)
    }
    func dylibs() async throws -> DeviceDylibList { DeviceDylibList(process: "SpringBoard", dylibs: []) }
    func respring() async throws {}
}

@MainActor
private final class RegPointerTransport: RemotePointerTransport {
    var reliableOpen = true
    var motionOpen = true
    func sendReliable(_ data: Data) -> Bool { true }
    func sendMotion(_ data: Data) -> Bool { true }
}

private final class SlowProgressPhotosService: RemotePhotosService, @unchecked Sendable {
    private let items: [DeviceMediaAsset]
    init(items: [DeviceMediaAsset]) { self.items = items }
    func listMedia(filter: DeviceMediaFilter, query: String, cursor: Int, limit: Int, refresh: Bool) async throws -> DeviceMediaPage {
        try DeviceMediaPage(items: items, total: items.count, next: nil)
    }
    func thumbnailData(id: String) async throws -> Data { Data() }
    func previewData(id: String) async throws -> Data { Data() }
    func downloadOriginal(asset: DeviceMediaAsset, motionResource: Bool, to destination: URL, maxBytes: Int, progress: (@Sendable (Int64, Int64?) -> Void)?) async throws -> Int64 {
        for step in 1...5 {
            progress?(Int64(step * 1024), 10_240)
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        while true { try await Task.sleep(nanoseconds: 50_000_000) }
    }
    func deleteAsset(id: String) async throws {}
}
