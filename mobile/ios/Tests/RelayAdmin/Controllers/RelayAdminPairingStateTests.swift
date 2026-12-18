import RctlClient
import XCTest
@testable import Rctl

/// The Pair controller form, the pairing code and the permissions editor,
/// as pure state.
@MainActor
final class RelayAdminPairingStateTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func pairing(expiresIn seconds: Int64 = 300) throws -> ControllerPairingPayload {
        let json = """
        {"v":1,"origin":"https://relay.example.net","pairing_id":"pair_exampleabcdefghij","secret":"example-secret-not-usable-0123456789abcdef",\
        "expires_at":\(Int64(now.timeIntervalSince1970) + seconds),"protocol_major":1,"relay_id":"example-relay-identity-0123456789abcdefghij"}
        """
        return try JSONDecoder().decode(ControllerPairingPayload.self, from: Data(json.utf8))
    }

    // MARK: Draft

    func testDraftStartsFromTheDefaults() {
        let draft = RelayAdminPairingDraft()
        XCTAssertEqual(draft.name, "My phone")
        XCTAssertEqual(draft.preset, .everyday)
        XCTAssertEqual(draft.orderedScopes, [.screenView, .deviceControl, .audioListen, .microphoneTalk, .camera, .filesRead, .filesWrite])
        XCTAssertEqual(draft.ttlSeconds, 300)
        XCTAssertEqual(draft.lifetimeIndex, 1)
        XCTAssertTrue(draft.canCreate)
        XCTAssertFalse(draft.showsOwnerNote)
    }

    func testPresetsReplaceAndTogglesMakeItCustom() {
        var draft = RelayAdminPairingDraft()
        draft.select(.owner)
        XCTAssertEqual(draft.orderedScopes, ControllerScope.deviceScopes)
        XCTAssertTrue(draft.showsOwnerNote)
        draft.toggle(.terminal)
        XCTAssertEqual(draft.preset, .custom, "Any hand-picked change is Custom")
        XCTAssertFalse(draft.orderedScopes.contains(.terminal))
        draft.select(.custom)
        XCTAssertFalse(draft.orderedScopes.contains(.terminal), "Choosing Custom keeps the selection")
        draft.select(.everyday)
        XCTAssertEqual(draft.orderedScopes, RelayAdminScopeCatalog.everyday)
    }

    func testRelayAdministrationIsNeverOffered() {
        var draft = RelayAdminPairingDraft()
        draft.toggle(.relayAdmin)
        XCTAssertFalse(draft.orderedScopes.contains(.relayAdmin))
        XCTAssertEqual(draft.preset, .everyday, "An unofferable scope changes nothing")
        XCTAssertFalse(draft.choices.contains { $0.scope == .relayAdmin })
        XCTAssertEqual(draft.choices.count, 10)
        XCTAssertEqual(draft.choices.filter(\.isElevated).map(\.scope), [.terminal, .deviceUpdate, .systemDestructive])
    }

    func testValidationAndNames() {
        var draft = RelayAdminPairingDraft()
        for scope in draft.orderedScopes { draft.toggle(scope) }
        XCTAssertEqual(draft.validationMessage, "Select at least one permission")
        XCTAssertFalse(draft.canCreate)
        draft.setName("   ")
        XCTAssertEqual(draft.resolvedName, "My phone", "A blank name becomes the default")
        draft.setName(String(repeating: "x", count: 100))
        XCTAssertEqual(draft.name.count, 80, "Typing stops at the relay's limit")
        draft.setName("  Studio iPad  ")
        XCTAssertEqual(draft.resolvedName, "Studio iPad")
    }

    // MARK: Code

    func testCountdownAndExpiry() throws {
        let code = try pairing(expiresIn: 299)
        let active = RelayAdminPairingCodeState(pairing: code, pairedName: nil, now: now)
        XCTAssertEqual(active.phase, .active)
        XCTAssertEqual(active.expires, "in 4:59")
        XCTAssertTrue(active.canCopy)
        XCTAssertEqual(active.relay, "https://relay.example.net")
        XCTAssertEqual(active.relayIdentity, "example-re…fghij")
        XCTAssertEqual(active.protocolVersion, "v1")
        let expired = RelayAdminPairingCodeState(pairing: code, pairedName: nil, now: now.addingTimeInterval(300))
        XCTAssertEqual(expired.phase, .expired)
        XCTAssertEqual(expired.expires, "Expired")
        XCTAssertFalse(expired.canCopy, "An expired code cannot be copied")
        XCTAssertEqual(RelayAdminPairingCodeState.countdown(61), "in 1:01")
        XCTAssertEqual(RelayAdminPairingCodeState.countdown(0), "Expired")
    }

    func testClaimedCodeShowsWhoClaimedIt() throws {
        let state = RelayAdminPairingCodeState(pairing: try pairing(), pairedName: "Studio iPad", now: now)
        XCTAssertEqual(state.phase, .paired(name: "Studio iPad"))
        XCTAssertEqual(state.expires, "Claimed")
        XCTAssertFalse(state.canCopy)
    }

    func testPayloadReproducesTheRelaysBytes() throws {
        let code = try pairing()
        let text = String(decoding: try RelayAdminPairingCodeState.payload(code), as: UTF8.self)
        // The relay writes a Go map: keys in alphabetical order, slashes unescaped.
        XCTAssertEqual(text, #"{"expires_at":1800000300,"origin":"https://relay.example.net","pairing_id":"pair_exampleabcdefghij","#
            + #""protocol_major":1,"relay_id":"example-relay-identity-0123456789abcdefghij","secret":"example-secret-not-usable-0123456789abcdef","v":1}"#)
        let decoded = try JSONDecoder().decode(ControllerPairingPayload.self, from: Data(text.utf8))
        XCTAssertEqual(decoded, code, "The scanner reads the same pairing back")
    }

    func testClaimDetectionNeedsANewAuthorizedControllerWithTheRequestedScopes() {
        func controller(_ id: String, scopes: [ControllerScope], createdAgo: TimeInterval, active: Bool = true) -> RelayAdminController {
            var controller = RelayAdminController(id: id, name: id, status: active ? .active : .revoked)
            controller.scopes = scopes
            controller.createdAt = Int64(now.timeIntervalSince1970 - createdAgo)
            return controller
        }
        let requested: [ControllerScope] = [.screenView, .deviceControl]
        let createdAt = now.addingTimeInterval(-60)
        let known = controller("ctl_known", scopes: requested, createdAgo: 10)
        let older = controller("ctl_old", scopes: requested, createdAgo: 3_600)
        let different = controller("ctl_diff", scopes: [.screenView], createdAgo: 10)
        let revoked = controller("ctl_gone", scopes: requested, createdAgo: 10, active: false)
        XCTAssertNil(RelayAdminPairingCodeState.claimedController(in: [known, older, different, revoked], knownIDs: ["ctl_known"],
                                                                   createdAt: createdAt, scopes: requested))
        let claimed = controller("ctl_new", scopes: requested + [.relayAdmin], createdAgo: 5)
        XCTAssertEqual(RelayAdminPairingCodeState.claimedController(in: [known, claimed], knownIDs: ["ctl_known"],
                                                                     createdAt: createdAt, scopes: requested)?.id, "ctl_new")
    }

    // MARK: Permissions editor

    private func target(revision: Int64? = 4, active: Bool = true, relayAdmin: Bool = false) -> RelayAdminController {
        var controller = RelayAdminController(id: "ctl_a", name: "Field iPad", status: active ? .active : .revoked)
        controller.scopes = [.screenView, .deviceControl] + (relayAdmin ? [.relayAdmin] : [])
        controller.authorizationRevision = revision
        return controller
    }

    func testEditorSavesOnlyRealChanges() {
        let snapshot = target()
        let unchanged = RelayAdminPermissionsEditorState(snapshot: snapshot, live: snapshot, selection: [.screenView, .deviceControl],
                                                         conflict: false, revokedOnRelay: false, isSaving: false)
        XCTAssertEqual(unchanged.availability, .editable)
        XCTAssertFalse(unchanged.hasChanges)
        XCTAssertFalse(unchanged.canSave)
        let changed = RelayAdminPermissionsEditorState(snapshot: snapshot, live: snapshot, selection: [.screenView],
                                                       conflict: false, revokedOnRelay: false, isSaving: false)
        XCTAssertTrue(changed.canSave)
        let saving = RelayAdminPermissionsEditorState(snapshot: snapshot, live: snapshot, selection: [.screenView],
                                                      conflict: false, revokedOnRelay: false, isSaving: true)
        XCTAssertFalse(saving.canSave)
        let none = RelayAdminPermissionsEditorState(snapshot: snapshot, live: snapshot, selection: [],
                                                    conflict: false, revokedOnRelay: false, isSaving: false)
        XCTAssertEqual(none.validationMessage, "Select at least one permission. Use Revoke access to remove all access.")
        XCTAssertFalse(none.canSave)
    }

    func testEditorTurnsStaleWhenTheRecordChangesElsewhere() {
        let snapshot = target(revision: 4)
        let moved = RelayAdminPermissionsEditorState(snapshot: snapshot, live: target(revision: 5), selection: [.screenView],
                                                     conflict: false, revokedOnRelay: false, isSaving: false)
        XCTAssertEqual(moved.availability, .stale)
        XCTAssertFalse(moved.canSave)
        let conflict = RelayAdminPermissionsEditorState(snapshot: snapshot, live: snapshot, selection: [.screenView],
                                                        conflict: true, revokedOnRelay: false, isSaving: false)
        XCTAssertEqual(conflict.availability, .stale)
    }

    func testEditorIsUnavailableForRevokedDeletedOrOldRelays() {
        let snapshot = target()
        for live in [nil, target(active: false)] as [RelayAdminController?] {
            let state = RelayAdminPermissionsEditorState(snapshot: snapshot, live: live, selection: [.screenView],
                                                         conflict: false, revokedOnRelay: false, isSaving: false)
            XCTAssertEqual(state.availability, .unavailable("This controller is no longer authorized."))
        }
        let revoked = RelayAdminPermissionsEditorState(snapshot: snapshot, live: snapshot, selection: [.screenView],
                                                       conflict: false, revokedOnRelay: true, isSaving: false)
        XCTAssertEqual(revoked.availability, .unavailable("This controller is no longer authorized."))
        let old = target(revision: nil)
        let unsupported = RelayAdminPermissionsEditorState(snapshot: old, live: old, selection: [.screenView],
                                                           conflict: false, revokedOnRelay: false, isSaving: false)
        XCTAssertEqual(unsupported.availability, .unavailable("This relay cannot edit permissions safely. Update the relay first."))
    }

    func testRelayAdministrationIsShownReadOnlyOnlyWhenHeld() {
        let admin = target(relayAdmin: true)
        let state = RelayAdminPermissionsEditorState(snapshot: admin, live: admin, selection: [.screenView, .deviceControl],
                                                     conflict: false, revokedOnRelay: false, isSaving: false)
        XCTAssertTrue(state.showsRelayAdmin)
        XCTAssertFalse(state.hasChanges, "relay.admin is not part of the editable selection")
        XCTAssertFalse(state.choices.contains { $0.scope == .relayAdmin })
        let plain = target()
        XCTAssertFalse(RelayAdminPermissionsEditorState(snapshot: plain, live: plain, selection: [.screenView],
                                                        conflict: false, revokedOnRelay: false, isSaving: false).showsRelayAdmin)
        XCTAssertEqual(RelayAdminControllersStore.permissionSet(for: admin, deviceScopes: [.camera, .screenView]),
                       [.screenView, .camera, .relayAdmin], "Saving keeps relay.admin exactly as the relay has it")
    }

    func testSaveFailuresMapToTheRightState() {
        typealias State = RelayAdminPermissionsEditorState
        XCTAssertEqual(State.outcome(for: RelayAdminFailure(ControllerClientError.http(status: 409, code: "controller_permissions_changed"))), .conflict)
        XCTAssertEqual(State.outcome(for: RelayAdminFailure(ControllerClientError.http(status: 409, code: "controller_revoked"))), .revoked)
        XCTAssertEqual(State.outcome(for: RelayAdminFailure(ControllerClientError.http(status: 404, code: "not_found"))), .revoked)
        XCTAssertEqual(State.outcome(for: RelayAdminFailure(URLError(.timedOut))), .interrupted)
        XCTAssertEqual(State.outcome(for: RelayAdminFailure(ControllerClientError.http(status: 502, code: "http_error"))), .interrupted)
        XCTAssertEqual(State.outcome(for: RelayAdminFailure(ControllerClientError.http(status: 403, code: "relay_admin_requires_browser"))),
                       .failed("Only the browser admin can grant or remove relay administration."))
        XCTAssertEqual(State.interruptedMessage, "Could not confirm the update. Refresh controller details before retrying.")
    }
}
