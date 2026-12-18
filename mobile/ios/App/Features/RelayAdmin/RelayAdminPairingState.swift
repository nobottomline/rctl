import Foundation
import RctlClient

// Pure state for the Pair controller form, the pairing code screen and the
// controller permissions editor. No UIKit, so validation, presets, countdown
// and conflict rules are unit-tested directly.

/// One selectable device permission row.
struct RelayAdminScopeChoice: Equatable, Sendable {
    let scope: ControllerScope
    let label: String
    let isElevated: Bool
    let isSelected: Bool

    /// Device scopes in catalog order; `relay.admin` is never offered.
    static func rows(selected: Set<ControllerScope>) -> [RelayAdminScopeChoice] {
        RelayAdminScopeCatalog.entries.filter(\.scope.isDeviceScope).map {
            RelayAdminScopeChoice(scope: $0.scope, label: $0.label, isElevated: $0.isElevated, isSelected: selected.contains($0.scope))
        }
    }

    static let elevatedCaption = "Elevated"
}

// MARK: - Pair controller form

/// What the Pair controller form will request. Every opening starts from the
/// defaults: "My phone", Everyday, five minutes.
struct RelayAdminPairingDraft: Equatable, Sendable {
    enum Preset: Int, CaseIterable, Sendable {
        case everyday, owner, custom

        var title: String {
            switch self {
            case .everyday: "Everyday"
            case .owner: "Owner"
            case .custom: "Custom"
            }
        }
    }

    var name = RelayAdminChoices.defaultPairingName
    private(set) var preset: Preset = .everyday
    private(set) var scopes = Set(RelayAdminScopeCatalog.everyday)
    var ttlSeconds = RelayAdminChoices.defaultPairingLifetime

    /// Everyday and Owner replace the selection; Custom keeps it for editing.
    mutating func select(_ preset: Preset) {
        self.preset = preset
        switch preset {
        case .everyday: scopes = Set(RelayAdminScopeCatalog.everyday)
        case .owner: scopes = Set(RelayAdminScopeCatalog.owner)
        case .custom: break
        }
    }

    /// Any hand-picked change makes the selection Custom.
    mutating func toggle(_ scope: ControllerScope) {
        guard scope.isDeviceScope else { return }
        if scopes.contains(scope) { scopes.remove(scope) } else { scopes.insert(scope) }
        preset = .custom
    }

    /// Names longer than the relay accepts are cut while typing.
    mutating func setName(_ text: String) {
        name = RelayAdminChoices.clampedName(text)
    }

    var choices: [RelayAdminScopeChoice] { RelayAdminScopeChoice.rows(selected: scopes) }

    /// Device scopes in display order, as the request sends them.
    var orderedScopes: [ControllerScope] { ControllerScope.deviceScopes.filter(scopes.contains) }

    /// Blank names become "My phone", like the browser admin.
    var resolvedName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return RelayAdminChoices.clampedName(trimmed.isEmpty ? RelayAdminChoices.defaultPairingName : trimmed)
    }

    var validationMessage: String? { scopes.isEmpty ? "Select at least one permission" : nil }
    var canCreate: Bool { validationMessage == nil }
    var showsOwnerNote: Bool { preset == .owner }

    var lifetimeIndex: Int {
        RelayAdminChoices.pairingLifetimes.firstIndex { $0.seconds == ttlSeconds } ?? 1
    }

    static let relayAdminNote = "Relay administration is not offered here. It can only be granted from the browser admin."
}

// MARK: - Pairing code

/// The pairing code screen: QR payload, facts, countdown and what happened to the code.
struct RelayAdminPairingCodeState: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        case active
        case expired
        /// A controller claimed the code.
        case paired(name: String)
    }

    let phase: Phase
    let relay: String
    let expires: String
    let relayIdentity: String
    let protocolVersion: String

    init(pairing: ControllerPairingPayload, pairedName: String?, now: Date) {
        let remaining = Self.remainingSeconds(pairing, now: now)
        if let pairedName {
            phase = .paired(name: pairedName)
        } else {
            phase = remaining > 0 ? .active : .expired
        }
        relay = pairing.origin
        expires = pairedName == nil ? Self.countdown(remaining) : "Claimed"
        relayIdentity = RelayAdminFormat.shortID(pairing.relayID, head: 10, tail: 5)
        protocolVersion = "v\(pairing.protocolMajor)"
    }

    var isExpired: Bool { phase == .expired }
    var canCopy: Bool { phase == .active }

    static func remainingSeconds(_ pairing: ControllerPairingPayload, now: Date) -> Int {
        max(0, Int(ceil(Double(pairing.expiresAt) - now.timeIntervalSince1970)))
    }

    /// "in 4:59" while it runs, "Expired" after. Seconds matter for codes
    /// that live two to ten minutes.
    static func countdown(_ remaining: Int) -> String {
        guard remaining > 0 else { return "Expired" }
        return String(format: "in %d:%02d", remaining / 60, remaining % 60)
    }

    static let expiredMessage = "This pairing code has expired."
    static let instructions = "Open rctl on the other phone or tablet, choose Pair with relay, and scan this code."

    /// The pairing exactly as the relay sent it. The relay encodes it from a
    /// Go map, which orders keys alphabetically and leaves slashes alone, so
    /// sorted keys reproduce its bytes; the QR then matches the browser's.
    static func payload(_ pairing: ControllerPairingPayload) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(pairing)
    }

    /// A controller that claimed this code: new since the code was created,
    /// authorized, created no earlier than the code, with the requested device scopes.
    static func claimedController(in controllers: [RelayAdminController], knownIDs: Set<String>, createdAt: Date,
                                  scopes: [ControllerScope]) -> RelayAdminController? {
        // Relay and phone clocks may disagree by a few seconds.
        let earliest = Int64(createdAt.timeIntervalSince1970) - 30
        let requested = Set(scopes)
        return controllers.first { controller in
            !knownIDs.contains(controller.id) && controller.isActive && controller.createdAt >= earliest
                && Set(controller.scopes.filter(\.isDeviceScope)) == requested
        }
    }
}

// MARK: - Permissions editor

/// The permissions editor for one controller, from the record it opened with,
/// the live record and the user's selection.
struct RelayAdminPermissionsEditorState: Equatable, Sendable {
    enum Availability: Equatable, Sendable {
        case editable
        /// The record changed since it was loaded; saving would overwrite it.
        case stale
        /// Revoked, deleted, or the relay cannot edit safely.
        case unavailable(String)
    }

    let availability: Availability
    let choices: [RelayAdminScopeChoice]
    /// The target holds `relay.admin`, shown read-only.
    let showsRelayAdmin: Bool
    let validationMessage: String?
    let hasChanges: Bool
    let canSave: Bool

    init(snapshot: RelayAdminController, live: RelayAdminController?, selection: Set<ControllerScope>,
         conflict: Bool, revokedOnRelay: Bool, isSaving: Bool) {
        let target = live ?? snapshot
        if live == nil || revokedOnRelay || !(live?.isActive ?? false) {
            availability = .unavailable(Self.unavailableMessage)
        } else if snapshot.authorizationRevision == nil {
            availability = .unavailable(Self.unsupportedMessage)
        } else if conflict || live?.authorizationRevision != snapshot.authorizationRevision {
            availability = .stale
        } else {
            availability = .editable
        }
        choices = RelayAdminScopeChoice.rows(selected: selection)
        showsRelayAdmin = target.hasRelayAdmin
        validationMessage = selection.isEmpty ? Self.emptyMessage : nil
        hasChanges = selection != Self.deviceScopes(of: snapshot)
        canSave = availability == .editable && hasChanges && !selection.isEmpty && !isSaving
    }

    static func deviceScopes(of controller: RelayAdminController) -> Set<ControllerScope> {
        Set(controller.scopes.filter(\.isDeviceScope))
    }

    static func subtitle(name: String) -> String {
        "\(name) · Active sessions will disconnect. Pairing is preserved."
    }

    static let title = "Controller permissions"
    static let emptyMessage = "Select at least one permission. Use Revoke access to remove all access."
    static let staleMessage = "Controller access changed elsewhere. Reload before saving."
    static let unavailableMessage = "This controller is no longer authorized."
    static let unsupportedMessage = "This relay cannot edit permissions safely. Update the relay first."
    static let interruptedMessage = "Could not confirm the update. Refresh controller details before retrying."

    /// A reload that brought nothing new leaves the editor stale.
    static func reloadFailedMessage(_ reason: String?) -> String {
        ["Could not reload the current permissions.", reason].compactMap { $0 }.joined(separator: " ")
    }

    /// How a failed save is told: a conflict or revocation changes the
    /// screen's state, a lost answer may or may not have applied, and
    /// anything else is the relay's own explanation.
    enum SaveOutcome: Equatable, Sendable {
        case conflict
        case revoked
        case interrupted
        case failed(String)
    }

    static func outcome(for failure: RelayAdminFailure) -> SaveOutcome {
        if failure.status == 409, failure.code == "controller_revoked" { return .revoked }
        if failure.isConflict { return .conflict }
        if failure.status == 404 { return .revoked }
        // No status (transport loss, timeout) or a server error: the change
        // may have been applied before the answer was lost.
        if failure.status == nil || (failure.status ?? 0) >= 500 { return .interrupted }
        return .failed(failure.message)
    }
}
