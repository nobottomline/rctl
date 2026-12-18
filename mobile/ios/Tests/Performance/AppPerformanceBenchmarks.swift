import Combine
import CoreGraphics
import Foundation
import QuartzCore
import RctlClient
import RctlRealtime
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
}
