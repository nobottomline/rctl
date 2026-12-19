import Combine
import CoreGraphics
import Foundation
import QuartzCore
import RctlClient
import RctlRealtime
import RctlTerminal
import UIKit
import XCTest
@testable import Rctl

/// Reproducible micro- and macro-benchmarks across the iOS app's hot paths.
/// Uses an `@inline(never)` sink to prevent dead-code elimination and prints
/// structured `BENCH|...` lines with median, p99, and ops/sec.
@MainActor
final class AppPerformanceBenchmarks: XCTestCase {
    private static var sinkAccumulator: UInt64 = 0

    @inline(never)
    private static func consume(_ value: UInt64) {
        sinkAccumulator &+= value
    }

    private struct BenchResult {
        let name: String
        let medianUs: Double
        let p99Us: Double
        let opsPerSec: Double
        let sink: UInt64
    }

    private func measureBench(
        _ name: String,
        warmup: Int = 3,
        trials: Int = 21,
        opsPerTrial: Int = 1,
        body: () -> UInt64
    ) -> BenchResult {
        var totalSink: UInt64 = 0
        for _ in 0..<warmup {
            totalSink &+= body()
        }
        Self.consume(totalSink)

        var samplesUs: [Double] = []
        samplesUs.reserveCapacity(trials)
        for _ in 0..<trials {
            let start = CACurrentMediaTime()
            let sink = body()
            let elapsedUs = (CACurrentMediaTime() - start) * 1_000_000.0
            Self.consume(sink)
            totalSink &+= sink
            samplesUs.append(elapsedUs)
        }
        samplesUs.sort()
        let medianUs = samplesUs[samplesUs.count / 2]
        let p99Index = min(samplesUs.count - 1, Int(Double(samplesUs.count - 1) * 0.99 + 0.999999))
        let p99Us = samplesUs[p99Index]
        let opsPerSec = medianUs > 0 ? (Double(opsPerTrial) / (medianUs / 1_000_000.0)) : 0
        let result = BenchResult(name: name, medianUs: medianUs, p99Us: p99Us, opsPerSec: opsPerSec, sink: totalSink)
        print(String(
            format: "BENCH|%@|median_us=%.1f|p99_us=%.1f|ops_per_sec=%.1f|sink=%llu",
            result.name, result.medianUs, result.p99Us, result.opsPerSec, result.sink
        ))
        return result
    }

    // MARK: - Fixtures

    private static let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)
    private static let utc = TimeZone(identifier: "UTC")!
    private static let kolkata = TimeZone(identifier: "Asia/Kolkata")!
    private static let usLocale = Locale(identifier: "en_US")

    private static func makeAuditFixture(count: Int = 2_000) -> (
        entries: [RelayAdminAuditEntry],
        sessions: [RelayAdminBrowserSession],
        controllers: [RelayAdminController]
    ) {
        let userAgents = [
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36 Edg/131.0.0.0",
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.2 Safari/605.1.15",
            "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36 OPR/116.0.0.0",
        ]
        let hints = [
            #""Brave";v="131", "Chromium";v="131", "Not_A Brand";v="24""#,
            #""Microsoft Edge";v="131", "Chromium";v="131", "Not_A Brand";v="24""#,
            nil,
            #""Opera";v="116", "Chromium";v="131", "Not_A Brand";v="24""#,
        ]

        var sessions: [RelayAdminBrowserSession] = []
        for idx in 0..<6 {
            var session = RelayAdminBrowserSession(id: "sess_live_\(idx)")
            session.userAgent = userAgents[idx % userAgents.count]
            session.clientHints = hints[idx % hints.count]
            session.ip = "198.51.100.\(10 + idx)"
            sessions.append(session)
        }

        var controllers: [RelayAdminController] = []
        for idx in 0..<8 {
            var controller = RelayAdminController(id: "ctl_live_\(idx)", name: "Controller \(idx)", status: .active)
            controller.platform = idx % 2 == 0 ? "ios" : "web"
            controllers.append(controller)
        }

        let events = [
            "admin_device_approved",
            "webrtc_signal_open",
            "controller_access_refreshed",
            "device_connected",
            "device_disconnected",
            "controller_renamed",
            "admin_device_local_access_changed",
            "history_retention_applied",
        ]

        let nowSec = Int64(fixedNow.timeIntervalSince1970)
        var entries: [RelayAdminAuditEntry] = []
        entries.reserveCapacity(count)
        for i in 0..<count {
            let event = events[i % events.count]
            var entry = RelayAdminAuditEntry(id: Int64(count - i), event: event)
            entry.timestamp = nowSec - Int64(i * 120)
            entry.ip = "198.51.100.\(i % 250)"
            entry.method = i % 3 == 0 ? "POST" : "GET"
            entry.path = "/api/admin/devices/dev-studio-\(i % 64)"
            switch i % 4 {
            case 0:
                entry.actorKind = .admin
                let sessIdx = i % 10
                entry.actorID = sessIdx < 6 ? "sess_live_\(sessIdx)" : "sess_gone_\(sessIdx)"
                entry.actorUserAgent = userAgents[i % userAgents.count]
                entry.actorHints = hints[i % hints.count]
            case 1:
                entry.actorKind = .controller
                let ctlIdx = i % 10
                entry.actorID = ctlIdx < 8 ? "ctl_live_\(ctlIdx)" : "ctl_deleted_\(ctlIdx)"
                entry.actorLabel = "Phone \(ctlIdx)"
            case 2:
                entry.actorKind = .guest
                entry.actorID = "gst_\(i % 5)"
                entry.actorLabel = "Neighbor \(i % 5)"
            default:
                entry.actorKind = .system
            }
            switch event {
            case "history_retention_applied":
                entry.detail = #"{"controllers":2,"enrollments":5,"retention_seconds":2592000}"#
            case "controller_renamed":
                entry.detail = "{\"controller_id\":\"ctl_target_\(i % 50)\",\"controller_name\":\"Phone \(i % 10)\",\"session_id\":\"sess_live_0\"}"
            case "webrtc_signal_open":
                entry.detail = "{\"device_id\":\"dev-studio-\(i % 64)\",\"media\":\"screen\"}"
            default:
                entry.detail = "{\"device_id\":\"dev-studio-\(i % 64)\",\"status\":\"approved\"}"
            }
            entries.append(entry)
        }
        return (entries, sessions, controllers)
    }

    // MARK: - Benchmarks

    func testBenchmarkQRCodeRenderer() throws {
        let payload = Data(#"{"v":1,"origin":"https://relay.example.net","pairing_id":"pair_0123456789abcdef","secret":"0123456789abcdef0123456789abcdef","expires_at":1800003600,"protocol_major":1,"relay_id":"relay_0123456789abcdef0123456789"}"#.utf8)
        let first = try XCTUnwrap(QRCodeRenderer.image(for: payload, side: 240, scale: 2))
        XCTAssertGreaterThan(first.size.width, 0)

        _ = measureBench("qr_code_render", warmup: 2, trials: 15, opsPerTrial: 5) {
            var acc: UInt64 = 0
            for _ in 0..<5 {
                if let image = QRCodeRenderer.image(for: payload, side: 240, scale: 2), let cg = image.cgImage {
                    acc &+= UInt64(cg.width &+ cg.height)
                }
            }
            return acc
        }
    }

    func testBenchmarkRelayAdminFormat() {
        let samples: [(String, String?, Int?)] = [
            ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/131.0 Safari/537.36",
             #""Brave";v="131", "Chromium";v="131", "Not_A Brand";v="24""#, 0),
            ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/131.0 Safari/537.36",
             #""Microsoft Edge";v="131", "Chromium";v="131", "Not_A Brand";v="24""#, 0),
            ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Chrome/131.0 Safari/537.36",
             #""Opera";v="116", "Chromium";v="131", "Not_A Brand";v="24""#, 0),
            ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Chrome/131.0 Safari/537.36",
             #""Google Chrome";v="131", "Chromium";v="131", "Not_A Brand";v="24""#, 0),
            ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 Version/18.2 Safari/605.1.15",
             nil, 5),
        ]
        XCTAssertEqual(RelayAdminFormat.describeClient(userAgent: samples[0].0, hints: samples[0].1, touchPoints: samples[0].2), "Brave · Windows")

        _ = measureBench("relay_admin_format_describe_client", warmup: 3, trials: 21, opsPerTrial: 500) {
            var acc: UInt64 = 0
            for i in 0..<500 {
                let s = samples[i % samples.count]
                let out = RelayAdminFormat.describeClient(userAgent: s.0, hints: s.1, touchPoints: s.2)
                acc &+= UInt64(out.utf8.count)
            }
            return acc
        }

        let byteValues: [Int64] = [512, 1_536, 98_304, 240 * 1_048_576, 3_500_000_000, 2_200_000_000_000]
        XCTAssertEqual(RelayAdminFormat.bytes(1_536), "1.5 KB")
        _ = measureBench("relay_admin_format_bytes", warmup: 3, trials: 21, opsPerTrial: 1_000) {
            var acc: UInt64 = 0
            for i in 0..<1_000 {
                let out = RelayAdminFormat.bytes(byteValues[i % byteValues.count])
                acc &+= UInt64(out.utf8.count)
            }
            return acc
        }

        let baseTs: Int64 = 1_797_560_520
        _ = measureBench("relay_admin_format_absolute", warmup: 3, trials: 21, opsPerTrial: 500) {
            var acc: UInt64 = 0
            for i in 0..<500 {
                let out = RelayAdminFormat.absolute(baseTs + Int64(i * 60), locale: Self.usLocale, timeZone: Self.utc)
                acc &+= UInt64(out.utf8.count)
            }
            return acc
        }
    }

    func testBenchmarkRelayAdminUpdatesHourMenu() {
        let options = RelayAdminUpdatesViewState.hourMenuOptions(selectedHourUTC: 3, now: Self.fixedNow, locale: Self.usLocale, timeZone: Self.kolkata)
        XCTAssertEqual(options.count, 24)

        _ = measureBench("relay_admin_updates_hour_menu", warmup: 2, trials: 15, opsPerTrial: 10) {
            var acc: UInt64 = 0
            for h in 0..<10 {
                let opts = RelayAdminUpdatesViewState.hourMenuOptions(selectedHourUTC: h, now: Self.fixedNow, locale: Self.usLocale, timeZone: Self.kolkata)
                acc &+= UInt64(opts.count) &+ UInt64(opts[h].localSubtitle.utf8.count)
            }
            return acc
        }
    }

    func testBenchmarkRelayAdminActivity2000() {
        let fixture = Self.makeAuditFixture(count: 2_000)

        _ = measureBench("relay_admin_activity_summary_2000", warmup: 2, trials: 15, opsPerTrial: 2_000) {
            var acc: UInt64 = 0
            for entry in fixture.entries {
                acc &+= UInt64(RelayAdminActivityFormat.summary(for: entry).utf8.count)
            }
            return acc
        }

        _ = measureBench("relay_admin_activity_concerns_controller_2000", warmup: 2, trials: 15, opsPerTrial: 2_000) {
            var acc: UInt64 = 0
            for entry in fixture.entries {
                if RelayAdminActivityFormat.concernsController(entry, controllerID: "ctl_target_7") {
                    acc &+= 1
                }
            }
            return acc
        }

        let unfiltered = RelayAdminActivityViewState(
            entries: fixture.entries,
            hasMore: true,
            isLoadingMore: false,
            filter: RelayAdminActivityFilter(),
            sessions: fixture.sessions,
            controllers: fixture.controllers,
            now: Self.fixedNow,
            locale: Self.usLocale,
            timeZone: Self.utc
        )
        XCTAssertEqual(unfiltered.rows.count, 2_000)

        _ = measureBench("relay_admin_activity_view_state_2000_all", warmup: 2, trials: 15, opsPerTrial: 2_000) {
            let state = RelayAdminActivityViewState(
                entries: fixture.entries,
                hasMore: true,
                isLoadingMore: false,
                filter: RelayAdminActivityFilter(),
                sessions: fixture.sessions,
                controllers: fixture.controllers,
                now: Self.fixedNow,
                locale: Self.usLocale,
                timeZone: Self.utc
            )
            return UInt64(state.rows.count &+ state.adminActorOptions.count &+ state.controllerActorOptions.count)
        }

        let searchFilter = RelayAdminActivityFilter(query: "dev-studio-42")
        _ = measureBench("relay_admin_activity_view_state_2000_search", warmup: 2, trials: 15, opsPerTrial: 2_000) {
            let state = RelayAdminActivityViewState(
                entries: fixture.entries,
                hasMore: true,
                isLoadingMore: false,
                filter: searchFilter,
                sessions: fixture.sessions,
                controllers: fixture.controllers,
                now: Self.fixedNow,
                locale: Self.usLocale,
                timeZone: Self.utc
            )
            return UInt64(state.rows.count &+ state.eventOptions.count)
        }
    }

    func testBenchmarkRelayAdminDevicesAndDevicesViewState() throws {
        let codeSamples = [
            "verification_failed",
            "protocol_major_mismatch",
            "host_updates_not_managed",
            "Could not reach update server.",
            "Device is offline",
            "a1_b2_c3",
            "BadCode",
            "",
        ]
        XCTAssertTrue(RelayAdminDeviceDisplay.isCode("verification_failed"))
        XCTAssertFalse(RelayAdminDeviceDisplay.isCode("Could not reach update server."))

        _ = measureBench("relay_admin_device_is_code", warmup: 3, trials: 21, opsPerTrial: 2_000) {
            var acc: UInt64 = 0
            for i in 0..<2_000 {
                if RelayAdminDeviceDisplay.isCode(codeSamples[i % codeSamples.count]) {
                    acc &+= 1
                }
            }
            return acc
        }

        var status = RelayAdminStatus(version: "1.5.0")
        status.updateConfigured = true
        status.updateTargetVersion = "0.5.0"
        let nowSec = Int64(Self.fixedNow.timeIntervalSince1970)
        var adminDevices: [RelayAdminDevice] = []
        adminDevices.reserveCapacity(200)
        for i in 0..<200 {
            let devStatus: RelayAdminDeviceStatus = i % 10 == 0 ? .pending : (i % 15 == 0 ? .revoked : .approved)
            var dev = RelayAdminDevice(id: "dev-\(String(format: "%03d", i))", name: "iPad \(i)", status: devStatus)
            dev.online = i % 3 != 0
            dev.compatible = i % 20 != 0
            dev.packageVersion = "0.4.\(i % 9)"
            dev.lastSeenAt = nowSec - Int64(i * 600)
            dev.createdAt = nowSec - Int64(i * 3_600)
            if devStatus == .revoked { dev.revokedAt = nowSec - 86_400 }
            adminDevices.append(dev)
        }

        _ = measureBench("relay_admin_devices_state_200", warmup: 2, trials: 21, opsPerTrial: 200) {
            let state = RelayAdminDevicesState(devices: adminDevices, status: status, now: Self.fixedNow, locale: Self.usLocale, timeZone: Self.utc)
            return UInt64(state.groups.reduce(0) { $0 + $1.rows.count } &+ state.banners.count)
        }

        // DevicesViewState with 64 saved local + 64 nearby + 64 relay devices
        var localDevices: [LocalDeviceProfile] = []
        var reachability: [UUID: LocalDeviceReachability] = [:]
        var nearby: [DevicesSnapshot.NearbyDevice] = []
        var relayDevices: [DevicesSnapshot.RelayDevice] = []
        for i in 0..<64 {
            let addr = try LocalDeviceAddress("192.168.1.\(10 + i):8080")
            let profile = LocalDeviceProfile(id: UUID(), name: "Local iPad \(i)", address: addr)
            localDevices.append(profile)
            reachability[profile.id] = i % 2 == 0 ? .reachable(daemonVersion: "0.4.2") : .unreachable
            let service = try LocalServiceIdentity(name: "Nearby iPad \(i)", type: "_rctl._tcp", domain: "local.")
            let nearbyAddr = i < 32 ? addr : try LocalDeviceAddress("192.168.2.\(10 + i):8080")
            nearby.append(DevicesSnapshot.NearbyDevice(id: service, endpointAddress: nearbyAddr, isPresent: true))
            relayDevices.append(DevicesSnapshot.RelayDevice(id: "rdev-\(i)", name: "Relay iPad \(i)", online: i % 2 == 0, daemonVersion: "0.4.2", protocolMajor: 1, protocolMinor: 2))
        }
        let controller = PairedController(id: "ctl_1", name: "Phone", platform: "ios", scopes: [.screenView, .deviceControl])
        let profile = ControllerProfile(origin: "https://relay.example", relayID: "relay_1", controller: controller)
        let snapshot = DevicesSnapshot(
            localDevices: localDevices,
            reachability: reachability,
            discoveryEnabled: true,
            discoveryState: .searching,
            discoverySearchSettled: true,
            nearby: nearby,
            relay: DevicesSnapshot.Relay(selected: profile, saved: [profile], devices: relayDevices)
        )

        _ = measureBench("devices_view_state_64x64", warmup: 3, trials: 21, opsPerTrial: 192) {
            let viewState = DevicesViewState(snapshot)
            return UInt64(viewState.local.rows.count &+ viewState.nearby.rows.count &+ viewState.summary.online)
        }
    }

    func testBenchmarkDesignSystemUIHotPaths() {
        let host = ListsTraitHost(category: .large)
        defer { host.tearDown() }

        // 1. RCCollectionList 2,000 items unchanged & stable-ID update
        struct BenchRow: Identifiable, Hashable, Sendable {
            let id: Int
            var title: String
            var detail: String
        }

        let list = RCCollectionList<BenchRow> { row in
            RCListRow.Content(title: row.title, detail: row.detail, glyph: .activity, tileTone: .neutral, trailing: .chevron)
        }
        list.haptic = nil
        list.frame = CGRect(x: 0, y: 0, width: 402, height: 600)
        host.host(list)
        func makeBenchRows() -> [BenchRow] {
            let detailBytes = Array("2m ago · Safari · macOS".utf8)
            return (0..<2_000).map {
                BenchRow(
                    id: $0,
                    title: "Event \($0)",
                    detail: String(decoding: detailBytes, as: UTF8.self)
                )
            }
        }
        var rows = makeBenchRows()
        let unchangedA = makeBenchRows()
        let unchangedB = makeBenchRows()
        list.apply(items: rows, animated: false)
        list.collectionView.layoutIfNeeded()

        var toggleUnchanged = false
        _ = measureBench("collection_list_apply_2000_unchanged", warmup: 2, trials: 15, opsPerTrial: 2_000) {
            toggleUnchanged.toggle()
            list.apply(items: toggleUnchanged ? unchangedA : unchangedB, animated: false)
            return UInt64(list.items.count)
        }

        var flip = false
        _ = measureBench("collection_list_apply_2000_stable_ids", warmup: 2, trials: 15, opsPerTrial: 2_000) {
            flip.toggle()
            rows[0].title = flip ? "Event 0 A" : "Event 0 B"
            list.apply(items: rows, animated: false)
            return UInt64(list.items.count &+ rows[0].title.utf8.count)
        }

        // 2. RCListRow layout + configure across 200 rows
        let traits = UITraitCollection(traitsFrom: [
            UITraitCollection(preferredContentSizeCategory: .large),
            UITraitCollection(layoutDirection: .leftToRight),
        ])
        let badgeSize = CGSize(width: 68, height: 22)
        let contents: [RCListRow.Content] = (0..<20).map { idx in
            RCListRow.Content(
                title: "Studio iPad \(idx)",
                detail: "192.168.1.\(20 + idx):8080",
                detailAccessory: "rctld 0.4.2",
                detailIsMonospaced: idx % 2 == 0,
                glyph: .tabletSmartphone,
                trailing: .badgeAndChevron(text: idx % 2 == 0 ? "Online" : "Offline", tone: idx % 2 == 0 ? .success : .neutral, busy: false)
            )
        }
        let reusableRow = host.host(RCListRow(content: contents[0]))
        reusableRow.frame = CGRect(x: 0, y: 0, width: 362, height: 64)

        _ = measureBench("list_row_layout_and_configure_200", warmup: 2, trials: 15, opsPerTrial: 200) {
            var acc: UInt64 = 0
            for i in 0..<200 {
                let content = contents[i % contents.count]
                let layout = RCListRow.layout(for: content, width: 362, traits: traits, badgeSize: badgeSize)
                reusableRow.configure(content, animated: false)
                acc &+= UInt64(layout.size.height.bitPattern)
            }
            return acc
        }

        // 3. RCIconView creation + layout at rest (bitmap mode)
        let glyphs: [RCIconGlyph] = [.plus, .chevronRight, .settings, .refreshCw, .qrCode, .x, .circleAlert, .activity]
        _ = measureBench("icon_view_create_and_layout_200", warmup: 2, trials: 15, opsPerTrial: 200) {
            var acc: UInt64 = 0
            for i in 0..<200 {
                let icon = RCIconView(glyphs[i % glyphs.count], pointSize: 20, strokeWidth: 2)
                icon.frame = CGRect(x: 0, y: 0, width: 36, height: 36)
                icon.layoutIfNeeded()
                acc &+= icon.isShowingBitmap ? 1 : 0
            }
            return acc
        }
    }

    func testBenchmarkRemoteControlHotPaths() {
        // 1. RemoteTouchTracker 5-finger 60Hz multitouch burst
        let normalizer: RemoteTouchTracker<Int>.Normalizer = { point, clamped in
            let content = CGRect(x: 0, y: 0, width: 400, height: 800)
            if !clamped, !content.contains(point) { return nil }
            return CGPoint(x: min(max(point.x / 400, 0), 1), y: min(max(point.y / 800, 0), 1))
        }

        _ = measureBench("remote_touch_tracker_burst", warmup: 3, trials: 21, opsPerTrial: 1_200) {
            var tracker = RemoteTouchTracker<Int>()
            var acc: UInt64 = 0
            var time: TimeInterval = 0
            for cycle in 0..<20 {
                let baseKey = cycle * 10
                for finger in 0..<5 {
                    if let ev = tracker.begin(baseKey + finger, at: CGPoint(x: 50 + finger * 30, y: 100), timestamp: time, normalize: normalizer) {
                        acc &+= UInt64(ev.finger)
                    }
                }
                for step in 1...10 {
                    time += 1.0 / 60.0
                    for finger in 0..<5 {
                        if let ev = tracker.move(baseKey + finger, to: CGPoint(x: 50 + finger * 30 + step, y: 100 + step * 2), timestamp: time, normalize: normalizer) {
                            acc &+= UInt64(ev.finger) &+ UInt64(ev.x.bitPattern)
                        }
                    }
                }
                for finger in 0..<5 {
                    if let ev = tracker.end(baseKey + finger, at: CGPoint(x: 80 + finger * 30, y: 140), normalize: normalizer) {
                        acc &+= UInt64(ev.finger)
                    }
                }
                time += 0.02
            }
            return acc
        }

        // 2. RemoteDiagnosticsPresentation formatting
        var diagnostics = RctlRealtimeDiagnostics()
        diagnostics.framesPerSecond = 59.84
        diagnostics.bitsPerSecond = 4_812_345
        diagnostics.packetLossPercent = 0.25
        diagnostics.roundTripMilliseconds = 18.4
        diagnostics.route = .direct

        _ = measureBench("remote_diagnostics_presentation_1000", warmup: 3, trials: 21, opsPerTrial: 1_000) {
            var acc: UInt64 = 0
            for i in 0..<1_000 {
                diagnostics.framesPerSecond = 58.0 + Double(i % 20) * 0.1
                let formatted = RemoteDiagnosticsPresentation(diagnostics, locale: Self.usLocale)
                acc &+= UInt64(formatted.framesPerSecond.value.utf8.count &+ formatted.bitrate.value.utf8.count)
            }
            return acc
        }

        // 3. RemoteSessionModel redundant & 1Hz diagnostics objectWillChange churn
        let model = RemoteSessionModel(appModel: makeIsolatedControllerAppModel(), deviceID: "bench-device")
        model.handle(.connection(.connected))
        model.handle(.channel(label: "control", state: .open))
        model.handle(.videoHealth(.flowing))
        var willChangeCount: UInt64 = 0
        let cancellable = model.objectWillChange.sink { _ in
            willChangeCount &+= 1
        }
        defer { cancellable.cancel(); model.disconnect() }

        _ = measureBench("remote_session_diagnostics_and_redundant_events_500", warmup: 2, trials: 15, opsPerTrial: 500) {
            let before = willChangeCount
            for i in 0..<500 {
                var diag = RctlRealtimeDiagnostics()
                diag.framesPerSecond = 59.0 + Double(i % 10) * 0.1
                diag.bitsPerSecond = 4_000_000 + Double(i * 100)
                diag.route = .direct
                model.handle(.diagnostics(diag))
                model.handle(.videoHealth(.flowing))
                model.handle(.channel(label: "control", state: .open))
            }
            return willChangeCount &- before
        }
        print("BENCH_METRIC|remote_session_will_change_total=\(willChangeCount)")
    }

    // MARK: - Remote-Control Parity Benchmarks

    func testBenchmarkParityTerminalViewRedraw() throws {
        let engine = try TerminalEngine(size: TerminalGridSize(columns: 80, rows: 24))
        let metrics = TerminalFontMetrics(pointSize: 13, scale: 2)
        let view = TerminalView(metrics: metrics)
        view.frame = CGRect(x: 0, y: 0, width: 660, height: 420)

        let lines = [
            "\u{1b}[32mdrwxr-xr-x\u{1b}[0m  12 mobile staff    384 Dec 18 22:40 \u{1b}[1;34mDocuments\u{1b}[0m\r\n",
            "-rw-r--r--   1 mobile staff  14288 Dec 18 22:39 \u{1b}[36mRemoteSessionViewController.swift\u{1b}[0m\r\n",
            "\u{1b}[33mWARN\u{1b}[0m  [22:40:12.041] decoder queue depth=2 bitrate=4820kbps rtt=18.2ms\r\n",
            "0x00001040: 48 65 6c 6c 6f 20 57 6f 72 6c 64 21 20 54 65 73  |Hello World! Tes|\r\n",
        ]
        var screenPayload = Data()
        for i in 0..<24 { screenPayload.append(contentsOf: lines[i % lines.count].utf8) }
        engine.feed(screenPayload)
        let fullFrameA = try XCTUnwrap(engine.frame())
        engine.feed("\u{1b}[H")
        for i in 0..<24 { screenPayload.append(contentsOf: lines[(i + 1) % lines.count].utf8) }
        engine.feed(screenPayload)
        let fullFrameB = try XCTUnwrap(engine.frame())
        view.apply(fullFrameA)

        var flip = false
        _ = measureBench("terminal_view_apply_full_80x24", warmup: 2, trials: 21, opsPerTrial: 1) {
            flip.toggle()
            let frame = flip ? fullFrameA : fullFrameB
            view.apply(frame)
            return UInt64(frame.rows.count)
        }

        // Single dirty row updates
        var dirtyFrames: [TerminalFrame] = []
        dirtyFrames.reserveCapacity(10)
        for i in 0..<10 {
            engine.feed("\u{1b}[12;1H\u{1b}[2KBuild step \(i): \u{1b}[32mcompiling\u{1b}[0m \u{1b}[36mFile\(i).swift\u{1b}[0m [=====>   ]")
            if let f = engine.frame() { dirtyFrames.append(f) }
        }
        XCTAssertFalse(dirtyFrames.isEmpty)

        _ = measureBench("terminal_view_apply_dirty_1row_x20", warmup: 2, trials: 21, opsPerTrial: 20) {
            var acc: UInt64 = 0
            for i in 0..<20 {
                let f = dirtyFrames[i % dirtyFrames.count]
                view.apply(f)
                acc &+= UInt64(f.rows.count)
            }
            return acc
        }

        // Draw entire 80x24 viewport into an offscreen bitmap context
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: view.bounds.size, format: format)
        _ = measureBench("terminal_view_draw_80x24", warmup: 2, trials: 15, opsPerTrial: 1) {
            let img = renderer.image { _ in
                view.draw(view.bounds)
            }
            return UInt64(img.cgImage?.width ?? 0)
        }
    }

    func testBenchmarkParityPhotosGrid() async throws {
        let demo = DemoRemotePhotosService(itemCount: 24)
        let largeJPEG = try await demo.previewData(id: "demo-media-001")
        let thumbJPEG = try await demo.thumbnailData(id: "demo-media-001")

        _ = measureBench("photos_downsample_1200_to_240", warmup: 2, trials: 15, opsPerTrial: 1) {
            let img = RemotePhotoThumbnailCache.downsample(data: largeJPEG, maxPixelSize: 240)
            return UInt64(img?.cgImage?.width ?? 0)
        }

        let cache = RemotePhotoThumbnailCache()
        let page = try await demo.listMedia(filter: .all, query: "", cursor: 0, limit: 24, refresh: false)
        let assets = page.items
        XCTAssertEqual(assets.count, 24)
        let pixelSize = 240
        // Pre-populate cache for all 24 assets
        for asset in assets {
            let done = expectation(description: "cache \(asset.id)")
            _ = cache.load(id: asset.id, generation: 0, maxPixelSize: pixelSize, fetch: { thumbJPEG }) { _ in
                done.fulfill()
            }
            await fulfillment(of: [done], timeout: 2)
        }

        _ = measureBench("photos_cache_hit_1000", warmup: 3, trials: 21, opsPerTrial: 1_000) {
            var acc: UInt64 = 0
            for i in 0..<1_000 {
                let asset = assets[i % assets.count]
                if let img = cache.cachedImage(id: asset.id, generation: 0, maxPixelSize: pixelSize) {
                    acc &+= UInt64(img.cgImage?.width ?? 0)
                }
            }
            return acc
        }

        // Scroll cell configure benchmark (500 cell reconfigurations with cached thumbnails + layout)
        let host = ListsTraitHost(category: .large)
        defer { host.tearDown() }
        let cell = RemotePhotoGridCell(frame: CGRect(x: 0, y: 0, width: 120, height: 120))
        host.host(cell)

        _ = measureBench("photos_grid_cell_configure_scroll_500", warmup: 2, trials: 15, opsPerTrial: 500) {
            var acc: UInt64 = 0
            for i in 0..<500 {
                let asset = assets[i % assets.count]
                cell.configure(asset: asset, generation: 0, pixelSize: pixelSize, cache: cache, service: demo)
                cell.layoutIfNeeded()
                acc &+= UInt64(cell.assetID?.utf8.count ?? 0)
            }
            return acc
        }
    }

    func testBenchmarkParityFiles10k() async throws {
        // Construct a realistic 10,000-entry directory (500 folders + 9,500 files)
        let exts = ["HEIC", "JPG", "MOV", "pdf", "swift", "json", "zip", "log", "mp3", "txt"]
        var entries: [DeviceFileEntry] = []
        entries.reserveCapacity(10_000)
        for i in 0..<500 {
            entries.append(try DeviceFileEntry(
                name: "Folder_\(999 - i)_\(i % 13)",
                isDirectory: true,
                size: 0
            ))
        }
        for i in 0..<9_500 {
            let ext = exts[i % exts.count]
            let prefix = i % 5 == 0 ? "IMG" : (i % 3 == 0 ? "report-2026" : "Archive")
            entries.append(try DeviceFileEntry(
                name: "\(prefix)_\(9_500 - i).\(ext)",
                isDirectory: false,
                size: Int64((i * 4_097) % 85_000_000) + 512
            ))
        }
        let listing = try DeviceDirectoryListing(path: "/var/mobile/Documents", entries: entries)
        let benchService = StaticFilesService(listing: listing)
        let services = RemoteDeviceServices(
            http: nil,
            realtime: RctlRealtimeSession { _ in },
            deviceName: "Bench iPad",
            featureContext: RemoteFeatureContext(
                isLocal: true, scopes: nil, deviceFeatures: ["files.streaming"],
                channels: ["control": .open], connected: true
            ),
            isDemo: true
        )
        defer { services.invalidate() }
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("rctl-files-bench-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let model = RemoteFilesModel(
            services: services,
            service: benchService,
            fileStore: RemoteTransferFileStore(root: tempRoot),
            initialPath: "/var/mobile/Documents"
        )
        model.start()
        let deadline = Date().addingTimeInterval(5)
        while model.phase != .loaded && Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(model.visibleItems.count, 10_000)

        // 1. Sort switch across 10k entries
        _ = measureBench("files_10k_sort_name_asc_desc_size", warmup: 1, trials: 7, opsPerTrial: 3) {
            model.setSortOrder(.nameDescending)
            let a = model.visibleItems.count
            model.setSortOrder(.sizeDescending)
            let b = model.visibleItems.count
            model.setSortOrder(.nameAscending)
            let c = model.visibleItems.count
            return UInt64(a &+ b &+ c)
        }

        // 2. Search keystrokes on 10k entries
        _ = measureBench("files_10k_search_keystrokes_x4", warmup: 1, trials: 9, opsPerTrial: 4) {
            model.setSearchQuery("rep")
            let a = model.visibleItems.count
            model.setSearchQuery("report-2026_12")
            let b = model.visibleItems.count
            model.setSearchQuery("IMG_500")
            let c = model.visibleItems.count
            model.setSearchQuery("")
            let d = model.visibleItems.count
            return UInt64(a &+ b &+ c &+ d)
        }

        // 3. RCCollectionList 10k diffing (initial + unchanged + filtered -> full)
        let host = ListsTraitHost(category: .large)
        defer { host.tearDown() }
        let list = RCCollectionList<RemoteFileRowItem> { item in
            RCListRow.Content(
                title: item.name,
                detail: item.isDirectory ? "Folder" : RemoteFormatters.byteCount(item.size),
                glyph: RemoteFilePresentation.glyph(for: item.entry),
                tileTone: item.isDirectory ? .accent : .neutral,
                trailing: item.isDirectory ? .chevron : .none
            )
        }
        list.haptic = nil
        list.frame = CGRect(x: 0, y: 0, width: 402, height: 600)
        host.host(list)

        let full10k = model.visibleItems
        let filteredItems = full10k.filter { $0.name.hasPrefix("IMG_50") }
        list.apply(items: full10k, animated: false)
        list.collectionView.layoutIfNeeded()

        _ = measureBench("files_10k_collection_list_unchanged", warmup: 2, trials: 11, opsPerTrial: 10_000) {
            list.apply(items: full10k, animated: false)
            return UInt64(list.items.count)
        }

        _ = measureBench("files_10k_collection_list_filter_toggle", warmup: 1, trials: 7, opsPerTrial: 2) {
            list.apply(items: filteredItems, animated: false)
            let a = list.items.count
            list.apply(items: full10k, animated: false)
            let b = list.items.count
            return UInt64(a &+ b)
        }

        // 4. Shared formatters & file glyph mapping
        let byteSamples: [Int64] = [0, 512, 1_536, 98_304, 14_200_000, 3_500_000_000]
        _ = measureBench("files_format_byte_count_2000", warmup: 3, trials: 21, opsPerTrial: 2_000) {
            var acc: UInt64 = 0
            for i in 0..<2_000 {
                acc &+= UInt64(RemoteFormatters.byteCount(byteSamples[i % byteSamples.count]).utf8.count)
            }
            return acc
        }

        let sampleEntries = Array(entries.prefix(50))
        _ = measureBench("files_presentation_glyph_2000", warmup: 3, trials: 21, opsPerTrial: 2_000) {
            var acc: UInt64 = 0
            for i in 0..<2_000 {
                let g = RemoteFilePresentation.glyph(for: sampleEntries[i % sampleEntries.count])
                acc &+= UInt64(g.hashValue & 0xFFFF)
            }
            return acc
        }
    }

    func testBenchmarkParityTrackpadPointerAndMacros() {
        let owner = String(repeating: "ab", count: 16)

        // 1. Pointer request encoding (60 Hz hot path)
        _ = measureBench("pointer_request_encode_1000", warmup: 3, trials: 21, opsPerTrial: 1_000) {
            var acc: UInt64 = 0
            for i in 0..<1_000 {
                let req: RemotePointerRequest
                if i % 10 == 0 {
                    let dx = Double(i % 25) * 0.25
                    let dy = -Double(i % 17) * 0.5
                    req = .state(owner: owner, sequence: UInt32(i), buttons: i & 3, dx: dx, dy: dy, wheel: 0)
                } else {
                    let dx = Double(i % 30) * 0.333
                    let dy = -Double(i % 20) * 0.25
                    let wheel: Double = i % 5 == 0 ? 1.5 : 0
                    req = .move(owner: owner, sequence: UInt32(i), dx: dx, dy: dy, wheel: wheel)
                }
                let data = req.encoded(id: UInt32(i))
                acc &+= UInt64(data.count)
            }
            return acc
        }

        // 2. Pointer reply parsing
        let okReply = Data("{\"id\":42,\"ok\":true,\"pointer_version\":1,\"active\":true,\"lease_ms\":1500,\"sequence\":123}".utf8)
        let errReply = Data("{\"id\":43,\"error\":\"pointer_busy\"}".utf8)
        _ = measureBench("pointer_reply_parse_1000", warmup: 3, trials: 21, opsPerTrial: 1_000) {
            var acc: UInt64 = 0
            for i in 0..<1_000 {
                if let parsed = RemotePointerReply.parse(i % 10 == 0 ? errReply : okReply) {
                    if case let .success(id, _, seq) = parsed { acc &+= UInt64(id) &+ UInt64(seq) }
                    else if case let .failure(id, _) = parsed { acc &+= UInt64(id) }
                }
            }
            return acc
        }

        // 3. Trackpad gesture engine (single-finger moves + 2-finger scroll moves)
        _ = measureBench("trackpad_gestures_motion_1000", warmup: 3, trials: 21, opsPerTrial: 1_000) {
            var gestures = RemoteTrackpadGestures()
            var acc: UInt64 = 0
            var t = 0.0
            _ = gestures.began(1, at: CGPoint(x: 100, y: 100), time: t)
            for i in 1...500 {
                t += 1.0 / 120.0
                for action in gestures.moved(1, to: CGPoint(x: 100 + CGFloat(i % 60), y: 100 + CGFloat(i % 40)), time: t) {
                    if case let .move(dx, dy) = action { acc &+= UInt64(dx.bitPattern ^ dy.bitPattern) }
                }
            }
            _ = gestures.ended(1, at: CGPoint(x: 100, y: 100), time: t + 0.01)
            t += 0.05
            _ = gestures.began(2, at: CGPoint(x: 100, y: 300), time: t)
            _ = gestures.began(3, at: CGPoint(x: 160, y: 300), time: t + 0.005)
            for i in 1...250 {
                t += 1.0 / 120.0
                let y = 300 - CGFloat(i % 80)
                for action in gestures.moved(2, to: CGPoint(x: 100, y: y), time: t) {
                    if case let .scroll(w) = action { acc &+= UInt64(w.bitPattern) }
                }
                for action in gestures.moved(3, to: CGPoint(x: 160, y: y), time: t) {
                    if case let .scroll(w) = action { acc &+= UInt64(w.bitPattern) }
                }
            }
            _ = gestures.ended(2, at: CGPoint(x: 100, y: 220), time: t + 0.01)
            _ = gestures.ended(3, at: CGPoint(x: 160, y: 220), time: t + 0.01)
            return acc
        }

        // 4. Pointer client coalescing at 120 Hz touch -> 60 Hz tick
        let transport = BenchPointerTransport()
        let client = RemotePointerClient(transport: transport, makeOwner: { owner })
        client.start(now: 0)
        client.receive(Data("{\"id\":1,\"ok\":true,\"pointer_version\":1,\"active\":true,\"lease_ms\":1500,\"sequence\":0}".utf8), now: 0)
        var simTime = 0.016
        _ = measureBench("pointer_client_coalesce_1000", warmup: 2, trials: 21, opsPerTrial: 1_000) {
            var acc: UInt64 = 0
            for i in 0..<500 {
                client.move(dx: 1.5, dy: -0.75, now: simTime)
                simTime += 0.008
                client.move(dx: 1.25, dy: -0.5, now: simTime)
                simTime += 0.008
                client.tick(now: simTime)
                if i % 15 == 0, let lastID = transport.lastReliableID {
                    client.receive(Data("{\"id\":\(lastID),\"ok\":true,\"pointer_version\":1,\"active\":true,\"lease_ms\":1500,\"sequence\":0}".utf8), now: simTime)
                    transport.lastReliableID = nil
                }
            }
            acc &+= UInt64(transport.motionBytes)
            return acc
        }
        client.stop(now: simTime + 0.01)

        // 5. Macro timeline advance across 1,000 drag events
        var macroEvents: [RemoteMacroEvent] = []
        macroEvents.reserveCapacity(1_000)
        macroEvents.append(RemoteMacroEvent(time: 0, input: .touch(phase: 0, finger: 0, x: 0.1, y: 0.5)))
        for i in 1..<999 {
            macroEvents.append(RemoteMacroEvent(
                time: Double(i) * (1.0 / 60.0),
                input: .touch(phase: 1, finger: 0, x: 0.1 + 0.8 * Double(i) / 999.0, y: 0.5)
            ))
        }
        macroEvents.append(RemoteMacroEvent(time: 999.0 / 60.0, input: .touch(phase: 2, finger: 0, x: 0.9, y: 0.5)))

        _ = measureBench("macro_timeline_advance_1000", warmup: 3, trials: 21, opsPerTrial: 1_000) {
            var timeline = RemoteMacroTimeline(events: macroEvents, now: 10)
            var acc: UInt64 = 0
            for i in 0..<1_000 {
                let emitted = timeline.advance(now: 10 + Double(i) * (1.0 / 60.0))
                acc &+= UInt64(emitted.count)
            }
            return acc
        }

        // 6. Macro playback UI activity layer cost over 120 rapid events
        let host = ListsTraitHost(category: .large)
        defer { host.tearDown() }
        let inputLayer = RemoteStageInputLayer(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        host.host(inputLayer)
        _ = measureBench("macro_stage_activity_apply_120", warmup: 2, trials: 15, opsPerTrial: 120) {
            var acc: UInt64 = 0
            for i in 0..<120 {
                inputLayer.apply(activity: .playing(
                    name: "Scroll gesture",
                    elapsed: Double(i) * (1.0 / 60.0),
                    duration: 2.0,
                    paused: false,
                    loops: false
                ), animated: false)
                inputLayer.layoutIfNeeded()
                acc &+= UInt64(i)
            }
            return acc
        }
    }

    func testBenchmarkParityFeatureContextAndToolsGrid() throws {
        let lanContext = RemoteFeatureContext(
            isLocal: true,
            scopes: nil,
            deviceFeatures: ["screen.webrtc", "camera.live", "audio.playback", "audio.room_mic", "audio.virtual_mic", "files.streaming", "media.library", "terminal.pty", "destructive.confirmation"],
            channels: ["control": .open, "pointer": .open, "pointer-motion": .open, "audio": .open, "room-mic": .open, "mic-in": .open, "state": .open],
            connected: true
        )
        let relayContext = RemoteFeatureContext(
            isLocal: false,
            scopes: ["screen.view", "device.control", "camera", "microphone.talk"],
            deviceFeatures: ["screen.webrtc", "camera.live", "audio.virtual_mic"],
            channels: ["control": .open, "pointer": .open, "pointer-motion": .open, "mic-in": .open, "state": .open],
            connected: true
        )

        _ = measureBench("feature_context_all_tools_1000", warmup: 3, trials: 21, opsPerTrial: 1_000) {
            var acc: UInt64 = 0
            for i in 0..<1_000 {
                let ctx = i % 2 == 0 ? lanContext : relayContext
                let entries = RemoteToolEntryPresentation.all(in: ctx)
                for e in entries where e.availability.isAvailable { acc &+= 1 }
            }
            return acc
        }

        // Session Controls Tools grid layout + 60 x 1 Hz diagnostics refreshes
        let addr = try LocalDeviceAddress("192.168.1.42:8080")
        let path = RemoteAccessPathPresentation(.lan(addr))
        let toolEntries = RemoteToolEntryPresentation.all(in: lanContext)
        var initialDiag = RctlRealtimeDiagnostics()
        initialDiag.framesPerSecond = 60.0
        initialDiag.bitsPerSecond = 4_500_000
        initialDiag.packetLossPercent = 0
        initialDiag.roundTripMilliseconds = 12.4
        initialDiag.route = .direct
        let initialTools = RemoteToolsPresentation(
            diagnostics: RemoteDiagnosticsPresentation(initialDiag, locale: Self.usLocale),
            actionsEnabled: true,
            tools: toolEntries,
            link: RemoteLinkHealth(level: .good, route: .lan, latency: "12 ms", summary: "Connected · Local network", reason: nil)
        )

        let host = ListsTraitHost(category: .large)
        defer { host.tearDown() }

        _ = measureBench("tools_grid_initial_create_and_layout", warmup: 1, trials: 11, opsPerTrial: 1) {
            let vc = RemoteToolsViewController(deviceName: "Studio iPad", path: path, tools: initialTools)
            vc.view.frame = CGRect(x: 0, y: 0, width: 393, height: 700)
            host.host(vc.view)
            vc.view.setNeedsLayout()
            vc.view.layoutIfNeeded()
            let h = vc.preferredContentSize.height
            vc.view.removeFromSuperview()
            return UInt64(h.bitPattern)
        }

        let liveVC = RemoteToolsViewController(deviceName: "Studio iPad", path: path, tools: initialTools)
        liveVC.view.frame = CGRect(x: 0, y: 0, width: 393, height: 700)
        host.host(liveVC.view)
        liveVC.view.setNeedsLayout()
        liveVC.view.layoutIfNeeded()

        var ticks: [RemoteToolsPresentation] = []
        ticks.reserveCapacity(60)
        for i in 0..<60 {
            var d = RctlRealtimeDiagnostics()
            d.framesPerSecond = 58.0 + Double(i % 20) * 0.1
            d.bitsPerSecond = 4_000_000 + Double(i * 15_000)
            d.packetLossPercent = Double(i % 3) * 0.1
            d.roundTripMilliseconds = 10.0 + Double(i % 8)
            d.route = .direct
            ticks.append(RemoteToolsPresentation(
                diagnostics: RemoteDiagnosticsPresentation(d, locale: Self.usLocale),
                actionsEnabled: true,
                tools: toolEntries,
                link: RemoteLinkHealth(level: .good, route: .lan, latency: "\(10 + (i % 8)) ms", summary: "Connected · Local network", reason: nil)
            ))
        }

        _ = measureBench("tools_grid_1hz_diagnostics_refresh_60", warmup: 2, trials: 15, opsPerTrial: 60) {
            var acc: UInt64 = 0
            for tick in ticks {
                liveVC.update(tick)
                liveVC.view.layoutIfNeeded()
                acc &+= UInt64(liveVC.preferredContentSize.height.bitPattern)
            }
            return acc
        }
    }

    func testBenchmarkParitySystem1000() {
        let sections = ["Tweaks", "System", "Utilities", "Networking", "Development"]
        let roles = ["enduser", "cydia", "developer", "enduser", "enduser"]
        var packages: [DevicePackage] = []
        packages.reserveCapacity(1_000)
        for i in 0..<1_000 {
            packages.append(DevicePackage(
                id: "com.example.pkg\(1_000 - i)",
                name: "Package \(i % 7 == 0 ? "Alpha" : "Tool") \(1_000 - i)",
                version: "1.\(i % 9).\(i % 20)",
                section: sections[i % sections.count],
                author: "Developer \(i % 30)",
                description: "Sample system utility package number \(i) for remote administration.",
                size: Int64((i * 1024) % 5_000_000),
                role: roles[i % roles.count],
                installed: 1_700_000_000 + Int64(i * 3_600)
            ))
        }

        _ = measureBench("system_1000_filter_and_sort_packages", warmup: 2, trials: 15, opsPerTrial: 3) {
            let a = RemoteSystemPresentation.filterPackages(packages, query: "", filter: .user, sort: .name)
            let b = RemoteSystemPresentation.filterPackages(packages, query: "alpha", filter: .user, sort: .name)
            let c = RemoteSystemPresentation.filterPackages(packages, query: "utility", filter: .expert, sort: .size)
            return UInt64(a.count &+ b.count &+ c.count)
        }
    }
}

private final class StaticFilesService: RemoteFilesService, @unchecked Sendable {
    let listing: DeviceDirectoryListing
    init(listing: DeviceDirectoryListing) { self.listing = listing }
    func listDirectory(at path: String) async throws -> DeviceDirectoryListing { listing }
    func downloadFile(at path: String, to destination: URL, progress: (@Sendable (Int64, Int64?) -> Void)?) async throws -> Int64 { 0 }
    func uploadFile(from localFile: URL, to remotePath: String, progress: (@Sendable (Int64, Int64?) -> Void)?) async throws -> DeviceFileUploadResult {
        try DeviceFileUploadResult(ok: true, bytes: 0)
    }
    func deleteFile(at path: String) async throws {}
}

@MainActor
private final class BenchPointerTransport: RemotePointerTransport {
    var reliableOpen: Bool { true }
    var motionOpen: Bool { true }
    var motionBytes = 0
    var lastReliableID: Int?
    private var nextID = 0

    func sendReliable(_ data: Data) -> Bool {
        nextID += 1
        lastReliableID = nextID
        return true
    }

    func sendMotion(_ data: Data) -> Bool {
        motionBytes &+= data.count
        return true
    }
}
