import RctlClient
import RctlProtocol
import XCTest
@testable import Rctl

/// Pure rules and display values of the guest access screens.
final class RelayAdminGuestStateTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var nowSeconds: Int64 { Int64(now.timeIntervalSince1970) }

    private func grant(_ id: String = "gst_1", label: String = "Support visit", status: RelayAdminGuestStatus = .active,
                       device: String = "Studio iPad", permissions: [String] = ["screen.view"], connections: Int = 0,
                       expiresIn: Int64 = 3 * 3_600, claimIn: Int64 = 600, revision: Int64 = 1, allowDirect: Bool = false) -> RelayAdminGuestGrant {
        var grant = RelayAdminGuestGrant(id: id, status: status)
        grant.label = label
        grant.deviceID = "dev-\(device.lowercased().replacingOccurrences(of: " ", with: "-"))"
        grant.deviceName = device
        grant.permissions = permissions
        grant.connections = connections
        grant.createdAt = nowSeconds - 2 * 86_400
        grant.expiresAt = nowSeconds + expiresIn
        grant.claimDeadline = nowSeconds + claimIn
        grant.authorizationRevision = revision
        grant.allowDirect = allowDirect
        return grant
    }

    private func device(_ id: String, operations: Bool, online: Bool = true, status: RelayAdminDeviceStatus = .approved) -> RelayAdminDevice {
        var device = RelayAdminDevice(id: id, name: "Device \(id)", status: status)
        device.online = online
        device.features = [RelayAdminDevice.guestSessionsFeature] + (operations ? [RelayAdminDevice.guestOperationsFeature] : [])
        return device
    }

    // MARK: List

    func testListSplitsLiveAndEndedAndCountsConnections() {
        let grants = [
            grant("a", status: .invited, connections: 0),
            grant("b", status: .active, connections: 2),
            grant("c", status: .expired, expiresIn: -60),
            grant("d", status: .revoked),
        ]
        let state = RelayAdminGuestListState(grants: grants, eligibleDevices: 1, now: now)
        XCTAssertEqual(state.available.map(\.id), ["a", "b"])
        XCTAssertEqual(state.ended.map(\.id), ["c", "d"])
        XCTAssertEqual(state.subtitle, "2 available · 2 connections")
        XCTAssertEqual(state.segmentTitle(.available), "Available 2")
        XCTAssertEqual(state.segmentTitle(.ended), "Ended 2")
        XCTAssertTrue(state.canRevokeAll)
        XCTAssertEqual(state.initialSegment, .available)
    }

    func testListOpensOnEndedOnlyWhenNothingIsAvailable() {
        let ended = RelayAdminGuestListState(grants: [grant(status: .revoked)], eligibleDevices: 1, now: now)
        XCTAssertEqual(ended.initialSegment, .ended)
        XCTAssertFalse(ended.canRevokeAll)
        XCTAssertEqual(ended.subtitle, "0 available · 0 connections")
        let none = RelayAdminGuestListState(grants: [], eligibleDevices: 1, now: now)
        XCTAssertEqual(none.initialSegment, .available)
        XCTAssertTrue(none.isEmpty)
    }

    func testCreateNeedsAnEligibleDeviceAndExplainsWhy() {
        let loading = RelayAdminGuestListState(grants: [], eligibleDevices: nil, now: now)
        XCTAssertFalse(loading.canCreate)
        XCTAssertNil(loading.createNote, "No note while devices are still loading")
        let failed = RelayAdminGuestListState(grants: [], eligibleDevices: nil, devicesFailed: true, now: now)
        XCTAssertEqual(failed.createNote, RelayAdminGuestCopy.devicesUnavailable)
        let none = RelayAdminGuestListState(grants: [], eligibleDevices: 0, now: now)
        XCTAssertFalse(none.canCreate)
        XCTAssertEqual(none.createNote, "An online device with guest access support is required.")
        let some = RelayAdminGuestListState(grants: [], eligibleDevices: 2, now: now)
        XCTAssertTrue(some.canCreate)
        XCTAssertNil(some.createNote)
    }

    func testRowValues() {
        let invited = RelayAdminGuestListState.row(grant(label: "  ", status: .invited, connections: 0, expiresIn: 50 * 60, claimIn: 5 * 60), now: now)
        XCTAssertEqual(invited.title, "Guest", "An empty label shows the default")
        XCTAssertEqual(invited.status, "Invited")
        XCTAssertEqual(invited.tone, .accent)
        XCTAssertEqual(invited.detail, "Studio iPad · 1 permission · 0 connections")
        XCTAssertEqual(invited.timing, "Expires in 50m · claim within 5m")

        let active = RelayAdminGuestListState.row(grant(status: .active, permissions: ["screen.view", "input.touch"], connections: 1), now: now)
        XCTAssertEqual(active.tone, .success)
        XCTAssertEqual(active.detail, "Studio iPad · 2 permissions · 1 connection")
        XCTAssertEqual(active.timing, "Expires in 3h", "Claim deadlines no longer matter once claimed")

        let revoked = RelayAdminGuestListState.row(grant(status: .revoked, connections: 0), now: now)
        XCTAssertEqual(revoked.detail, "Studio iPad · 1 permission", "Ended grants hold no connections")
        XCTAssertEqual(revoked.timing, "Created 2d ago")
        XCTAssertFalse(revoked.isLive)
    }

    func testEndedTimingSaysWhyAccessStopped() {
        XCTAssertEqual(RelayAdminGuestListState.timing(of: grant(status: .expired, expiresIn: -3 * 86_400), now: now), "Expired 3d ago")
        XCTAssertEqual(RelayAdminGuestListState.timing(of: grant(status: .expired, expiresIn: 3_600, claimIn: -60), now: now), "Not claimed in time")
        XCTAssertEqual(RelayAdminGuestListState.timing(of: grant(status: .ended), now: now), "Ended by the guest")
        let unknown = RelayAdminGuestListState.status(of: grant(status: .unrecognized("paused_by_relay")))
        XCTAssertEqual(unknown.text, "Paused by relay")
        XCTAssertEqual(unknown.tone, .neutral)
    }

    func testRemainingDropsTheCountdownPrefix() {
        XCTAssertEqual(RelayAdminGuestFormat.remaining(nowSeconds + 12 * 60, now: now), "12m")
        XCTAssertEqual(RelayAdminGuestFormat.remaining(nowSeconds - 1, now: now), "expired")
    }

    // MARK: Actions and copy

    func testActionsFollowTheStatus() {
        XCTAssertEqual(RelayAdminGuestAction.available(for: grant(status: .invited)), [.changePermissions, .revoke])
        XCTAssertEqual(RelayAdminGuestAction.available(for: grant(status: .active)), [.changePermissions, .revoke])
        XCTAssertEqual(RelayAdminGuestAction.available(for: grant(status: .expired)), [.delete])
        XCTAssertEqual(RelayAdminGuestAction.available(for: grant(status: .revoked)), [.delete])
        XCTAssertFalse(RelayAdminGuestAction.changePermissions.isDestructive)
        XCTAssertTrue(RelayAdminGuestAction.revoke.isDestructive)
    }

    func testConfirmationsNameTheTargetInFull() {
        let long = String(repeating: "Long label ", count: 7)
        let revoke = RelayAdminGuestConfirmationCopy.revoke(grant(label: long, device: "Kitchen iPad", connections: 2))
        XCTAssertEqual(revoke.title, "Revoke guest access?")
        XCTAssertTrue(revoke.message.contains("“\(long.trimmingCharacters(in: .whitespaces))”"), "The full label, not a truncation")
        XCTAssertTrue(revoke.message.contains("“Kitchen iPad”"))
        XCTAssertTrue(revoke.message.contains("Its 2 open connections will close."))
        XCTAssertEqual(revoke.action, "Revoke access")
        XCTAssertFalse(RelayAdminGuestConfirmationCopy.revoke(grant(connections: 0)).message.contains("connection"))

        XCTAssertEqual(RelayAdminGuestConfirmationCopy.revokeAll.title, "Revoke all guest access?")
        XCTAssertEqual(RelayAdminGuestConfirmationCopy.revokeAll.message,
                       "Every guest connection will close and every outstanding invitation will stop working.")
        XCTAssertEqual(RelayAdminGuestConfirmationCopy.revokeAll.action, "Revoke all")

        let delete = RelayAdminGuestConfirmationCopy.delete(grant(label: "Weekend help", status: .expired))
        XCTAssertTrue(delete.message.hasPrefix("“Weekend help” is removed from this list."))
    }

    func testDisconnectFeedbackWarnsWhenTheDeviceCannotConfirm() {
        let target = grant(label: "Neighbor")
        let confirmed = RelayAdminGuestFeedback.revoked(target, result: RelayAdminGuestDisconnect(disconnectConfirmed: true))
        XCTAssertEqual(confirmed, RelayAdminGuestFeedback(title: "Neighbor revoked", message: nil, tone: .success))
        let blocked = RelayAdminGuestFeedback.revoked(target, result: RelayAdminGuestDisconnect(disconnectConfirmed: false))
        XCTAssertEqual(blocked.tone, .warning)
        XCTAssertEqual(blocked.title, "Access blocked")
        XCTAssertEqual(blocked.message, "The device has not confirmed the disconnect. Its authorization lease expires within 20 seconds.")
        XCTAssertEqual(RelayAdminGuestFeedback.revokedAll(RelayAdminGuestDisconnect(disconnectConfirmed: true)).title, "All guest access revoked")
        let saved = RelayAdminGuestFeedback.permissionsSaved(RelayAdminGuestDisconnect(disconnectConfirmed: true, changed: true))
        XCTAssertEqual(saved, RelayAdminGuestFeedback(title: "Permissions updated", message: "Previous connections closed.", tone: .success))
        let unchanged = RelayAdminGuestFeedback.permissionsSaved(RelayAdminGuestDisconnect(disconnectConfirmed: true, changed: false))
        XCTAssertEqual(unchanged, RelayAdminGuestFeedback(title: "Permissions are unchanged", message: nil, tone: .info))
        XCTAssertEqual(RelayAdminGuestFeedback.permissionsSaved(RelayAdminGuestDisconnect(disconnectConfirmed: false, changed: true)).tone, .warning)
    }

    // MARK: Permission rules

    func testBasicDevicesServeTheBasicSetAndRequireViewScreen() {
        typealias Rules = RelayAdminGuestPermissionRules
        XCTAssertEqual(Rules.availability(of: "device.info", selection: [], operationsSupported: true), .enabled)
        XCTAssertEqual(Rules.availability(of: "device.info", selection: [], operationsSupported: false), .unsupported)
        XCTAssertEqual(Rules.availability(of: "input.touch", selection: [], operationsSupported: false), .enabled)
        XCTAssertEqual(Rules.availability(of: "screen.view", selection: ["screen.view"], operationsSupported: false), .required)
        XCTAssertEqual(Rules.availability(of: "screen.view", selection: [], operationsSupported: false), .enabled,
                       "View screen stays selectable when it is missing")
        XCTAssertEqual(Rules.availability(of: "screen.view", selection: ["screen.view"], operationsSupported: true), .enabled)
    }

    func testIssuesMatchWhatTheRelayWouldRefuse() {
        typealias Rules = RelayAdminGuestPermissionRules
        XCTAssertEqual(Rules.issues([], operationsSupported: true, device: "Hall"), [.noneSelected])
        XCTAssertEqual(Rules.issues(["screen.view", "terminal.root"], operationsSupported: true, device: "Hall"), [])
        XCTAssertEqual(Rules.issues(["input.touch"], operationsSupported: true, device: "Hall"), [],
                       "A device with operations support may grant input without the screen")
        XCTAssertEqual(Rules.issues(["screen.view", "device.info", "clipboard.read"], operationsSupported: false, device: "Hall"),
                       [.unsupported(count: 2, device: "Hall")])
        XCTAssertEqual(Rules.issues(["input.touch"], operationsSupported: false, device: "Hall"), [.viewScreenRequired(device: "Hall")])
        for permissions in [["screen.view", "device.info"], ["input.touch"], ["screen.view", "input.touch"]] {
            let blocked = !Rules.issues(Set(permissions), operationsSupported: false, device: "Hall").isEmpty
            XCTAssertEqual(blocked, GuestPermissionCatalog.requiresOperations(permissions), "Mirrors the relay for \(permissions)")
        }
        XCTAssertEqual(Rules.Issue.unsupported(count: 1, device: "Hall").actionTitle, "Remove it")
        XCTAssertEqual(Rules.Issue.unsupported(count: 3, device: "Hall").actionTitle, "Remove them")
        XCTAssertTrue(Rules.Issue.unsupported(count: 3, device: "Hall").message.contains("3 selected permissions"))
        XCTAssertNil(Rules.Issue.noneSelected.actionTitle)
    }

    func testResolvingAnIssueFixesTheSelection() {
        typealias Rules = RelayAdminGuestPermissionRules
        let removed = Rules.resolve(.unsupported(count: 1, device: "Hall"), in: ["screen.view", "device.info", "future.permission"], operationsSupported: false)
        XCTAssertEqual(removed, ["screen.view", "future.permission"], "Permissions this app does not know are left alone")
        XCTAssertEqual(Rules.resolve(.viewScreenRequired(device: "Hall"), in: ["input.touch"], operationsSupported: false), ["input.touch", "screen.view"])
    }

    func testWarnings() {
        typealias Rules = RelayAdminGuestPermissionRules
        XCTAssertEqual(Rules.warnings(["screen.view"]), [])
        XCTAssertEqual(Rules.warnings(["terminal.root", "input.text"]), [.rootTerminal, .input])
        XCTAssertEqual(Rules.warnings(["screen.view", "future.one", "future.two"]), [.unknownPermissions(2)])
        XCTAssertEqual(Rules.Warning.rootTerminal.message, "Root terminal grants full device authority, including persistent changes.")
        XCTAssertEqual(Rules.Warning.input.message, "Input access can operate other apps and change their settings.")
    }

    func testSearchMatchesLabelsAndCategoriesLoosely() throws {
        let camera = try XCTUnwrap(GuestPermissionCatalog.permission(id: "camera.live"))
        XCTAssertTrue(RelayAdminGuestPermissionRules.matches(camera, query: "CAMERA"))
        XCTAssertTrue(RelayAdminGuestPermissionRules.matches(camera, query: "live"))
        XCTAssertTrue(RelayAdminGuestPermissionRules.matches(camera, query: "  "))
        XCTAssertFalse(RelayAdminGuestPermissionRules.matches(camera, query: "terminal"))
        let tweak = try XCTUnwrap(GuestPermissionCatalog.permission(id: "system.tweak_toggle"))
        XCTAssertTrue(RelayAdminGuestPermissionRules.matches(tweak, query: "systém"), "Diacritics are ignored")
    }

    func testRequestsListPermissionsInContractOrder() {
        XCTAssertEqual(RelayAdminGuestPermissionRules.ordered(["zz.future", "input.touch", "screen.view"]), ["screen.view", "input.touch", "zz.future"])
        XCTAssertEqual(RelayAdminGuestPermissionRules.knownCount(["zz.future", "input.touch"]), 1)
        XCTAssertEqual(RelayAdminGuestPermissionRules.total, 46)
    }

    // MARK: Picker

    func testPickerBrowseState() {
        let state = RelayAdminGuestPickerState(selection: ["screen.view", "input.touch", "input.keyboard"], operationsSupported: true,
                                               device: "Hall", mode: .browse, focusedCategory: "Input")
        XCTAssertEqual(state.summary, "3 of 46 selected")
        XCTAssertEqual(state.categories.count, 14)
        XCTAssertEqual(state.categories.first?.title, "Screen")
        let input = state.categories.first { $0.id == "Input" }
        XCTAssertEqual(input?.count, "2/4")
        XCTAssertEqual(input?.summary, "Touch and gestures, Keyboard")
        XCTAssertEqual(input?.accessibilityValue, "2 of 4 selected")
        XCTAssertEqual(state.categories.first { $0.id == "Camera" }?.summary, "None selected")
        XCTAssertEqual(state.listTitle, "Input")
        XCTAssertEqual(state.permissions.map(\.id), ["input.touch", "input.keyboard", "input.pointer", "input.text"])
        XCTAssertNil(state.permissions[0].detail, "Category rows do not repeat the category")
        XCTAssertEqual(state.toggleTitle, "Review selected")
        XCTAssertNil(state.note)
        XCTAssertEqual(state.warnings, [.input])
    }

    func testPickerSearchAndReview() {
        let search = RelayAdminGuestPickerState(selection: ["screen.view"], operationsSupported: false, device: "Hall",
                                                mode: .search("camera"), focusedCategory: nil)
        XCTAssertEqual(search.listTitle, "Search results")
        XCTAssertEqual(search.permissions.map(\.id), ["camera.live", "camera.snapshot", "camera.record"])
        XCTAssertEqual(search.permissions.first?.detail, "Camera")
        XCTAssertEqual(search.permissions.first?.caption, "Device update required")
        XCTAssertEqual(search.permissions.first?.availability, .unsupported)
        XCTAssertEqual(search.note, RelayAdminGuestPermissionRules.basicDeviceNote(device: "Hall"))
        XCTAssertNil(search.emptyMessage)

        let nothing = RelayAdminGuestPickerState(selection: [], operationsSupported: true, device: "Hall", mode: .search("zzz"), focusedCategory: nil)
        XCTAssertEqual(nothing.emptyMessage, "No matching permissions. Try another search.")
        XCTAssertEqual(nothing.issues, [.noneSelected])

        let review = RelayAdminGuestPickerState(selection: ["screen.view"], operationsSupported: false, device: "Hall", mode: .review, focusedCategory: nil)
        XCTAssertEqual(review.listTitle, "Selected permissions")
        XCTAssertEqual(review.toggleTitle, "Browse categories")
        XCTAssertEqual(review.permissions.map(\.id), ["screen.view"])
        XCTAssertEqual(review.permissions.first?.availability, .required)
        XCTAssertEqual(review.permissions.first?.caption, "Required on this device")
        let emptyReview = RelayAdminGuestPickerState(selection: [], operationsSupported: true, device: "Hall", mode: .review, focusedCategory: nil)
        XCTAssertEqual(emptyReview.emptyMessage, "No permissions selected.")
    }

    // MARK: Footer

    func testFooterExplainsWhySavingIsBlocked() {
        let ready = RelayAdminGuestFooterState(selection: ["screen.view"], issues: [], blocker: nil, isBusy: false)
        XCTAssertEqual(ready.summary, "1 permission selected")
        XCTAssertNil(ready.note)
        XCTAssertTrue(ready.canSubmit)
        let empty = RelayAdminGuestFooterState(selection: [], issues: [.noneSelected], blocker: nil, isBusy: false)
        XCTAssertEqual(empty.summary, "No permissions selected")
        XCTAssertNil(empty.note, "The summary already says nothing is selected")
        XCTAssertFalse(empty.canSubmit)
        let unsupported = RelayAdminGuestFooterState(selection: ["device.info", "screen.view"], issues: [.unsupported(count: 1, device: "Hall")],
                                                     blocker: nil, isBusy: false)
        XCTAssertEqual(unsupported.note, "Some permissions need a device update.")
        XCTAssertTrue(unsupported.noteIsProblem)
        let unchanged = RelayAdminGuestFooterState(selection: ["screen.view"], issues: [], blocker: .info("Permissions are unchanged"), isBusy: false)
        XCTAssertFalse(unchanged.noteIsProblem, "Unchanged is a state, not an error")
        XCTAssertFalse(unchanged.canSubmit)
        XCTAssertFalse(RelayAdminGuestFooterState(selection: ["screen.view"], issues: [], blocker: nil, isBusy: true).canSubmit)
    }

    // MARK: Create

    func testCreateRules() {
        XCTAssertEqual(RelayAdminGuestCreateRules.limitedLabel(String(repeating: "a", count: 95)).count, 80)
        let basic = device("basic", operations: false)
        let full = device("full", operations: true)
        XCTAssertEqual(RelayAdminGuestCreateRules.device(preferring: "full", among: [basic, full])?.id, "full")
        XCTAssertEqual(RelayAdminGuestCreateRules.device(preferring: "gone", among: [basic, full])?.id, "basic")
        XCTAssertEqual(RelayAdminGuestCreateRules.deviceDetail(basic), "Basic access only")
        XCTAssertEqual(RelayAdminGuestCreateRules.deviceDetail(full), "All permissions")

        XCTAssertEqual(RelayAdminGuestCreateRules.deviceBlocker(chosen: nil, eligible: [], devicesLoaded: false), .info("Loading devices…"))
        XCTAssertEqual(RelayAdminGuestCreateRules.deviceBlocker(chosen: nil, eligible: [], devicesLoaded: true)?.message, RelayAdminGuestCopy.noEligibleDevice)
        XCTAssertNotNil(RelayAdminGuestCreateRules.deviceBlocker(chosen: "offline", eligible: [full], devicesLoaded: true))
        XCTAssertNil(RelayAdminGuestCreateRules.deviceBlocker(chosen: "full", eligible: [full], devicesLoaded: true))

        let request = RelayAdminGuestCreateRules.request(device: "full", label: "  Visit  ", permissions: ["input.touch", "screen.view"],
                                                         lifetime: 900, allowDirect: true)
        XCTAssertEqual(request, RelayAdminGuestRequest(deviceID: "full", label: "Visit", permissions: ["screen.view", "input.touch"],
                                                       ttlSeconds: 900, allowDirect: true))
        XCTAssertEqual(RelayAdminGuestLifetime.options.map(\.seconds), [300, 900, 3_600, 14_400, 86_400])
        XCTAssertEqual(RelayAdminGuestLifetime.title(for: 3_600), "1 hour")
    }

    // MARK: Edit

    func testEditPhases() {
        let loaded = grant(status: .active, permissions: ["screen.view"], revision: 3)
        let editing = RelayAdminGuestEditState(baseline: loaded, list: [loaded], selection: ["screen.view"], relayConflict: false, now: now)
        XCTAssertEqual(editing.phase, .editing)
        XCTAssertTrue(editing.isUnchanged)
        XCTAssertEqual(editing.blocker, .info("Permissions are unchanged"))
        XCTAssertEqual(editing.facts.map(\.key), ["Guest", "Device", "Status", "Expires", "Connection"])
        XCTAssertEqual(editing.facts.last?.value, "TURN only")

        let changed = RelayAdminGuestEditState(baseline: loaded, list: [loaded], selection: ["screen.view", "input.touch"], relayConflict: false, now: now)
        XCTAssertNil(changed.blocker)

        var newer = loaded
        newer.authorizationRevision = 4
        XCTAssertEqual(RelayAdminGuestEditState(baseline: loaded, list: [newer], selection: ["screen.view"], relayConflict: false, now: now).phase, .conflict,
                       "A newer revision in the list is a conflict before saving")
        XCTAssertEqual(RelayAdminGuestEditState(baseline: loaded, list: [loaded], selection: [], relayConflict: true, now: now).phase, .conflict)

        var revoked = loaded
        revoked.status = .revoked
        XCTAssertEqual(RelayAdminGuestEditState(baseline: loaded, list: [revoked], selection: [], relayConflict: false, now: now).phase, .ended)
        XCTAssertEqual(RelayAdminGuestEditState(baseline: loaded, list: [], selection: [], relayConflict: false, now: now).phase, .ended,
                       "A grant missing from a loaded list has ended")
        XCTAssertEqual(RelayAdminGuestEditState(baseline: loaded, list: nil, selection: [], relayConflict: false, now: now).phase, .editing,
                       "An unloaded list is not evidence of anything")
        XCTAssertEqual(RelayAdminGuestEditState(baseline: grant(allowDirect: true), list: nil, selection: [], relayConflict: false, now: now)
            .facts.last?.value, "Direct allowed")
    }

    // MARK: Invitation

    func testInvitationCountdowns() {
        let open = RelayAdminGuestInvitationState(invitation: RelayAdminGuestInvitation(id: "g", invitationURL: "https://relay.example.net/share/g#s",
                                                                                         expiresAt: nowSeconds + 3_600, claimDeadline: nowSeconds + 900),
                                                  now: now)
        XCTAssertTrue(open.isClaimOpen)
        XCTAssertEqual(open.claim, "Claim within 15m. After that the link stops working.")
        XCTAssertEqual(open.expiry, "Access expires in 1h. You can revoke it at any time.")
        let closed = RelayAdminGuestInvitationState(invitation: RelayAdminGuestInvitation(id: "g", invitationURL: "https://relay.example.net/share/g#s",
                                                                                           expiresAt: nowSeconds - 1, claimDeadline: nowSeconds - 1),
                                                    now: now)
        XCTAssertFalse(closed.isClaimOpen)
        XCTAssertEqual(closed.expiry, "Access has expired.")
    }

    func testInvitationNeverPrintsItsLink() {
        let invitation = RelayAdminGuestInvitation(id: "g", invitationURL: "https://relay.example.net/share/g#secret", expiresAt: 1, claimDeadline: 1)
        XCTAssertFalse(String(describing: invitation).contains("secret"))
        XCTAssertFalse(String(reflecting: invitation).contains("secret"))
    }

    /// A category row is one VoiceOver element: it names its category, not
    /// only its count.
    @MainActor
    func testCategoryRowsSpeakTheirTitle() {
        let row = RelayAdminGuestCategoryRow()
        let category = RelayAdminGuestPickerState.Category(id: "input", title: "Input", selected: 0, total: 4, summary: "None selected")
        row.configure(category, style: .disclosure(expanded: false), animated: false)
        XCTAssertEqual(row.accessibilityLabel, "Input")
        XCTAssertEqual(row.accessibilityValue, "0 of 4 selected, collapsed")
    }
}
