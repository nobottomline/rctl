import Darwin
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
    static let knownEvents: [String] = labels.keys.sorted()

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
        guard let raw = entry.detail, !raw.isEmpty else { return false }
        // Fast reject: without backslash escapes, both key and value must appear
        // verbatim in the JSON text. Any escaped text falls through to full parsing.
        if !RelayAdminFormat.containsASCII(raw, "\\") {
            guard RelayAdminFormat.containsASCII(raw, "\"controller_id\""),
                  RelayAdminFormat.containsUTF8Substring(raw, controllerID) else {
                return false
            }
        }
        return detailValue(forKey: "controller_id", in: entry) == controllerID
    }

    /// The event was performed by this browser session.
    static func concernsSession(_ entry: RelayAdminAuditEntry, sessionID: String) -> Bool {
        entry.sessionID == sessionID || (entry.actorKind == .admin && entry.actorID == sessionID)
    }

    // MARK: Detail

    private static let hiddenSummaryKeys: Set<String> = [
        "controller_name",
        "session_id",
        "current_session_id",
        "retention_seconds",
    ]

    /// One line of event details: counts for history events, otherwise the
    /// detail values with long identifiers shortened. Names already shown
    /// elsewhere and session identifiers are left out.
    static func summary(for entry: RelayAdminAuditEntry) -> String {
        guard let raw = entry.detail, !raw.isEmpty else { return "" }
        if let pairs = parseFlatJSONObject(raw) {
            guard !pairs.isEmpty else { return "" }
            return formatSummary(event: entry.event, pairs: pairs)
        }
        let fields = entry.detailFields
        guard !fields.isEmpty else { return "" }
        return formatSummary(event: entry.event, fields: fields)
    }

    /// Reads one scalar field from `entry.detail`, avoiding `JSONSerialization`
    /// for simple flat JSON objects while preserving exact fallback semantics.
    static func detailValue(forKey targetKey: String, in entry: RelayAdminAuditEntry) -> String? {
        guard let raw = entry.detail, !raw.isEmpty else { return nil }
        if let pairs = parseFlatJSONObject(raw) {
            for (key, value) in pairs where key == targetKey {
                return value
            }
            return nil
        }
        return entry.detailFields[targetKey]
    }

    /// Extracts flat scalar fields from `entry.detail` using the fast UTF-8
    /// scanner when possible, falling back to `entry.detailFields` for escapes,
    /// floats, or nested JSON values.
    static func fastDetailFields(for entry: RelayAdminAuditEntry) -> [String: String] {
        guard let raw = entry.detail, !raw.isEmpty else { return [:] }
        if let pairs = parseFlatJSONObject(raw) {
            var dict: [String: String] = [:]
            dict.reserveCapacity(pairs.count)
            for (key, value) in pairs {
                dict[key] = value
            }
            return dict
        }
        return entry.detailFields
    }

    private static func formatSummary(event: String, pairs: [(key: String, value: String)]) -> String {
        func count(_ targetKey: String) -> Int {
            for (key, value) in pairs where key == targetKey {
                return Int(value) ?? 0
            }
            return 0
        }
        switch event {
        case "history_retention_applied":
            // The relay (retention.go) reports enrollment rows as "enrollments"; they are tokens to the user.
            return "\(RelayAdminFormat.plural(count("controllers"), "controller")) · \(RelayAdminFormat.plural(count("enrollments"), "token"))"
        case "controller_history_cleared":
            return RelayAdminFormat.plural(count("deleted"), "controller")
        case "admin_enrollment_history_cleared":
            return RelayAdminFormat.plural(count("deleted"), "token")
        default:
            var visible: [(key: String, value: String)] = []
            visible.reserveCapacity(pairs.count)
            for pair in pairs where !pair.value.isEmpty && !hiddenSummaryKeys.contains(pair.key) {
                visible.append(pair)
            }
            guard !visible.isEmpty else { return "" }
            if visible.count > 1 {
                visible.sort { $0.key < $1.key }
            }
            var result = ""
            for (index, pair) in visible.enumerated() {
                if index > 0 { result.append(" · ") }
                let formatted = pair.value.count > 20 ? RelayAdminFormat.shortID(pair.value, head: 10, tail: 4) : pair.value
                result.append(formatted)
            }
            return result
        }
    }

    private static func formatSummary(event: String, fields: [String: String]) -> String {
        func count(_ key: String) -> Int { Int(fields[key] ?? "") ?? 0 }
        switch event {
        case "history_retention_applied":
            return "\(RelayAdminFormat.plural(count("controllers"), "controller")) · \(RelayAdminFormat.plural(count("enrollments"), "token"))"
        case "controller_history_cleared":
            return RelayAdminFormat.plural(count("deleted"), "controller")
        case "admin_enrollment_history_cleared":
            return RelayAdminFormat.plural(count("deleted"), "token")
        default:
            return fields.keys.sorted().filter { !hiddenSummaryKeys.contains($0) }.compactMap { key in
                guard let value = fields[key], !value.isEmpty else { return nil }
                return value.count > 20 ? RelayAdminFormat.shortID(value, head: 10, tail: 4) : value
            }.joined(separator: " · ")
        }
    }

    /// Strict fast-path scanner for flat JSON objects containing unescaped
    /// strings, plain integers, booleans, and null. Returns `nil` to signal
    /// fallback to `JSONSerialization` on escapes, floats, nested structures,
    /// duplicate keys, or invalid syntax.
    private static func parseFlatJSONObject(_ raw: String) -> [(key: String, value: String)]? {
        let parsed: [(key: String, value: String)]?? = raw.utf8.withContiguousStorageIfAvailable { buffer in
            parseFlatJSONBytes(buffer)
        }
        if let parsed { return parsed }
        let bytes = Array(raw.utf8)
        return bytes.withUnsafeBufferPointer { parseFlatJSONBytes($0) }
    }

    private static func parseFlatJSONBytes(_ buf: UnsafeBufferPointer<UInt8>) -> [(key: String, value: String)]? {
        guard let base = buf.baseAddress else { return nil }
        let count = buf.count
        var i = 0

        @inline(__always)
        func skipWhitespace() {
            while i < count {
                let b = base[i]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                    i += 1
                } else {
                    break
                }
            }
        }

        /// Reads an unescaped JSON string (`"..."`). Uses `memchr` to jump straight
        /// to the closing quote and rejects backslash escapes or control characters.
        @inline(__always)
        func readPlainString() -> String? {
            guard i < count, base[i] == 0x22 else { return nil }
            let start = i + 1
            guard let closePtr = memchr(base.advanced(by: start), 0x22, count - start) else { return nil }
            let end = UnsafeRawPointer(base).distance(to: closePtr)
            let len = end - start
            if len > 0 {
                if memchr(base.advanced(by: start), 0x5C, len) != nil { return nil }
                var p = start
                while p < end {
                    if base[p] < 0x20 { return nil }
                    p += 1
                }
            }
            i = end + 1
            let slice = UnsafeBufferPointer(start: base.advanced(by: start), count: len)
            return String(decoding: slice, as: UTF8.self)
        }

        skipWhitespace()
        guard i < count, base[i] == 0x7B else { return nil } // '{'
        i += 1
        skipWhitespace()
        if i < count, base[i] == 0x7D { // '}'
            i += 1
            skipWhitespace()
            return i == count ? [] : nil
        }

        var pairs: [(key: String, value: String)] = []
        pairs.reserveCapacity(4)
        var nullKeys: [String] = []

        while true {
            skipWhitespace()
            guard let key = readPlainString() else { return nil }
            skipWhitespace()
            guard i < count, base[i] == 0x3A else { return nil } // ':'
            i += 1
            skipWhitespace()
            guard i < count else { return nil }

            let valueStart = base[i]
            let parsedValue: String?
            if valueStart == 0x22 { // string
                guard let str = readPlainString() else { return nil }
                parsedValue = str
            } else if valueStart == 0x74 { // true
                guard i + 4 <= count,
                      base[i + 1] == 0x72, base[i + 2] == 0x75, base[i + 3] == 0x65 else { return nil }
                i += 4
                parsedValue = "true"
            } else if valueStart == 0x66 { // false
                guard i + 5 <= count,
                      base[i + 1] == 0x61, base[i + 2] == 0x6C, base[i + 3] == 0x73, base[i + 4] == 0x65 else { return nil }
                i += 5
                parsedValue = "false"
            } else if valueStart == 0x6E { // null (dropped by detailFields)
                guard i + 4 <= count,
                      base[i + 1] == 0x75, base[i + 2] == 0x6C, base[i + 3] == 0x6C else { return nil }
                i += 4
                parsedValue = nil
            } else if valueStart == 0x2D || (valueStart >= 0x30 && valueStart <= 0x39) { // integer
                let start = i
                var isNegative = false
                if valueStart == 0x2D {
                    isNegative = true
                    i += 1
                    guard i < count else { return nil }
                }
                let firstDigit = base[i]
                if firstDigit == 0x30 {
                    if isNegative { return nil } // -0 -> let NSNumber decide
                    i += 1
                } else if firstDigit >= 0x31 && firstDigit <= 0x39 {
                    i += 1
                    while i < count, base[i] >= 0x30 && base[i] <= 0x39 {
                        i += 1
                    }
                } else {
                    return nil
                }
                // Any fractional/exponent suffix or huge integer falls back to NSNumber.
                let digitCount = i - start - (isNegative ? 1 : 0)
                if digitCount > 18 { return nil }
                if i < count {
                    let next = base[i]
                    if next == 0x2E || next == 0x65 || next == 0x45 || (next >= 0x30 && next <= 0x39) {
                        return nil
                    }
                }
                let slice = UnsafeBufferPointer(start: base.advanced(by: start), count: i - start)
                parsedValue = String(decoding: slice, as: UTF8.self)
            } else {
                // Nested object/array or unexpected token -> fallback.
                return nil
            }

            // Duplicate key falls back so collision semantics match JSONSerialization
            // (including a `null` before or after a scalar value).
            for existing in pairs where existing.key == key {
                return nil
            }
            for existing in nullKeys where existing == key {
                return nil
            }
            if let value = parsedValue {
                pairs.append((key: key, value: value))
            } else {
                nullKeys.append(key)
            }

            skipWhitespace()
            guard i < count else { return nil }
            let sep = base[i]
            if sep == 0x2C { // ','
                i += 1
                continue
            }
            if sep == 0x7D { // '}'
                i += 1
                skipWhitespace()
                return i == count ? pairs : nil
            }
            return nil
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

    private static let entriesByScope: [ControllerScope: Entry] = Dictionary(
        uniqueKeysWithValues: entries.map { ($0.scope, $0) }
    )

    static func label(for scope: ControllerScope) -> String {
        entriesByScope[scope]?.label ?? scope.rawValue
    }

    static func isElevated(_ scope: ControllerScope) -> Bool {
        entriesByScope[scope]?.isElevated ?? false
    }
}
