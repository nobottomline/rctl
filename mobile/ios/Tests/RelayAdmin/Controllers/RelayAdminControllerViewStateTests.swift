import RctlClient
import XCTest
@testable import Rctl

/// List rows, segments, menus, confirmations and the detail mapping of the
/// Controllers area, from synthetic relay records.
@MainActor
final class RelayAdminControllerViewStateTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let utc = TimeZone(identifier: "UTC")!
    private let locale = Locale(identifier: "en_US_POSIX")

    private func seconds(ago: TimeInterval) -> Int64 { Int64(now.timeIntervalSince1970 - ago) }

    private func controller(_ id: String = "ctl_a", name: String = "Kitchen iPhone", active: Bool = true,
                            scopes: [ControllerScope] = [.screenView, .deviceControl],
                            presence: RelayAdminPresence? = .online, idiom: String? = "phone") -> RelayAdminController {
        var controller = RelayAdminController(id: id, name: name, status: active ? .active : .revoked)
        controller.platform = "ios"
        controller.scopes = scopes
        controller.authorizationRevision = 4
        controller.createdAt = seconds(ago: 10 * 86_400)
        controller.lastSeenAt = seconds(ago: 300)
        controller.presence = active ? presence : nil
        controller.heartbeatAt = seconds(ago: 20)
        if !active { controller.revokedAt = seconds(ago: 2 * 86_400) }
        if let idiom {
            var client = RelayAdminControllerClient()
            client.idiom = idiom
            client.model = idiom == "pad" ? "iPad14,3" : "iPhone16,1"
            client.modelName = idiom == "pad" ? "iPad Pro 11-inch" : "iPhone 15 Pro"
            client.systemName = "iOS"
            client.systemVersion = "18.2"
            controller.client = client
        }
        return controller
    }

    // MARK: List

    func testRowsCarryDeviceMetaAndPresence() {
        var busy = controller("ctl_b", name: "Field iPad", presence: .offline, idiom: "pad")
        busy.openSessions = 2
        let state = RelayAdminControllersListState(controllers: [controller(), busy], currentControllerID: nil, now: now)
        XCTAssertEqual(state.summary, "2 authorized · 1 online")
        let first = state.authorized[0]
        XCTAssertEqual(first.detail, "iPhone 15 Pro · iOS 18.2")
        XCTAssertEqual(first.meta, "2 permissions · seen 5m ago")
        XCTAssertEqual(first.badge, RelayAdminControllerBadge(text: "Online", tone: .positive))
        XCTAssertFalse(first.isTablet)
        let second = state.authorized[1]
        XCTAssertTrue(second.isTablet, "The tablet glyph follows the reported idiom")
        XCTAssertEqual(second.meta, "2 permissions · seen 5m ago · 2 open sessions")
        XCTAssertEqual(second.badge.text, "Offline")
    }

    func testPresenceWithoutHeartbeatsIsUnknownNotOffline() {
        let unknown = RelayAdminControllerFormat.badge(controller(presence: .unknown))
        XCTAssertEqual(unknown.text, "Presence unknown")
        XCTAssertEqual(RelayAdminControllerFormat.badge(controller(presence: nil)).text, "Presence unknown")
        XCTAssertEqual(RelayAdminControllerFormat.badge(controller(presence: .unrecognized("away"))).text, "Presence unknown")
        XCTAssertEqual(RelayAdminControllerFormat.badge(controller(active: false)), RelayAdminControllerBadge(text: "Revoked", tone: .danger))
    }

    func testThisPhoneIsNamedInsteadOfOnline() {
        let phone = RelayAdminControllersListState(controllers: [controller()], currentControllerID: "ctl_a", now: now)
        XCTAssertEqual(phone.authorized[0].badge.text, "This iPhone")
        XCTAssertTrue(phone.authorized[0].isCurrent)
        let pad = RelayAdminControllersListState(controllers: [controller(idiom: "pad")], currentControllerID: "ctl_a", now: now)
        XCTAssertEqual(pad.authorized[0].badge.text, "This iPad")
    }

    func testRevokedRowsSayWhen() {
        let state = RelayAdminControllersListState(controllers: [controller(active: false, scopes: [.screenView])], currentControllerID: nil, now: now)
        XCTAssertTrue(state.authorized.isEmpty)
        XCTAssertEqual(state.revoked[0].meta, "1 permission · revoked 2d ago")
        XCTAssertEqual(state.summary, "0 authorized · 0 online")
    }

    func testUnreportedProfileFallsBackToThePlatform() {
        let bare = controller(idiom: nil)
        XCTAssertEqual(RelayAdminControllerFormat.deviceLine(bare), "iOS · profile not reported yet")
        var android = bare
        android.platform = "android"
        XCTAssertEqual(RelayAdminControllerFormat.deviceLine(android), "Android · profile not reported yet")
        var future = bare
        future.platform = "watchos"
        XCTAssertEqual(RelayAdminControllerFormat.deviceLine(future), "WATCHOS · profile not reported yet")
    }

    func testPermissionCountIncludesScopesThisBuildDoesNotKnow() {
        var newer = controller(scopes: [.screenView, .relayAdmin])
        newer.unrecognizedScopes = ["future.scope"]
        XCTAssertEqual(RelayAdminControllerFormat.permissionCount(newer), 3)
    }

    func testSegmentsStartOnRevokedOnlyWhenNothingIsAuthorized() {
        let mixed = RelayAdminControllersListState(controllers: [controller(), controller("ctl_r", active: false)], currentControllerID: nil, now: now)
        XCTAssertEqual(mixed.initialSegment, .authorized)
        XCTAssertEqual(mixed.segmentTitle(.authorized), "Authorized 1")
        XCTAssertEqual(mixed.segmentTitle(.revoked), "Revoked 1")
        let onlyHistory = RelayAdminControllersListState(controllers: [controller("ctl_r", active: false)], currentControllerID: nil, now: now)
        XCTAssertEqual(onlyHistory.initialSegment, .revoked)
        XCTAssertEqual(onlyHistory.emptyMessage(for: .authorized), "No authorized controllers. Revoked ones are kept under Revoked.")
        XCTAssertNil(onlyHistory.emptyMessage(for: .revoked))
        let empty = RelayAdminControllersListState(controllers: [], currentControllerID: nil, now: now)
        XCTAssertEqual(empty.initialSegment, .authorized)
        XCTAssertEqual(empty.emptyMessage(for: .revoked), "No revoked controllers.")
    }

    func testRevokedFootnoteMentionsRetentionOnlyWhenConfigured() {
        XCTAssertEqual(RelayAdminControllersListState.revokedFootnote(retentionSeconds: 30 * 86_400),
                       "Revoked controllers keep no access; they stay here for reference and are cleared automatically after 30 days. Activity history is never affected.")
        XCTAssertEqual(RelayAdminControllersListState.revokedFootnote(retentionSeconds: 0),
                       "Revoked controllers keep no access; they stay here for reference. Activity history is never affected.")
        XCTAssertEqual(RelayAdminControllersListState.revokedFootnote(retentionSeconds: nil),
                       RelayAdminControllersListState.revokedFootnote(retentionSeconds: 0))
    }

    // MARK: Actions

    func testMenusFollowTheRecordState() {
        XCTAssertEqual(RelayAdminControllerAction.menu(for: controller(), isCurrent: false), [.viewDetails, .rename, .revoke])
        XCTAssertEqual(RelayAdminControllerAction.menu(for: controller(active: false), isCurrent: false), [.viewDetails, .delete])
        XCTAssertEqual(RelayAdminControllerAction.detail(for: controller(), isCurrent: false), [.editPermissions, .rename, .revoke])
        XCTAssertEqual(RelayAdminControllerAction.detail(for: controller(active: false), isCurrent: false), [.delete])
    }

    func testThisPhoneNeverGetsTheAdminRevoke() {
        let menu = RelayAdminControllerAction.menu(for: controller(), isCurrent: true)
        XCTAssertEqual(menu, [.viewDetails, .rename, .disconnectThisPhone])
        XCTAssertFalse(RelayAdminControllerAction.detail(for: controller(), isCurrent: true).contains(.revoke))
        XCTAssertTrue(RelayAdminControllerAction.disconnectThisPhone.isDestructive)
        XCTAssertEqual(RelayAdminControllerAction.disconnectThisPhone.title, "Disconnect this phone")
    }

    func testPermissionEditsNeedARevision() {
        var old = controller()
        old.authorizationRevision = nil
        XCTAssertFalse(RelayAdminControllerAction.canEditPermissions(old))
        XCTAssertFalse(RelayAdminControllerAction.canEditPermissions(controller(active: false)))
        XCTAssertTrue(RelayAdminControllerAction.canEditPermissions(controller()))
        let state = RelayAdminControllerDetailState(controller: old, isCurrent: false, now: now)
        XCTAssertFalse(state.canEditPermissions)
        XCTAssertEqual(state.permissionsNote, "This relay cannot edit permissions safely. Update the relay first.")
    }

    // MARK: Copy

    func testConfirmationsNameTheTargetInFull() {
        let name = String(repeating: "Long name ", count: 7) + "end"
        let revoke = RelayAdminControllerCopy.revokeConfirmation(name: name)
        XCTAssertEqual(revoke.title, "Revoke controller access?")
        XCTAssertTrue(revoke.message.hasPrefix("“\(name)” will be signed out immediately"))
        XCTAssertEqual(revoke.actionTitle, "Revoke access")
        XCTAssertTrue(revoke.isDestructive)
        let delete = RelayAdminControllerCopy.deleteConfirmation(name: "Lost iPhone")
        XCTAssertEqual(delete.title, "Delete controller from history?")
        XCTAssertEqual(delete.message, "“Lost iPhone” is already revoked. Deleting removes its record and reported device profile from this list. Activity history keeps its events.")
        XCTAssertEqual(delete.actionTitle, "Delete")
        let clear = RelayAdminControllerCopy.clearHistoryConfirmation(count: 1)
        XCTAssertEqual(clear.message, "1 revoked controller will be removed from this list. Authorized controllers and the activity history are not affected.")
        XCTAssertEqual(RelayAdminControllerCopy.historyCleared(count: 3).title, "Removed 3 revoked controllers")
        XCTAssertEqual(RelayAdminControllerCopy.revoked(name: "Field iPad").title, "Field iPad access revoked")
        // The device's confirmation, as for guests; an older relay says nothing about it.
        let confirmed = RelayAdminControllerCopy.revoked(name: "Field iPad", result: .init(disconnectConfirmed: true))
        XCTAssertEqual(confirmed.title, "Field iPad access revoked")
        XCTAssertEqual(RelayAdminControllerCopy.revoked(name: "Field iPad", result: .init(disconnectConfirmed: nil)).title, "Field iPad access revoked")
        let unconfirmed = RelayAdminControllerCopy.revoked(name: "Field iPad", result: .init(disconnectConfirmed: false))
        XCTAssertEqual(unconfirmed.title, "Access blocked")
        XCTAssertEqual(unconfirmed.message, RelayAdminGuestCopy.disconnectUnconfirmed)
        XCTAssertTrue(unconfirmed.tone == .warning)
        let saved = { (confirmed: Bool?, changed: Bool) in
            RelayAdminControllerCopy.permissionsSaved(.init(scopes: [.screenView], authorizationRevision: 2, changed: changed,
                                                            disconnectConfirmed: confirmed))
        }
        XCTAssertEqual(saved(true, true).title, "Permissions saved")
        XCTAssertEqual(saved(true, true).message, "Previous sessions closed.")
        XCTAssertEqual(saved(false, true).title, "Access blocked")
        XCTAssertTrue(saved(false, true).tone == .warning)
        XCTAssertEqual(saved(nil, true).title, RelayAdminControllerCopy.permissionsSaved.title)
        XCTAssertEqual(saved(true, false).title, RelayAdminGuestCopy.unchanged)
        XCTAssertEqual(RelayAdminControllerCopy.deleted(name: "Lost iPhone").title, "Lost iPhone removed from history")
        let disconnect = RelayAdminControllerCopy.disconnectConfirmation(name: "Demo iPhone")
        XCTAssertEqual(disconnect.title, "Disconnect this phone?")
        XCTAssertTrue(disconnect.message.contains("“Demo iPhone”"))
        XCTAssertTrue(disconnect.message.contains("removed from this phone"))
    }

    func testControllerErrorsAreSentences() {
        let active = RelayAdminFailure(ControllerClientError.http(status: 409, code: "controller_active"))
        XCTAssertEqual(active.message, "Revoke access before deleting a controller.")
        let browser = RelayAdminFailure(ControllerClientError.http(status: 403, code: "relay_admin_requires_browser"))
        XCTAssertEqual(browser.message, "Only the browser admin can grant or remove relay administration.")
        XCTAssertFalse(active.message.contains("_"))
    }

    // MARK: Detail

    func testDetailAccessFactsDifferForActiveAndRevoked() {
        var active = controller()
        active.openSessions = 1
        let state = RelayAdminControllerDetailState(controller: active, isCurrent: false, now: now, locale: locale, timeZone: utc)
        XCTAssertEqual(state.access.map(\.label), ["Paired", "Last request", "Foreground heartbeat", "Open control sessions"])
        XCTAssertEqual(state.access[1].value, "5m ago")
        XCTAssertEqual(state.access[2].value, "just now")
        XCTAssertEqual(state.access[3].value, "1")
        XCTAssertEqual(state.badges.map(\.text), ["Authorized", "Online"])

        var neverSeen = controller(active: false)
        neverSeen.lastSeenAt = nil
        let revoked = RelayAdminControllerDetailState(controller: neverSeen, isCurrent: false, now: now, locale: locale, timeZone: utc)
        XCTAssertEqual(revoked.access.map(\.label), ["Paired", "Last request", "Revoked"])
        XCTAssertEqual(revoked.access[1].value, "never")
        XCTAssertEqual(revoked.badges.map(\.text), ["Revoked"])
        XCTAssertEqual(revoked.actions, [.delete])
    }

    func testCurrentControllerBadgeAndDisconnect() {
        let state = RelayAdminControllerDetailState(controller: controller(), isCurrent: true, now: now)
        XCTAssertEqual(state.badges.map(\.text), ["Authorized", "Online", "This iPhone"])
        XCTAssertEqual(state.actions, [.editPermissions, .rename, .disconnectThisPhone])
    }

    func testPermissionChipsFollowCatalogOrderWithRelayAdminLast() {
        let chips = RelayAdminControllerDetailState.permissionChips(
            scopes: [.relayAdmin, .terminal, .screenView], unrecognized: ["future.scope"])
        XCTAssertEqual(chips.map(\.label), ["View screen", "Open terminal", "Administer relay", "future.scope"])
        XCTAssertEqual(chips.map(\.isElevated), [false, true, true, false])
        XCTAssertEqual(chips.last?.isUnrecognized, true)
    }

    func testDeviceFactsSkipWhatWasNotReported() {
        var client = RelayAdminControllerClient()
        client.model = "iPhone16,1"
        client.modelName = "iPhone 15 Pro"
        client.systemName = "iOS"
        client.systemVersion = "18.2"
        client.osBuild = "22C152"
        client.appVersion = "1.0"
        client.appBuild = "42"
        client.installChannel = "appstore"
        client.locale = "en_US"
        client.timezone = "Europe/Berlin"
        client.protocolMajor = 1
        client.protocolMinor = 6
        client.memoryBytes = 6_442_450_944
        let facts = RelayAdminControllerDetailState.deviceFacts(client)
        XCTAssertEqual(facts.map(\.label), ["Model", "Identifier", "System", "App", "Locale", "Memory", "Protocol"])
        XCTAssertEqual(facts.first { $0.label == "System" }?.value, "iOS 18.2 (22C152)")
        XCTAssertEqual(facts.first { $0.label == "App" }?.value, "1.0 (42)", "The App Store channel is not spelled out")
        XCTAssertEqual(facts.first { $0.label == "Locale" }?.value, "en_US · Europe/Berlin")
        XCTAssertEqual(facts.first { $0.label == "Protocol" }?.value, "v1.6")
        client.installChannel = "testflight"
        XCTAssertEqual(RelayAdminControllerDetailState.deviceFacts(client).first { $0.label == "App" }?.value, "1.0 (42) · TestFlight")
        client.modelName = nil
        XCTAssertEqual(RelayAdminControllerDetailState.deviceFacts(client).first?.value, "iPhone16,1")
        XCTAssertNil(RelayAdminControllerDetailState.deviceFacts(client).first { $0.label == "Identifier" })
    }

    func testConditionIsRecentOnlyWhileOnlineAndFresh() {
        var reporting = controller()
        reporting.telemetry = ControllerTelemetry(batteryLevel: 74, batteryState: "charging", lowPower: true, thermal: "serious",
                                                  network: "cellular", networkExpensive: true, networkConstrained: true,
                                                  lanIP: "192.168.1.40", memoryAvailableBytes: 2_147_483_648)
        reporting.telemetryUpdatedAt = seconds(ago: 30)
        let recent = RelayAdminControllerDetailState(controller: reporting, isCurrent: false, now: now)
        XCTAssertEqual(recent.conditionCaption, "Recent · just now")
        XCTAssertEqual(recent.condition?.map(\.value), ["74% · charging", "On", "Cellular · metered, low data", "Serious", "2.0 GB"])
        XCTAssertEqual(recent.condition?.first { $0.label == "Thermal state" }?.tone, .danger)
        XCTAssertEqual(recent.network.first { $0.label == "Last reported LAN IP" }?.value, "192.168.1.40")

        reporting.telemetryUpdatedAt = seconds(ago: 600)
        XCTAssertEqual(RelayAdminControllerDetailState(controller: reporting, isCurrent: false, now: now).conditionCaption, "Stale · 10m ago")
        reporting.telemetryUpdatedAt = seconds(ago: 30)
        reporting.presence = .offline
        XCTAssertEqual(RelayAdminControllerDetailState(controller: reporting, isCurrent: false, now: now).conditionCaption?.hasPrefix("Stale"), true)
        XCTAssertNil(RelayAdminControllerDetailState(controller: controller(), isCurrent: false, now: now).condition)
    }

    func testIdentityShowsTheFingerprintAndCopiesItBare() {
        var keyed = controller()
        keyed.keyFingerprint = "q3Hk9exampleFingerprint000000000000000AbC"
        let identity = RelayAdminControllerDetailState(controller: keyed, isCurrent: false, now: now).identity
        XCTAssertEqual(identity[0], RelayAdminControllerFact(label: "Controller ID", value: "ctl_a", isMonospaced: true, isCopyable: true))
        XCTAssertEqual(identity[1].value, "SHA-256 q3Hk9exampleFingerprint000000000000000AbC")
        XCTAssertEqual(identity[1].copyValue, "q3Hk9exampleFingerprint000000000000000AbC")
        XCTAssertTrue(identity[1].isCopyable)
        let missing = RelayAdminControllerDetailState(controller: controller(), isCurrent: false, now: now).identity[1]
        XCTAssertEqual(missing.value, "—")
        XCTAssertFalse(missing.isCopyable)
    }

    func testActivityKeepsTheNewestEightEventsAboutTheController() {
        var entries: [RelayAdminAuditEntry] = []
        for index in 0..<12 {
            var entry = RelayAdminAuditEntry(id: Int64(100 - index), event: index.isMultiple(of: 2) ? "controller_renamed" : "controller_access_refreshed")
            entry.timestamp = seconds(ago: TimeInterval(index * 60))
            if index.isMultiple(of: 2) {
                entry.actorKind = .admin
                entry.sessionID = "sess_1"
                entry.actorID = "sess_1"
                entry.detail = #"{"controller_id":"ctl_a"}"#
            } else {
                entry.actorKind = .controller
                entry.actorID = "ctl_a"
            }
            entries.append(entry)
        }
        var other = RelayAdminAuditEntry(id: 200, event: "controller_renamed")
        other.detail = #"{"controller_id":"ctl_other"}"#
        entries.insert(other, at: 0)
        let context = RelayAdminActivityFormat.Context(controllers: [controller()])
        let rows = RelayAdminControllerDetailState.activity(for: "ctl_a", entries: entries, context: context, now: now)
        XCTAssertEqual(rows.count, 8)
        XCTAssertEqual(rows.first?.id, 100, "Events about other controllers are left out")
        XCTAssertEqual(rows[0].actor, "by admin")
        XCTAssertEqual(rows[0].title, "Controller renamed")
        XCTAssertEqual(rows[1].actor, "by Kitchen iPhone")
        XCTAssertEqual(rows[1].time, "1m ago")
        XCTAssertEqual(RelayAdminControllerDetailState.actorText(nil), "by the relay")
    }
}
