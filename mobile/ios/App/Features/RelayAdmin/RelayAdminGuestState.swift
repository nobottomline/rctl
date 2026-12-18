import Foundation
import RctlClient
import RctlProtocol

// Display values and rules for temporary guest access, kept free of UIKit so
// every rule is unit-tested. Screens diff these values into long-lived views.

/// Copy shared by the guest access screens.
enum RelayAdminGuestCopy {
    static let intro = "A one-time link grants access to one device. Changing its permissions closes every open connection."
    static let noEligibleDevice = "An online device with guest access support is required."
    static let devicesUnavailable = "The device list could not be loaded, so a new link cannot be created right now."
    static let emptyAvailable = "No temporary access."
    static let emptyEnded = "No ended access."
    static let emptyTitle = "No temporary access"
    static let emptyMessage = "Create a one-time link to let a guest use one device from a browser."
    static let endedFootnote = "Expired, ended and revoked links no longer grant access. Deleting one tidies this list; activity history keeps its events."

    static let createTitle = "Create temporary access"
    static let createIntro = "Choose a device, set an expiry, and allow only what your guest needs."
    static let directTitle = "Allow direct connection"
    static let directHelp = "Off uses TURN only. Direct connections may reveal network addresses to the guest."
    static let shieldNote = "You can change permissions or revoke access at any time. These permissions apply to guest access; local control follows the device’s Relay-only policy."

    static let editTitle = "Change guest permissions"
    static let editIntro = "Saving closes every guest connection. The guest can reconnect with the updated permissions."
    static let conflict = "Access changed in another session. Reload to see the current permissions, then save again."
    static let grantEnded = "This access has ended, so its permissions can no longer be changed."
    static let unchanged = "Permissions are unchanged"

    static let invitationTitle = "Invitation ready"
    static let invitationIntro = "A one-time link for one browser. Share or copy it before you leave this screen."
    static let invitationShareHint = "Share privately with your guest"
    static let shownOnce = "The link is shown only once."
    static let qrTitle = "Scan to open the link"
    static let qrMessage = "Let your guest scan this code with their phone’s camera. Anyone who scans it can claim the access."

    static let disconnectUnconfirmed = "The device has not confirmed the disconnect. Its authorization lease expires within 20 seconds."
}

/// Status tones, mapped to badges and tiles by the screens.
enum RelayAdminGuestTone: Equatable, Sendable {
    case accent, success, neutral
}

/// Rows of the guest access section.
struct RelayAdminGuestListState: Equatable {
    enum Segment: Int, CaseIterable, Sendable {
        case available, ended
    }

    struct Row: Equatable, Identifiable {
        let id: String
        let title: String
        let status: String
        let tone: RelayAdminGuestTone
        /// "Kitchen iPad · 3 permissions · 1 connection"
        let detail: String
        /// "Expires in 3h", "Expired 3d ago", ...
        let timing: String
        let isLive: Bool
    }

    let available: [Row]
    let ended: [Row]
    let connectionCount: Int
    /// Whether a new link can be created, and why not.
    let canCreate: Bool
    let createNote: String?
    let canRevokeAll: Bool

    /// - Parameter eligibleDevices: devices a link can target; nil while the
    ///   device list has not loaded. `devicesFailed` says it failed to load.
    init(grants: [RelayAdminGuestGrant], eligibleDevices: Int?, devicesFailed: Bool = false, now: Date) {
        let live = grants.filter(\.status.isLive)
        available = live.map { Self.row($0, now: now) }
        ended = grants.filter { !$0.status.isLive }.map { Self.row($0, now: now) }
        connectionCount = live.reduce(0) { $0 + $1.connections }
        canRevokeAll = !live.isEmpty
        switch eligibleDevices {
        case .some(let count) where count > 0:
            canCreate = true
            createNote = nil
        case .some:
            canCreate = false
            createNote = RelayAdminGuestCopy.noEligibleDevice
        case .none:
            canCreate = false
            createNote = devicesFailed ? RelayAdminGuestCopy.devicesUnavailable : nil
        }
    }

    func rows(for segment: Segment) -> [Row] {
        segment == .available ? available : ended
    }

    var isEmpty: Bool { available.isEmpty && ended.isEmpty }

    /// "2 available · 1 connection"
    var subtitle: String {
        "\(available.count) available · \(RelayAdminFormat.plural(connectionCount, "connection"))"
    }

    func segmentTitle(_ segment: Segment) -> String {
        switch segment {
        case .available: "Available \(available.count)"
        case .ended: "Ended \(ended.count)"
        }
    }

    /// Opens on Ended only when nothing is available but history exists.
    var initialSegment: Segment {
        available.isEmpty && !ended.isEmpty ? .ended : .available
    }

    static func title(of grant: RelayAdminGuestGrant) -> String {
        let label = grant.label.trimmingCharacters(in: .whitespacesAndNewlines)
        return label.isEmpty ? RelayAdminChoices.defaultGuestLabel : label
    }

    static func status(of grant: RelayAdminGuestGrant) -> (text: String, tone: RelayAdminGuestTone) {
        switch grant.status {
        case .invited: ("Invited", .accent)
        case .active: ("Active", .success)
        case .expired: ("Expired", .neutral)
        case .ended: ("Ended", .neutral)
        case .revoked: ("Revoked", .neutral)
        case let .unrecognized(value): (value.isEmpty ? "Unknown" : RelayAdminFormat.humanize(value), .neutral)
        }
    }

    static func row(_ grant: RelayAdminGuestGrant, now: Date) -> Row {
        let status = status(of: grant)
        let device = grant.deviceName.isEmpty ? "Unknown device" : grant.deviceName
        // Ended grants hold no connections, so only live ones count them.
        var parts = [device, RelayAdminFormat.plural(grant.permissions.count, "permission")]
        if grant.status.isLive { parts.append(RelayAdminFormat.plural(grant.connections, "connection")) }
        let detail = parts.joined(separator: " · ")
        return Row(id: grant.id, title: title(of: grant), status: status.text, tone: status.tone, detail: detail,
                   timing: timing(of: grant, now: now), isLive: grant.status.isLive)
    }

    /// When the grant stops working, or why it already has.
    static func timing(of grant: RelayAdminGuestGrant, now: Date) -> String {
        let nowSeconds = Int64(now.timeIntervalSince1970)
        switch grant.status {
        case .invited, .active:
            var text = "Expires \(RelayAdminFormat.countdown(grant.expiresAt, now: now))"
            if grant.status == .invited, grant.claimDeadline > nowSeconds, grant.claimDeadline < grant.expiresAt {
                text += " · claim within \(RelayAdminGuestFormat.remaining(grant.claimDeadline, now: now))"
            }
            return text
        case .expired:
            if grant.expiresAt > 0, grant.expiresAt <= nowSeconds {
                return "Expired \(RelayAdminFormat.relative(grant.expiresAt, now: now))"
            }
            return "Not claimed in time"
        case .ended:
            return "Ended by the guest"
        case .revoked, .unrecognized:
            return "Created \(RelayAdminFormat.relative(grant.createdAt, now: now))"
        }
    }
}

enum RelayAdminGuestFormat {
    /// "12m", "3h", "2d": a countdown without its "in", for "claim within 12m".
    static func remaining(_ seconds: Int64, now: Date) -> String {
        let countdown = RelayAdminFormat.countdown(seconds, now: now)
        return countdown.hasPrefix("in ") ? String(countdown.dropFirst(3)) : countdown
    }
}

// MARK: - Row actions

/// What a guest row offers, in menu order.
enum RelayAdminGuestAction: Equatable, Sendable {
    case changePermissions
    case revoke
    case delete

    var title: String {
        switch self {
        case .changePermissions: "Change permissions"
        case .revoke: "Revoke access"
        case .delete: "Delete from history"
        }
    }

    var isDestructive: Bool { self != .changePermissions }

    static func available(for grant: RelayAdminGuestGrant) -> [RelayAdminGuestAction] {
        grant.status.isLive ? [.changePermissions, .revoke] : [.delete]
    }
}

/// Confirmation copy that names the target in full.
struct RelayAdminGuestConfirmationCopy: Equatable {
    let title: String
    let message: String
    let action: String

    static func revoke(_ grant: RelayAdminGuestGrant) -> Self {
        let name = RelayAdminGuestListState.title(of: grant)
        let connections = grant.connections > 0
            ? " Its \(RelayAdminFormat.plural(grant.connections, "open connection")) will close."
            : ""
        return Self(title: "Revoke guest access?",
                    message: "“\(name)” will stop working on “\(grant.deviceName)”.\(connections) The link cannot be used again.",
                    action: "Revoke access")
    }

    static let revokeAll = Self(title: "Revoke all guest access?",
                                message: "Every guest connection will close and every outstanding invitation will stop working.",
                                action: "Revoke all")

    static func delete(_ grant: RelayAdminGuestGrant) -> Self {
        Self(title: "Delete from history?",
             message: "“\(RelayAdminGuestListState.title(of: grant))” is removed from this list. Activity history keeps its events.",
             action: "Delete")
    }
}

/// Feedback after a revoke or permission change, which closes connections.
struct RelayAdminGuestFeedback: Equatable {
    enum Tone: Equatable { case success, warning, info }
    let title: String
    let message: String?
    let tone: Tone

    /// A confirmed disconnect reports `success`; otherwise access is blocked
    /// and the device lease runs out shortly.
    static func disconnect(_ result: RelayAdminGuestDisconnect, success: String, message: String? = nil) -> Self {
        result.disconnectConfirmed
            ? Self(title: success, message: message, tone: .success)
            : Self(title: "Access blocked", message: RelayAdminGuestCopy.disconnectUnconfirmed, tone: .warning)
    }

    static func revoked(_ grant: RelayAdminGuestGrant, result: RelayAdminGuestDisconnect) -> Self {
        disconnect(result, success: "\(RelayAdminGuestListState.title(of: grant)) revoked")
    }

    static func revokedAll(_ result: RelayAdminGuestDisconnect) -> Self {
        disconnect(result, success: "All guest access revoked")
    }

    static func permissionsSaved(_ result: RelayAdminGuestDisconnect) -> Self {
        guard result.changed != false else { return Self(title: RelayAdminGuestCopy.unchanged, message: nil, tone: .info) }
        return disconnect(result, success: "Permissions updated", message: "Previous connections closed.")
    }

    static func deleted(_ grant: RelayAdminGuestGrant) -> Self {
        Self(title: "\(RelayAdminGuestListState.title(of: grant)) removed from history", message: nil, tone: .success)
    }
}

// MARK: - Permissions

/// The relay's guest permission rules, enforced before the relay would refuse.
enum RelayAdminGuestPermissionRules {
    static let viewScreen = "screen.view"
    static let defaultSelection: Set<String> = [viewScreen]
    static var total: Int { GuestPermissionCatalog.permissions.count }

    /// How a permission row behaves for the chosen device and selection.
    enum Availability: Equatable, Sendable {
        case enabled
        /// Checked and fixed: a device without `guest.operations_v1` needs View screen.
        case required
        /// Not served by the device; only removable while checked.
        case unsupported
    }

    static func isSupported(_ id: String, operationsSupported: Bool) -> Bool {
        operationsSupported || GuestPermissionCatalog.basic.contains(id)
    }

    static func availability(of id: String, selection: Set<String>, operationsSupported: Bool) -> Availability {
        guard isSupported(id, operationsSupported: operationsSupported) else { return .unsupported }
        if !operationsSupported, id == viewScreen, selection.contains(viewScreen) { return .required }
        return .enabled
    }

    /// Ids in contract order, with ids this app does not know kept at the end.
    static func ordered(_ selection: Set<String>) -> [String] {
        let known = GuestPermissionCatalog.permissions.map(\.id).filter(selection.contains)
        let unknown = selection.subtracting(known).sorted()
        return known + unknown
    }

    static func knownCount(_ selection: Set<String>) -> Int {
        selection.filter { GuestPermissionCatalog.permission(id: $0) != nil }.count
    }

    /// Case- and diacritic-insensitive match on the label and the category.
    static func matches(_ permission: GuestPermission, query: String) -> Bool {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return true }
        let haystack = "\(permission.label) \(permission.group)"
        return haystack.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    /// Something that blocks saving, explained with a way out.
    enum Issue: Equatable, Sendable {
        case noneSelected
        /// Selected permissions the device does not serve.
        case unsupported(count: Int, device: String)
        /// A device without `guest.operations_v1` needs View screen.
        case viewScreenRequired(device: String)

        var message: String {
            switch self {
            case .noneSelected:
                "Select at least one permission to continue."
            case let .unsupported(count, device):
                "“\(device)” cannot serve \(count == 1 ? "1 selected permission" : "\(count) selected permissions") until rctl on it is updated. Remove \(count == 1 ? "it" : "them") or choose another device."
            case let .viewScreenRequired(device):
                "“\(device)” needs View screen for guest access. Add it or choose another device."
            }
        }

        var actionTitle: String? {
            switch self {
            case .noneSelected: nil
            case let .unsupported(count, _): count == 1 ? "Remove it" : "Remove them"
            case .viewScreenRequired: "Add View screen"
            }
        }
    }

    static func issues(_ selection: Set<String>, operationsSupported: Bool, device: String) -> [Issue] {
        guard !selection.isEmpty else { return [.noneSelected] }
        var issues: [Issue] = []
        let unsupported = selection.filter { GuestPermissionCatalog.permission(id: $0) != nil && !isSupported($0, operationsSupported: operationsSupported) }
        if !unsupported.isEmpty { issues.append(.unsupported(count: unsupported.count, device: device)) }
        if !operationsSupported, !selection.contains(viewScreen) { issues.append(.viewScreenRequired(device: device)) }
        return issues
    }

    /// The selection after the issue's action ran.
    static func resolve(_ issue: Issue, in selection: Set<String>, operationsSupported: Bool) -> Set<String> {
        switch issue {
        case .noneSelected:
            return selection
        case .unsupported:
            return selection.filter { GuestPermissionCatalog.permission(id: $0) == nil || isSupported($0, operationsSupported: operationsSupported) }
        case .viewScreenRequired:
            return selection.union([viewScreen])
        }
    }

    /// Information about a valid selection.
    enum Warning: Equatable, Sendable {
        case rootTerminal
        case input
        case unknownPermissions(Int)

        var message: String {
            switch self {
            case .rootTerminal: "Root terminal grants full device authority, including persistent changes."
            case .input: "Input access can operate other apps and change their settings."
            case let .unknownPermissions(count):
                "Includes \(count == 1 ? "1 permission" : "\(count) permissions") this app does not list yet. \(count == 1 ? "It stays" : "They stay") as they are."
            }
        }

        var isDanger: Bool { self == .rootTerminal }
    }

    static func warnings(_ selection: Set<String>) -> [Warning] {
        var warnings: [Warning] = []
        if selection.contains("terminal.root") { warnings.append(.rootTerminal) }
        if !selection.isDisjoint(with: ["input.touch", "input.keyboard", "input.text"]) { warnings.append(.input) }
        let unknown = selection.count - knownCount(selection)
        if unknown > 0 { warnings.append(.unknownPermissions(unknown)) }
        return warnings
    }

    /// Explains a device that serves only the basic set.
    static func basicDeviceNote(device: String) -> String {
        "“\(device)” supports basic guest access only: View screen, touch, keyboard and device buttons. View screen is always included. Update rctl on the device to allow more."
    }

    static let unsupportedCaption = "Device update required"
    static let requiredCaption = "Required on this device"
}

/// What the permission picker shows: a pure function of the selection, the
/// device's support and the browsing position.
struct RelayAdminGuestPickerState: Equatable {
    enum Mode: Equatable, Sendable {
        /// Categories; on wide layouts one category's permissions beside them.
        case browse
        case search(String)
        case review
    }

    struct Category: Equatable, Identifiable {
        let id: String
        let title: String
        let selected: Int
        let total: Int
        /// Selected labels, or "None selected".
        let summary: String
        var count: String { "\(selected)/\(total)" }
        var accessibilityValue: String { "\(selected) of \(total) selected" }
    }

    struct Permission: Equatable, Identifiable {
        let id: String
        let title: String
        /// The category, shown in search results and the selected list.
        let detail: String?
        let caption: String?
        let isChecked: Bool
        let availability: RelayAdminGuestPermissionRules.Availability
    }

    let summary: String
    let categories: [Category]
    /// Rows for search and review, and for the focused category on wide layouts.
    let permissions: [Permission]
    let listTitle: String
    let toggleTitle: String
    let emptyMessage: String?
    let note: String?
    let issues: [RelayAdminGuestPermissionRules.Issue]
    let warnings: [RelayAdminGuestPermissionRules.Warning]

    init(selection: Set<String>, operationsSupported: Bool, device: String, mode: Mode, focusedCategory: String?) {
        let total = RelayAdminGuestPermissionRules.total
        summary = "\(RelayAdminGuestPermissionRules.knownCount(selection)) of \(total) selected"
        categories = GuestPermissionCatalog.groups.map { group in
            let chosen = group.permissions.filter { selection.contains($0.id) }
            return Category(id: group.id, title: group.title, selected: chosen.count, total: group.permissions.count,
                            summary: chosen.isEmpty ? "None selected" : chosen.map(\.label).joined(separator: ", "))
        }
        func row(_ permission: GuestPermission, showsCategory: Bool) -> Permission {
            let availability = RelayAdminGuestPermissionRules.availability(of: permission.id, selection: selection,
                                                                          operationsSupported: operationsSupported)
            let caption: String? = switch availability {
            case .enabled: nil
            case .required: RelayAdminGuestPermissionRules.requiredCaption
            case .unsupported: RelayAdminGuestPermissionRules.unsupportedCaption
            }
            return Permission(id: permission.id, title: permission.label, detail: showsCategory ? permission.group : nil,
                              caption: caption, isChecked: selection.contains(permission.id), availability: availability)
        }
        switch mode {
        case .browse:
            let group = GuestPermissionCatalog.groups.first { $0.id == focusedCategory } ?? GuestPermissionCatalog.groups[0]
            permissions = group.permissions.map { row($0, showsCategory: false) }
            listTitle = group.title
            toggleTitle = "Review selected"
            emptyMessage = nil
        case let .search(query):
            permissions = GuestPermissionCatalog.permissions.filter { RelayAdminGuestPermissionRules.matches($0, query: query) }
                .map { row($0, showsCategory: true) }
            listTitle = "Search results"
            toggleTitle = "Review selected"
            emptyMessage = permissions.isEmpty ? "No matching permissions. Try another search." : nil
        case .review:
            permissions = GuestPermissionCatalog.permissions.filter { selection.contains($0.id) }.map { row($0, showsCategory: true) }
            listTitle = "Selected permissions"
            toggleTitle = "Browse categories"
            emptyMessage = permissions.isEmpty ? "No permissions selected." : nil
        }
        note = operationsSupported ? nil : RelayAdminGuestPermissionRules.basicDeviceNote(device: device)
        issues = RelayAdminGuestPermissionRules.issues(selection, operationsSupported: operationsSupported, device: device)
        warnings = RelayAdminGuestPermissionRules.warnings(selection)
    }

    /// Rows of one category, for the inline groups on narrow layouts.
    static func permissions(in category: String, selection: Set<String>, operationsSupported: Bool) -> [Permission] {
        let state = RelayAdminGuestPickerState(selection: selection, operationsSupported: operationsSupported, device: "",
                                               mode: .browse, focusedCategory: category)
        return state.permissions
    }
}

/// The footer line under a permission form: the count, or why saving is blocked.
struct RelayAdminGuestFooterState: Equatable {
    /// Why saving is unavailable: a state to wait for, or something to fix.
    struct Blocker: Equatable {
        let message: String
        var isProblem = true

        static func info(_ message: String) -> Self { Self(message: message, isProblem: false) }
    }

    let summary: String
    let note: String?
    /// The note asks the owner to fix something (shown in the danger color).
    let noteIsProblem: Bool
    let canSubmit: Bool

    init(selection: Set<String>, issues: [RelayAdminGuestPermissionRules.Issue], blocker: Blocker?, isBusy: Bool) {
        let count = selection.count
        summary = count == 0 ? "No permissions selected" : "\(RelayAdminFormat.plural(count, "permission")) selected"
        if let blocker {
            note = blocker.message
            noteIsProblem = blocker.isProblem
        } else if let issue = issues.first(where: { $0 != .noneSelected }) {
            note = Self.shortProblem(issue)
            noteIsProblem = true
        } else {
            note = nil
            noteIsProblem = false
        }
        canSubmit = !isBusy && blocker == nil && issues.isEmpty
    }

    private static func shortProblem(_ issue: RelayAdminGuestPermissionRules.Issue) -> String {
        switch issue {
        case .noneSelected: "Select at least one permission."
        case .unsupported: "Some permissions need a device update."
        case .viewScreenRequired: "This device needs View screen."
        }
    }
}

// MARK: - Create

/// Lifetimes offered for a new link and the session's last choice.
enum RelayAdminGuestLifetime {
    static var options: [(title: String, seconds: Int)] { RelayAdminChoices.guestLifetimes }

    static func title(for seconds: Int) -> String {
        options.first { $0.seconds == seconds }?.title ?? RelayAdminFormat.durationWords(Int64(seconds))
    }
}

/// Checks for the create form beyond permissions.
enum RelayAdminGuestCreateRules {
    /// Typed labels are cut to the relay's limit as they are entered.
    static func limitedLabel(_ text: String) -> String {
        String(text.prefix(RelayAdminChoices.maximumNameLength))
    }

    /// The device to preselect: the previous choice while it stays eligible, else the first.
    static func device(preferring id: String?, among devices: [RelayAdminDevice]) -> RelayAdminDevice? {
        devices.first { $0.id == id } ?? devices.first
    }

    /// Why the chosen device cannot be used, if it cannot.
    static func deviceBlocker(chosen: String?, eligible: [RelayAdminDevice], devicesLoaded: Bool) -> RelayAdminGuestFooterState.Blocker? {
        guard devicesLoaded else { return .info("Loading devices…") }
        guard !eligible.isEmpty else { return .init(message: RelayAdminGuestCopy.noEligibleDevice) }
        guard let chosen, eligible.contains(where: { $0.id == chosen }) else {
            return .init(message: "The chosen device went offline or lost guest support. Choose another device.")
        }
        return nil
    }

    static func deviceDetail(_ device: RelayAdminDevice) -> String {
        device.supports(RelayAdminDevice.guestOperationsFeature) ? "All guest permissions" : "Basic guest access only"
    }

    static func request(device: String, label: String, permissions: Set<String>, lifetime: Int, allowDirect: Bool) -> RelayAdminGuestRequest {
        RelayAdminGuestRequest(deviceID: device, label: label.trimmingCharacters(in: .whitespacesAndNewlines),
                               permissions: RelayAdminGuestPermissionRules.ordered(permissions),
                               ttlSeconds: lifetime, allowDirect: allowDirect)
    }
}

// MARK: - Edit

/// The change-permissions screen's facts and save rules for one grant.
struct RelayAdminGuestEditState: Equatable {
    struct Fact: Equatable {
        let key: String
        let value: String
    }

    enum Phase: Equatable {
        case editing
        /// The live grant changed since it was loaded (or the relay said so).
        case conflict
        /// The grant is no longer live, or no longer listed.
        case ended
    }

    let title: String
    let facts: [Fact]
    let phase: Phase
    let isUnchanged: Bool

    /// - Parameters:
    ///   - baseline: the grant as loaded; its revision guards the save.
    ///   - list: the latest grant list, nil while it is not loaded.
    init(baseline: RelayAdminGuestGrant, list: [RelayAdminGuestGrant]?, selection: Set<String>, relayConflict: Bool, now: Date) {
        // Until the list loads, the grant as loaded stands in for its live copy.
        let current: RelayAdminGuestGrant? = if let list { list.first { $0.id == baseline.id } } else { baseline }
        let shown = current ?? baseline
        title = RelayAdminGuestListState.title(of: shown)
        let status = RelayAdminGuestListState.status(of: shown).text
        let connections = shown.status.isLive ? " · \(RelayAdminFormat.plural(shown.connections, "connection"))" : ""
        facts = [
            Fact(key: "Guest", value: title),
            Fact(key: "Device", value: shown.deviceName.isEmpty ? "Unknown device" : shown.deviceName),
            Fact(key: "Status", value: status + connections),
            Fact(key: "Expires", value: shown.status.isLive
                ? "\(RelayAdminFormat.countdown(shown.expiresAt, now: now).capitalizedFirst) · \(RelayAdminFormat.absolute(shown.expiresAt))"
                : RelayAdminGuestListState.timing(of: shown, now: now)),
            Fact(key: "Connection", value: shown.allowDirect ? "Direct allowed" : "TURN only"),
        ]
        if let current, current.status.isLive {
            phase = relayConflict || current.authorizationRevision != baseline.authorizationRevision ? .conflict : .editing
        } else {
            phase = .ended
        }
        isUnchanged = selection == Set(baseline.permissions)
    }

    /// Why Save is unavailable, shown in the footer.
    var blocker: RelayAdminGuestFooterState.Blocker? {
        switch phase {
        case .editing: isUnchanged ? .info(RelayAdminGuestCopy.unchanged) : nil
        case .conflict: .init(message: "Reload before saving.")
        case .ended: .init(message: "This access has ended.")
        }
    }
}

// MARK: - Invitation

/// Countdown lines of the invitation screen.
struct RelayAdminGuestInvitationState: Equatable {
    let claim: String
    let expiry: String
    let isClaimOpen: Bool

    init(invitation: RelayAdminGuestInvitation, now: Date) {
        let nowSeconds = Int64(now.timeIntervalSince1970)
        isClaimOpen = invitation.claimDeadline > nowSeconds
        claim = isClaimOpen
            ? "Claim within \(RelayAdminGuestFormat.remaining(invitation.claimDeadline, now: now)). After that the link stops working."
            : "The claim window has closed. Create a new link if your guest has not opened it."
        let expires = RelayAdminFormat.countdown(invitation.expiresAt, now: now)
        expiry = expires == "expired"
            ? "Access has expired."
            : "Access expires \(expires). You can revoke it at any time."
    }
}

private extension String {
    /// "in 3h" → "In 3h".
    var capitalizedFirst: String {
        guard let first else { return self }
        return first.uppercased() + dropFirst()
    }
}
