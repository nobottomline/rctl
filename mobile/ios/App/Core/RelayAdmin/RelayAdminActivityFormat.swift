import Foundation
import RctlClient

/// Semantic tone of an administration item; screens map it to badge and
/// icon colors and always pair it with text.
enum RelayAdminTone: Equatable, Sendable {
    /// Routine, informational.
    case muted
    /// Something connected, succeeded or was approved.
    case positive
    /// A change worth noticing (created, updated, started).
    case signal
    /// Access removed, deleted or failed.
    case danger
}

/// Who performed an audit event, from the snapshot the relay took when the
/// event was written. Live sessions and controllers refine the label; their
/// absence never degrades it to a raw identifier.
struct RelayAdminActor: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case admin, controller, guest, system }

    let key: String
    let kind: Kind
    let label: String
    /// IP for admins, platform for controllers, "automatic" for the relay.
    let detail: String
    /// The session or controller still exists.
    let isLive: Bool
}

/// Audit event labels, tones, actors and detail summaries, ported from the
/// browser admin and extended with events it does not label.
enum RelayAdminActivityFormat {
    static func label(for event: String) -> String {
        labels[event]?.label ?? RelayAdminFormat.humanize(event)
    }

    static func tone(for event: String) -> RelayAdminTone {
        labels[event]?.tone ?? .muted
    }

    /// Events the app knows by name, for filters.
    static var knownEvents: [String] { labels.keys.sorted() }

    private static let labels: [String: (label: String, tone: RelayAdminTone)] = [
        "admin_login_succeeded": ("Admin signed in", .positive),
        "admin_login_failed": ("Failed sign-in attempt", .danger),
        "admin_logout": ("Admin signed out", .muted),
        "admin_device_approved": ("Device approved", .positive),
        "admin_device_revoked": ("Device access revoked", .danger),
        "admin_device_deleted": ("Device deleted", .danger),
        "admin_device_update_started": ("Device update started", .signal),
        "admin_device_package_created": ("Device package created", .signal),
        "admin_device_package_failed": ("Device package failed", .danger),
        "admin_device_package_download_interrupted": ("Package download interrupted", .muted),
        "admin_device_local_access_changed": ("Local access changed", .signal),
        "admin_device_respring_requested": ("Device respring requested", .danger),
        "admin_host_update_request": ("Relay update requested", .signal),
        "admin_enrollment_created": ("Enrollment token created", .signal),
        "admin_enrollment_revoked": ("Enrollment token revoked", .danger),
        "admin_enrollment_deleted": ("Enrollment token deleted", .danger),
        "admin_enrollment_history_cleared": ("Enrollment history cleared", .danger),
        "admin_session_revoked": ("Session revoked", .danger),
        "admin_other_sessions_revoked": ("Other sessions revoked", .danger),
        "admin_all_sessions_revoked": ("All sessions revoked", .danger),
        "controller_pairing_created": ("Controller pairing code created", .signal),
        "controller_pairing_revoked": ("Controller pairing code closed", .muted),
        "controller_paired": ("Controller paired", .positive),
        "controller_access_refreshed": ("Controller renewed access", .muted),
        "controller_client_updated": ("Controller profile updated", .muted),
        "controller_renamed": ("Controller renamed", .muted),
        "controller_permissions_changed": ("Controller permissions changed", .signal),
        "controller_revoked": ("Controller access revoked", .danger),
        "controller_self_revoked": ("Controller revoked its access", .danger),
        "controller_deleted": ("Controller deleted from history", .danger),
        "controller_history_cleared": ("Controller history cleared", .danger),
        "device_connected": ("Device connected", .positive),
        "device_disconnected": ("Device disconnected", .muted),
        "device_enrollment_claimed": ("Enrollment claimed", .signal),
        "device_secret_authenticated": ("Device authenticated", .positive),
        "device_auth_failed": ("Device auth failed", .danger),
        "device_protocol_rejected": ("Device rejected: protocol mismatch", .danger),
        "webrtc_signal_open": ("Live control session", .signal),
        "history_retention_applied": ("Old history auto-cleared", .muted),
        "guest_grant_created": ("Guest access created", .signal),
        "guest_permissions_changed": ("Guest permissions changed", .signal),
        "guest_access_revoked": ("Guest access revoked", .danger),
        "guest_grant_deleted": ("Guest access deleted from history", .muted),
        "guest_invitation_claimed": ("Guest invitation claimed", .signal),
        "guest_session_ended": ("Guest session ended", .muted),
    ]

    // MARK: Actors

    /// Live objects the actor description can refer to.
    struct Context: Sendable {
        var sessions: [String: RelayAdminBrowserSession] = [:]
        var controllers: [String: RelayAdminController] = [:]
        /// The lists were read. Until then nobody is called signed out or
        /// deleted: absence from a list that never loaded proves nothing.
        var knowsSessions: Bool
        var knowsControllers: Bool

        init(sessions: [RelayAdminBrowserSession]? = nil, controllers: [RelayAdminController]? = nil) {
            self.sessions = Dictionary((sessions ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            self.controllers = Dictionary((controllers ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            knowsSessions = sessions != nil
            knowsControllers = controllers != nil
        }
    }

    static func actor(for entry: RelayAdminAuditEntry, context: Context) -> RelayAdminActor? {
        let kind = entry.actorKind ?? (entry.sessionID != nil ? .admin : nil)
        let id = entry.actorID ?? entry.sessionID ?? ""
        switch kind {
        case .admin:
            guard !id.isEmpty else { return nil }
            let session = context.sessions[id]
            let userAgent = entry.actorUserAgent ?? session?.userAgent
            // Rows older than the actor snapshot may carry no browser fingerprint.
            let label = userAgent.map {
                RelayAdminFormat.describeClient(userAgent: $0, hints: entry.actorHints ?? session?.clientHints,
                                                touchPoints: entry.actorTouchPoints ?? session?.touchPoints)
            } ?? "Admin session"
            return RelayAdminActor(key: id, kind: .admin, label: label, detail: session?.ip ?? entry.ip,
                                   isLive: session != nil || !context.knowsSessions)
        case .controller:
            guard !id.isEmpty else { return nil }
            let controller = context.controllers[id]
            let gone = controller == nil && context.knowsControllers
            let label = controller?.name ?? entry.actorLabel
                ?? "\(gone ? "Deleted controller" : "Controller") \(RelayAdminFormat.shortID(id, head: 8, tail: 0))"
            let detail = controller.map { $0.platform.uppercased() } ?? (gone && entry.actorLabel != nil ? "deleted" : "")
            return RelayAdminActor(key: id, kind: .controller, label: label, detail: detail, isLive: !gone)
        case .guest:
            // The relay labels a claiming guest just "Guest"; never "Guest Guest".
            let name = (entry.actorLabel ?? "").trimmingCharacters(in: .whitespaces)
            let label = name.isEmpty || name.caseInsensitiveCompare("guest") == .orderedSame ? "Guest"
                : name.lowercased().hasPrefix("guest ") ? name : "Guest \(name)"
            return RelayAdminActor(key: id.isEmpty ? "guest:\(name.isEmpty ? "guest" : name)" : id, kind: .guest, label: label, detail: entry.ip, isLive: false)
        case .system:
            return RelayAdminActor(key: "system", kind: .system, label: "Relay", detail: "automatic", isLive: true)
        case .device, .unrecognized, nil:
            return nil
        }
    }

    /// The event concerns this controller: it acted, or it was acted upon.
    static func concernsController(_ entry: RelayAdminAuditEntry, controllerID: String) -> Bool {
        if entry.actorKind == .controller, entry.actorID == controllerID { return true }
        return entry.detailFields["controller_id"] == controllerID
    }

    /// The event was performed by this browser session.
    static func concernsSession(_ entry: RelayAdminAuditEntry, sessionID: String) -> Bool {
        entry.sessionID == sessionID || (entry.actorKind == .admin && entry.actorID == sessionID)
    }

    // MARK: Detail

    /// One line of event details: counts for history events, otherwise the
    /// detail values with long identifiers shortened. Names already shown
    /// elsewhere and session identifiers are left out.
    static func summary(for entry: RelayAdminAuditEntry) -> String {
        let fields = entry.detailFields
        guard !fields.isEmpty else { return "" }
        func count(_ key: String) -> Int { Int(fields[key] ?? "") ?? 0 }
        switch entry.event {
        case "history_retention_applied":
            // The relay (retention.go) reports enrollment rows as "enrollments"; they are tokens to the user.
            return "\(RelayAdminFormat.plural(count("controllers"), "controller")) · \(RelayAdminFormat.plural(count("enrollments"), "token"))"
        case "controller_history_cleared":
            return RelayAdminFormat.plural(count("deleted"), "controller")
        case "admin_enrollment_history_cleared":
            return RelayAdminFormat.plural(count("deleted"), "token")
        default:
            let hidden: Set<String> = ["controller_name", "session_id", "current_session_id", "retention_seconds"]
            return fields.keys.sorted().filter { !hidden.contains($0) }.compactMap { key in
                guard let value = fields[key], !value.isEmpty else { return nil }
                return value.count > 20 ? RelayAdminFormat.shortID(value, head: 10, tail: 4) : value
            }.joined(separator: " · ")
        }
    }
}

/// Controller permission names shared by every screen that lists them.
enum RelayAdminScopeCatalog {
    struct Entry: Equatable, Sendable {
        let scope: ControllerScope
        let label: String
        /// Elevated scopes are left out of the Everyday preset and marked.
        let isElevated: Bool
    }

    /// Device scopes in display order, then relay administration.
    static let entries: [Entry] = [
        Entry(scope: .screenView, label: "View screen", isElevated: false),
        Entry(scope: .deviceControl, label: "Control device", isElevated: false),
        Entry(scope: .audioListen, label: "Listen to audio", isElevated: false),
        Entry(scope: .microphoneTalk, label: "Use Talk", isElevated: false),
        Entry(scope: .camera, label: "Use cameras", isElevated: false),
        Entry(scope: .filesRead, label: "Read files", isElevated: false),
        Entry(scope: .filesWrite, label: "Change files", isElevated: false),
        Entry(scope: .terminal, label: "Open terminal", isElevated: true),
        Entry(scope: .deviceUpdate, label: "Update device", isElevated: true),
        Entry(scope: .systemDestructive, label: "Destructive actions", isElevated: true),
        Entry(scope: .relayAdmin, label: "Administer relay", isElevated: true),
    ]

    /// The seven non-elevated device scopes.
    static let everyday: [ControllerScope] = entries.filter { !$0.isElevated && $0.scope.isDeviceScope }.map(\.scope)
    /// Every device scope; never `relay.admin`.
    static let owner: [ControllerScope] = ControllerScope.deviceScopes

    /// Shown wherever `relay.admin` appears read-only to a controller.
    static let relayAdminNote = "Managed in the browser admin"
    static let ownerNote = "Owner access includes terminal, updates, and destructive system actions."

    static func label(for scope: ControllerScope) -> String {
        entries.first { $0.scope == scope }?.label ?? scope.rawValue
    }

    static func isElevated(_ scope: ControllerScope) -> Bool {
        entries.first { $0.scope == scope }?.isElevated ?? false
    }
}
