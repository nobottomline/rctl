import Foundation
import RctlClient
import XCTest
@testable import Rctl

/// Display rules ported from the browser admin, plus the native fixes
/// (countdowns for future times, labels for events the web does not name).
final class RelayAdminFormatTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let utc = TimeZone(identifier: "UTC")!
    private let us = Locale(identifier: "en_US")

    private func ago(_ seconds: Int64) -> Int64 { Int64(now.timeIntervalSince1970) - seconds }

    func testRelativeTime() {
        XCTAssertEqual(RelayAdminFormat.relative(nil, now: now), "—")
        XCTAssertEqual(RelayAdminFormat.relative(ago(10), now: now), "just now")
        XCTAssertEqual(RelayAdminFormat.relative(ago(5 * 60), now: now), "5m ago")
        XCTAssertEqual(RelayAdminFormat.relative(ago(3 * 3_600), now: now), "3h ago")
        XCTAssertEqual(RelayAdminFormat.relative(ago(4 * 86_400), now: now), "4d ago")
        XCTAssertEqual(RelayAdminFormat.relative(ago(40 * 86_400), now: now, locale: us, timeZone: utc),
                       RelayAdminFormat.absolute(ago(40 * 86_400), locale: us, timeZone: utc))
        XCTAssertEqual(RelayAdminFormat.relative(ago(-10 * 60), now: now), "in 10m", "Future times count down instead of reading just now")
    }

    func testCountdown() {
        XCTAssertEqual(RelayAdminFormat.countdown(ago(1), now: now), "expired")
        XCTAssertEqual(RelayAdminFormat.countdown(ago(-4 * 60), now: now), "in 4m")
        XCTAssertEqual(RelayAdminFormat.countdown(ago(-20), now: now), "in 1m")
        XCTAssertEqual(RelayAdminFormat.countdown(ago(-5 * 3_600), now: now), "in 5h")
        XCTAssertEqual(RelayAdminFormat.countdown(ago(-3 * 86_400), now: now), "in 3d")
    }

    func testAbsoluteDateUsesTheLocale() {
        let date = Int64(1_797_560_520) // Dec 18, 02:22 UTC
        // ICU decides separators (some releases use a narrow space before AM), so check the parts.
        let american = RelayAdminFormat.absolute(date, locale: us, timeZone: utc)
        XCTAssertTrue(american.hasPrefix("Dec 18"), american)
        XCTAssertTrue(american.contains("2:22") && american.contains("AM"), american)
        let british = RelayAdminFormat.absolute(date, locale: Locale(identifier: "en_GB"), timeZone: utc)
        XCTAssertTrue(british.hasPrefix("18 Dec"), british)
        XCTAssertTrue(british.contains("02:22") && !british.contains("AM"), "24-hour locales stay 24-hour: \(british)")
        XCTAssertEqual(RelayAdminFormat.absolute(nil), "—")
    }

    func testDurationsAndSizes() {
        XCTAssertEqual(RelayAdminFormat.uptime(273_660), "3d 4h") // 3 days 4 hours 1 minute
        XCTAssertEqual(RelayAdminFormat.uptime(15_120), "4h 12m") // 4 hours 12 minutes
        XCTAssertEqual(RelayAdminFormat.uptime(12 * 60), "12m")
        XCTAssertEqual(RelayAdminFormat.uptime(40), "40s")
        XCTAssertEqual(RelayAdminFormat.durationWords(30 * 86_400), "30 days")
        XCTAssertEqual(RelayAdminFormat.durationWords(86_400), "1 day")
        XCTAssertEqual(RelayAdminFormat.durationWords(3_600), "1 hour")
        XCTAssertEqual(RelayAdminFormat.durationWords(300), "5 minutes")
        XCTAssertEqual(RelayAdminFormat.bytes(512), "512 B")
        XCTAssertEqual(RelayAdminFormat.bytes(1_536), "1.5 KB")
        XCTAssertEqual(RelayAdminFormat.bytes(240 * 1_048_576), "240 MB")
        XCTAssertEqual(RelayAdminFormat.bytes(nil), "—")
    }

    func testShortIdentifiers() {
        XCTAssertEqual(RelayAdminFormat.shortID("abcdefghijklmnopqrstuvwxyz"), "abcdefgh…wxyz")
        XCTAssertEqual(RelayAdminFormat.shortID("abcdefghijklmnopqrstuvwxyz", head: 8, tail: 0), "abcdefgh…")
        XCTAssertEqual(RelayAdminFormat.shortID("short"), "short")
    }

    func testClientDescriptions() {
        let mac = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.2 Safari/605.1.15"
        XCTAssertEqual(RelayAdminFormat.describeUserAgent(mac, touchPoints: 0), "Safari · macOS")
        XCTAssertEqual(RelayAdminFormat.describeUserAgent(mac, touchPoints: 5), "Safari · iPad", "iPadOS sends a Mac User-Agent")
        XCTAssertEqual(RelayAdminFormat.describeUserAgent("Mozilla/5.0 (Windows NT 10.0) AppleWebKit/537.36 Chrome/131.0 Safari/537.36 Edg/131.0"), "Edge · Windows")
        XCTAssertEqual(RelayAdminFormat.describeUserAgent("curl/8.4.0"), "curl")
        XCTAssertEqual(RelayAdminFormat.describeUserAgent(nil), "Unknown client")
        XCTAssertEqual(RelayAdminFormat.describeClient(
            userAgent: "Mozilla/5.0 (Windows NT 10.0) AppleWebKit/537.36 Chrome/131.0 Safari/537.36",
            hints: #""Brave";v="131", "Chromium";v="131", "Not_A Brand";v="24""#), "Brave · Windows")
        XCTAssertEqual(RelayAdminFormat.describeClient(userAgent: mac, hints: nil, touchPoints: 0), "Safari · macOS")
    }

    func testControllerDevice() {
        var controller = RelayAdminController(id: "ctl_a", name: "Phone", status: .active)
        controller.platform = "ios"
        XCTAssertEqual(RelayAdminFormat.controllerDevice(controller), "IOS · profile not reported yet")
        var client = RelayAdminControllerClient()
        client.modelName = "iPhone 15 Pro"
        client.systemName = "iOS"
        client.systemVersion = "18.2"
        client.idiom = "phone"
        controller.client = client
        XCTAssertEqual(RelayAdminFormat.controllerDevice(controller), "iPhone 15 Pro · iOS 18.2")
        XCTAssertFalse(RelayAdminFormat.isTablet(controller))
    }

    func testPhases() {
        XCTAssertEqual(RelayAdminFormat.hostUpdatePhase(.recoveryRequired), "Recovery required")
        XCTAssertEqual(RelayAdminFormat.hostUpdatePhase(.unavailable), "Status unavailable")
        XCTAssertEqual(RelayAdminFormat.hostUpdatePhase(.unrecognized("waiting_for_window")), "Waiting for window")
        XCTAssertEqual(RelayAdminFormat.deviceUpdatePhase("verifying_package"), "Verifying package")
    }

    func testEventLabelsAndTones() {
        XCTAssertEqual(RelayAdminActivityFormat.label(for: "admin_device_approved"), "Device approved")
        XCTAssertEqual(RelayAdminActivityFormat.tone(for: "admin_device_approved"), .positive)
        XCTAssertEqual(RelayAdminActivityFormat.label(for: "admin_device_local_access_changed"), "Local access changed")
        XCTAssertEqual(RelayAdminActivityFormat.label(for: "admin_device_respring_requested"), "Device respring requested")
        XCTAssertEqual(RelayAdminActivityFormat.tone(for: "admin_device_respring_requested"), .danger)
        XCTAssertEqual(RelayAdminActivityFormat.label(for: "admin_host_update_request"), "Relay update requested")
        XCTAssertEqual(RelayAdminActivityFormat.label(for: "guest_grant_created"), "Guest access created")
        XCTAssertEqual(RelayAdminActivityFormat.label(for: "relay_cache_warmed"), "Relay cache warmed", "Unknown events are humanized")
        XCTAssertEqual(RelayAdminActivityFormat.tone(for: "relay_cache_warmed"), .muted)
        for event in RelayAdminActivityFormat.knownEvents {
            XCTAssertFalse(RelayAdminActivityFormat.label(for: event).contains("_"), event)
        }
    }

    func testActors() {
        let session = { () -> RelayAdminBrowserSession in
            var session = RelayAdminBrowserSession(id: "sess_live")
            session.userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) Version/18.2 Safari/605.1.15"
            session.ip = "198.51.100.7"
            return session
        }()
        let context = RelayAdminActivityFormat.Context(sessions: [session], controllers: [RelayAdminController(id: "ctl_live", name: "Field phone", status: .active)])

        var admin = RelayAdminAuditEntry(id: 1, event: "admin_login_succeeded")
        admin.actorKind = .admin
        admin.actorID = "sess_live"
        XCTAssertEqual(RelayAdminActivityFormat.actor(for: admin, context: context),
                       RelayAdminActor(key: "sess_live", kind: .admin, label: "Safari · macOS", detail: "198.51.100.7", isLive: true))

        var oldAdmin = RelayAdminAuditEntry(id: 2, event: "admin_logout")
        oldAdmin.sessionID = "sess_gone"
        oldAdmin.ip = "203.0.113.4"
        XCTAssertEqual(RelayAdminActivityFormat.actor(for: oldAdmin, context: context)?.label, "Admin session")

        var deleted = RelayAdminAuditEntry(id: 3, event: "controller_paired")
        deleted.actorKind = .controller
        deleted.actorID = "ctl_abcdefghijkl"
        XCTAssertEqual(RelayAdminActivityFormat.actor(for: deleted, context: context)?.label, "Deleted controller ctl_abcd…")
        deleted.actorLabel = "Old phone"
        XCTAssertEqual(RelayAdminActivityFormat.actor(for: deleted, context: context)?.detail, "deleted")

        var guest = RelayAdminAuditEntry(id: 4, event: "guest_session_ended")
        guest.actorKind = .guest
        guest.actorLabel = "Neighbor"
        XCTAssertEqual(RelayAdminActivityFormat.actor(for: guest, context: context)?.label, "Guest Neighbor")
        // The relay labels a claiming guest "Guest" (guest_access.go).
        var claim = RelayAdminAuditEntry(id: 6, event: "guest_invitation_claimed")
        claim.actorKind = .guest
        claim.actorLabel = "Guest"
        XCTAssertEqual(RelayAdminActivityFormat.actor(for: claim, context: context)?.label, "Guest")
        claim.actorLabel = nil
        XCTAssertEqual(RelayAdminActivityFormat.actor(for: claim, context: context)?.label, "Guest")
        XCTAssertEqual(RelayAdminActivityFormat.label(for: "guest_session_ended"), "Guest session ended")

        var system = RelayAdminAuditEntry(id: 5, event: "history_retention_applied")
        system.actorKind = .system
        XCTAssertEqual(RelayAdminActivityFormat.actor(for: system, context: context)?.label, "Relay")
    }

    /// Before the sessions or controllers list loads, nobody reads as signed
    /// out or deleted.
    func testActorsAreNotCalledGoneBeforeTheirListLoads() {
        var admin = RelayAdminAuditEntry(id: 1, event: "admin_login")
        admin.actorKind = .admin
        admin.actorID = "sess_unknown"
        XCTAssertEqual(RelayAdminActivityFormat.actor(for: admin, context: .init())?.isLive, true)
        XCTAssertEqual(RelayAdminActivityFormat.actor(for: admin, context: .init(sessions: []))?.isLive, false)

        var controller = RelayAdminAuditEntry(id: 2, event: "controller_renamed")
        controller.actorKind = .controller
        controller.actorID = "ctl_abcdefghijkl"
        let unknown = RelayAdminActivityFormat.actor(for: controller, context: .init())
        XCTAssertEqual(unknown?.isLive, true)
        XCTAssertFalse(unknown?.label.hasPrefix("Deleted") ?? true)
        XCTAssertEqual(RelayAdminActivityFormat.actor(for: controller, context: .init(controllers: []))?.label, "Deleted controller ctl_abcd…")
    }

    /// Name limits count runes like the relay, and never split a character.
    func testNameLimitsCountRunesLikeTheRelay() {
        let thumbs = String(repeating: "👍🏽", count: 50)   // two scalars each
        XCTAssertTrue(RelayAdminChoices.exceedsNameLimit(thumbs))
        let clamped = RelayAdminChoices.clampedName(thumbs)
        XCTAssertEqual(clamped.unicodeScalars.count, 80)
        XCTAssertEqual(clamped.count, 40, "Whole characters only")
        let flags = String(repeating: "a", count: 79) + "🇩🇪"
        XCTAssertEqual(RelayAdminChoices.clampedName(flags), String(repeating: "a", count: 79), "A flag is not cut in half")
        XCTAssertEqual(RelayAdminChoices.clampedName("Hall iPad"), "Hall iPad")
    }

    func testDetailSummaries() {
        var retention = RelayAdminAuditEntry(id: 1, event: "history_retention_applied")
        // The relay's own field names (relay/internal/relay/retention.go).
        retention.detail = #"{"controllers":1,"enrollments":3,"retention_seconds":2592000}"#
        XCTAssertEqual(RelayAdminActivityFormat.summary(for: retention), "1 controller · 3 tokens")

        var rename = RelayAdminAuditEntry(id: 2, event: "controller_renamed")
        rename.detail = #"{"controller_id":"ctl_abcdefghijklmnopqrstuvwxyz","controller_name":"Phone","session_id":"sess_x"}"#
        XCTAssertEqual(RelayAdminActivityFormat.summary(for: rename), "ctl_abcdef…wxyz")

        XCTAssertTrue(RelayAdminActivityFormat.concernsController(rename, controllerID: "ctl_abcdefghijklmnopqrstuvwxyz"))
        XCTAssertFalse(RelayAdminActivityFormat.concernsController(rename, controllerID: "ctl_other"))
    }

    func testScopeCatalog() {
        XCTAssertEqual(RelayAdminScopeCatalog.everyday.count, 7)
        XCTAssertFalse(RelayAdminScopeCatalog.owner.contains(.relayAdmin), "No preset includes relay administration")
        XCTAssertEqual(RelayAdminScopeCatalog.label(for: .relayAdmin), "Administer relay")
        XCTAssertTrue(RelayAdminScopeCatalog.isElevated(.terminal))
    }
}
