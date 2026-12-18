import Foundation
import RctlClient

/// Time windows for local activity filtering.
enum RelayAdminActivityTimeRange: String, CaseIterable, Equatable, Sendable {
    case all
    case lastHour
    case last24Hours
    case last7Days
    case last30Days

    var title: String {
        switch self {
        case .all: "All time"
        case .lastHour: "Last hour"
        case .last24Hours: "Last 24 hours"
        case .last7Days: "Last 7 days"
        case .last30Days: "Last 30 days"
        }
    }

    var seconds: TimeInterval? {
        switch self {
        case .all: nil
        case .lastHour: 3_600
        case .last24Hours: 86_400
        case .last7Days: 604_800
        case .last30Days: 2_592_000
        }
    }
}

/// Active local filters over the loaded audit pages.
struct RelayAdminActivityFilter: Equatable, Sendable {
    var query: String = ""
    /// Raw event code, or nil for all events.
    var event: String?
    /// `RelayAdminActor.key`, or nil for everyone.
    var actorKey: String?
    var timeRange: RelayAdminActivityTimeRange = .all

    var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isActive: Bool {
        !trimmedQuery.isEmpty || event != nil || actorKey != nil || timeRange != .all
    }
}

/// Curated Lucide glyphs for audit events and detail summaries that extend
/// `RelayAdminActivityFormat`.
enum RelayAdminActivityPresentation {
    /// Lucide glyph matching the browser admin's event categories using the
    /// bundled `RCIconGlyph` set.
    static func glyph(for event: String) -> RCIconGlyph {
        switch event {
        case "admin_login_succeeded": .arrowRightToLine
        case "admin_login_failed", "admin_device_package_failed", "admin_device_package_download_interrupted",
             "device_auth_failed", "device_protocol_rejected": .triangleAlert
        case "admin_logout", "admin_session_revoked", "admin_other_sessions_revoked", "admin_all_sessions_revoked": .logOut
        case "admin_device_approved", "controller_permissions_changed", "device_secret_authenticated",
             "guest_permissions_changed": .shieldCheck
        case "admin_device_revoked", "admin_enrollment_revoked", "controller_pairing_revoked",
             "controller_revoked", "controller_self_revoked", "guest_access_revoked": .octagonX
        case "admin_device_deleted", "admin_enrollment_deleted", "admin_enrollment_history_cleared",
             "controller_deleted", "controller_history_cleared", "guest_grant_deleted": .trash2
        case "admin_device_update_started", "admin_host_update_request": .download
        case "admin_device_package_created": .layers
        case "admin_device_local_access_changed": .network
        case "admin_device_respring_requested": .rotateCw
        case "admin_enrollment_created": .plus
        case "controller_pairing_created": .qrCode
        case "controller_paired", "controller_client_updated": .smartphone
        case "controller_access_refreshed": .refreshCw
        case "controller_renamed": .pencil
        case "device_connected": .plugZap
        case "device_disconnected": .power
        case "device_enrollment_claimed": .keyRound
        case "webrtc_signal_open": .radioTower
        case "history_retention_applied", "guest_history_retention_applied": .history
        case "guest_grant_created", "guest_invitation_claimed": .link
        case "guest_session_opened": .users
        case "guest_session_closed": .user
        default: .history
        }
    }

    static func tileTone(for tone: RelayAdminTone) -> RCIconTile.Tone {
        switch tone {
        case .positive: .success
        case .danger: .danger
        case .signal: .accent
        case .muted: .neutral
        }
    }

    /// One-line detail summary. Handles both the real relay's `enrollments` key
    /// and the demo relay's `tokens` key on `history_retention_applied`.
    static func summary(for entry: RelayAdminAuditEntry) -> String {
        if entry.event == "history_retention_applied" {
            let fields = entry.detailFields
            let controllers = Int(fields["controllers"] ?? "") ?? 0
            let tokens = Int(fields["enrollments"] ?? fields["tokens"] ?? "") ?? 0
            return "\(RelayAdminFormat.plural(controllers, "controller")) · \(RelayAdminFormat.plural(tokens, "token"))"
        }
        if entry.event == "guest_history_retention_applied" {
            let grants = Int(entry.detailFields["grants"] ?? "") ?? 0
            return RelayAdminFormat.plural(grants, "guest grant")
        }
        return RelayAdminActivityFormat.summary(for: entry)
    }

    /// Human-readable label for a detail JSON key (`device_id` -> `Device ID`).
    static func detailKeyLabel(_ key: String) -> String {
        switch key {
        case "id": return "ID"
        case "ip": return "IP address"
        case "ua", "user_agent": return "User agent"
        case "url": return "URL"
        default: break
        }
        let tokens = key.split(whereSeparator: { $0 == "_" || $0 == "-" }).map(String.init)
        guard !tokens.isEmpty else { return key }
        let acronyms: Set<String> = ["id", "ip", "url", "utc", "lan", "webrtc", "turn", "qr"]
        return tokens.enumerated().map { index, token in
            let lower = token.lowercased()
            if acronyms.contains(lower) {
                return lower == "webrtc" ? "WebRTC" : lower.uppercased()
            }
            if index == 0 {
                return lower.prefix(1).uppercased() + lower.dropFirst()
            }
            return lower
        }.joined(separator: " ")
    }

    /// Extracts every key/value pair from `entry.detail`, preserving arrays and
    /// nested objects as compact JSON strings instead of dropping them.
    static func allDetailPairs(for entry: RelayAdminAuditEntry) -> [(key: String, value: String)] {
        guard let raw = entry.detail, !raw.isEmpty, let data = raw.data(using: .utf8) else { return [] }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [("detail", raw)]
        }
        return object.keys.sorted().compactMap { key in
            guard let rawValue = object[key] else { return nil }
            let formatted = formatDetailValue(rawValue)
            guard !formatted.isEmpty else { return nil }
            return (key: key, value: formatted)
        }
    }

    private static func formatDetailValue(_ value: Any) -> String {
        switch value {
        case let string as String:
            return string
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return number.boolValue ? "true" : "false"
            }
            return number.stringValue
        case let array as [String]:
            return array.joined(separator: ", ")
        case is NSNull:
            return ""
        default:
            if JSONSerialization.isValidJSONObject(value),
               let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) {
                return String(decoding: data, as: UTF8.self)
            }
            return String(describing: value)
        }
    }

    static func isMonospacedDetail(key: String, value: String) -> Bool {
        let lowerKey = key.lowercased()
        if lowerKey.hasSuffix("_id") || lowerKey == "id" || lowerKey.hasSuffix("_ip") || lowerKey == "ip"
            || lowerKey == "version" || lowerKey == "target" || lowerKey == "architecture"
            || lowerKey == "path" || lowerKey == "method" || lowerKey == "url" {
            return true
        }
        return !value.contains(" ") && value.count >= 12
    }
}

/// Pure view state for the Activity screen: filter menu options, filtered feed
/// rows, status counts, and empty states.
struct RelayAdminActivityViewState: Equatable, Sendable {
    struct EventOption: Equatable, Sendable {
        let event: String
        let label: String
    }

    struct ActorOption: Equatable, Sendable {
        let key: String
        let kind: RelayAdminActor.Kind
        /// Display label with " · signed out" or " · deleted" when no longer live.
        let menuLabel: String
        /// Clean label for the filter chip.
        let chipLabel: String
        let hint: String?
        let isLive: Bool
    }

    struct Row: Identifiable, Hashable, Sendable {
        let id: Int64
        let event: String
        let label: String
        let actorKey: String?
        let actorKind: RelayAdminActor.Kind?
        let actorLabel: String?
        let summaryAndIP: String
        let relativeTime: String
        let glyph: RCIconGlyph
        let tone: RelayAdminTone

        /// Places relative time (and actor when present) in the protected
        /// leading detail slot so every row keeps a uniform height and never
        /// alternates between inline and stacked trailing captions in
        /// `RCCollectionList`.
        var detailLine: String? {
            let parts: [String] = if let actorLabel, !actorLabel.isEmpty, actorKind != .system {
                [relativeTime, actorLabel]
            } else {
                [relativeTime]
            }
            let joined = parts.filter { !$0.isEmpty }.joined(separator: " · ")
            return joined.isEmpty ? nil : joined
        }

        var detailAccessory: String? {
            summaryAndIP.isEmpty ? nil : summaryAndIP
        }

        var canFilterByActor: Bool {
            guard let actorKey, !actorKey.isEmpty, let actorKind else { return false }
            return actorKind != .system
        }
    }

    enum EmptyState: Equatable, Sendable {
        case noEvents
        case noMatches(loadedCount: Int, hasMore: Bool)

        var title: String {
            switch self {
            case .noEvents: "No activity recorded yet."
            case .noMatches: "No activity matches these filters."
            }
        }

        var message: String {
            switch self {
            case .noEvents:
                return "Administrative actions and connections appear here."
            case let .noMatches(loadedCount, hasMore):
                if hasMore {
                    return "Searched \(RelayAdminFormat.plural(loadedCount, "loaded event")). Clear filters or load older events."
                }
                return "Try broadening your search or clearing the active filters."
            }
        }
    }

    let totalLoadedCount: Int
    let filteredCount: Int
    let hasMore: Bool
    let isLoadingMore: Bool
    let filtersActive: Bool
    let eventChipTitle: String
    let actorChipTitle: String
    let timeChipTitle: String
    let eventOptions: [EventOption]
    let adminActorOptions: [ActorOption]
    let controllerActorOptions: [ActorOption]
    let guestActorOptions: [ActorOption]
    let rows: [Row]
    /// Summary line under the filter bar ("Showing 3 of 100 loaded events").
    let statusLine: String
    /// True when "Load older events" should appear beside the status line.
    let offersLoadOlderButton: Bool
    let emptyState: EmptyState?

    init(
        entries: [RelayAdminAuditEntry],
        hasMore: Bool,
        isLoadingMore: Bool,
        filter: RelayAdminActivityFilter,
        sessions: [RelayAdminBrowserSession],
        controllers: [RelayAdminController],
        now: Date,
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) {
        let context = RelayAdminActivityFormat.Context(sessions: sessions, controllers: controllers)
        totalLoadedCount = entries.count
        self.hasMore = hasMore
        self.isLoadingMore = isLoadingMore
        filtersActive = filter.isActive

        var eventLabelsByKey: [String: String] = [:]
        var adminsByKey: [String: ActorOption] = [:]
        var controllersByKey: [String: ActorOption] = [:]
        var guestsByKey: [String: ActorOption] = [:]

        for entry in entries {
            if eventLabelsByKey[entry.event] == nil {
                eventLabelsByKey[entry.event] = RelayAdminActivityFormat.label(for: entry.event)
            }
            if let actor = RelayAdminActivityFormat.actor(for: entry, context: context), actor.kind != .system {
                switch actor.kind {
                case .admin where adminsByKey[actor.key] == nil:
                    let menuLabel = actor.isLive ? actor.label : "\(actor.label) · signed out"
                    adminsByKey[actor.key] = ActorOption(
                        key: actor.key,
                        kind: .admin,
                        menuLabel: menuLabel,
                        chipLabel: actor.label,
                        hint: actor.detail.isEmpty ? nil : actor.detail,
                        isLive: actor.isLive
                    )
                case .controller where controllersByKey[actor.key] == nil:
                    let menuLabel = actor.isLive ? actor.label : "\(actor.label) · deleted"
                    controllersByKey[actor.key] = ActorOption(
                        key: actor.key,
                        kind: .controller,
                        menuLabel: menuLabel,
                        chipLabel: actor.label,
                        hint: actor.detail.isEmpty ? nil : actor.detail,
                        isLive: actor.isLive
                    )
                case .guest where guestsByKey[actor.key] == nil:
                    guestsByKey[actor.key] = ActorOption(
                        key: actor.key,
                        kind: .guest,
                        menuLabel: actor.label,
                        chipLabel: actor.label,
                        hint: actor.detail.isEmpty ? nil : actor.detail,
                        isLive: actor.isLive
                    )
                default:
                    break
                }
            }
        }

        eventOptions = eventLabelsByKey
            .map { EventOption(event: $0.key, label: $0.value) }
            .sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }

        func sortActors(_ values: Dictionary<String, ActorOption>.Values) -> [ActorOption] {
            values.sorted { lhs, rhs in
                if lhs.isLive != rhs.isLive { return lhs.isLive && !rhs.isLive }
                return lhs.menuLabel.localizedCaseInsensitiveCompare(rhs.menuLabel) == .orderedAscending
            }
        }
        adminActorOptions = sortActors(adminsByKey.values)
        controllerActorOptions = sortActors(controllersByKey.values)
        guestActorOptions = sortActors(guestsByKey.values)

        let queryLower = filter.trimmedQuery.lowercased()
        let cutoff: Int64? = filter.timeRange.seconds.map { Int64(now.timeIntervalSince1970 - $0) }

        var builtRows: [Row] = []
        builtRows.reserveCapacity(entries.count)
        for entry in entries {
            if let selectedEvent = filter.event, entry.event != selectedEvent { continue }
            if let cutoff, entry.timestamp < cutoff { continue }
            let actor = RelayAdminActivityFormat.actor(for: entry, context: context)
            if let selectedActor = filter.actorKey, actor?.key != selectedActor { continue }
            let label = eventLabelsByKey[entry.event] ?? RelayAdminActivityFormat.label(for: entry.event)
            if !queryLower.isEmpty {
                let haystack = "\(label) \(entry.ip) \(entry.detail ?? "") \(actor?.label ?? "") \(actor?.detail ?? "")".lowercased()
                if !haystack.contains(queryLower) { continue }
            }
            let summary = RelayAdminActivityPresentation.summary(for: entry)
            let summaryAndIP = [summary, entry.ip].filter { !$0.isEmpty }.joined(separator: " · ")
            builtRows.append(Row(
                id: entry.id,
                event: entry.event,
                label: label,
                actorKey: actor?.key,
                actorKind: actor?.kind,
                actorLabel: actor?.label,
                summaryAndIP: summaryAndIP,
                relativeTime: RelayAdminFormat.relative(entry.timestamp, now: now, locale: locale, timeZone: timeZone),
                glyph: RelayAdminActivityPresentation.glyph(for: entry.event),
                tone: RelayAdminActivityFormat.tone(for: entry.event)
            ))
        }

        rows = builtRows
        filteredCount = builtRows.count

        if let selectedEvent = filter.event {
            eventChipTitle = eventLabelsByKey[selectedEvent] ?? RelayAdminActivityFormat.label(for: selectedEvent)
        } else {
            eventChipTitle = "All events"
        }

        if let selectedActor = filter.actorKey {
            let matched = adminsByKey[selectedActor] ?? controllersByKey[selectedActor] ?? guestsByKey[selectedActor]
            actorChipTitle = matched?.chipLabel ?? RelayAdminFormat.shortID(selectedActor)
        } else {
            actorChipTitle = "Everyone"
        }

        timeChipTitle = filter.timeRange.title

        if entries.isEmpty {
            emptyState = .noEvents
        } else if builtRows.isEmpty {
            emptyState = .noMatches(loadedCount: entries.count, hasMore: hasMore)
        } else {
            emptyState = nil
        }

        let hidesRows = filter.isActive && builtRows.count < entries.count
        if hidesRows || filter.isActive {
            statusLine = "Showing \(builtRows.count) of \(entries.count) loaded \(entries.count == 1 ? "event" : "events")"
            offersLoadOlderButton = hasMore
        } else if hasMore {
            statusLine = "\(RelayAdminFormat.plural(entries.count, "loaded event")) · scroll for older"
            offersLoadOlderButton = false
        } else {
            statusLine = RelayAdminFormat.plural(entries.count, "event")
            offersLoadOlderButton = false
        }
    }
}

/// Pure view state for the Activity Event Detail sheet.
struct RelayAdminActivityDetailState: Equatable, Sendable {
    struct Field: Equatable, Sendable {
        let id: String
        let label: String
        let value: String?
        let isMonospaced: Bool
        let isCopyable: Bool
        /// Long values wrap onto multiple lines at all text sizes while staying copyable.
        let wrapsValue: Bool
    }

    let id: Int64
    let title: String
    let subtitle: String
    let glyph: RCIconGlyph
    let tone: RelayAdminTone
    let eventFields: [Field]
    let actorFields: [Field]
    let detailFields: [Field]
    let filterableActorKey: String?
    let filterableActorLabel: String?

    init(
        entry: RelayAdminAuditEntry,
        sessions: [RelayAdminBrowserSession],
        controllers: [RelayAdminController],
        now: Date,
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) {
        id = entry.id
        title = RelayAdminActivityFormat.label(for: entry.event)
        let absoluteTime = RelayAdminFormat.absolute(entry.timestamp, locale: locale, timeZone: timeZone)
        let relativeTime = RelayAdminFormat.relative(entry.timestamp, now: now, locale: locale, timeZone: timeZone)
        subtitle = absoluteTime == RelayAdminFormat.missing ? relativeTime : "\(absoluteTime) · \(relativeTime)"
        glyph = RelayAdminActivityPresentation.glyph(for: entry.event)
        tone = RelayAdminActivityFormat.tone(for: entry.event)

        let requestText = [entry.method, entry.path].filter { !$0.isEmpty }.joined(separator: " ")
        eventFields = [
            Field(id: "time", label: "Time", value: absoluteTime, isMonospaced: false, isCopyable: false, wrapsValue: false),
            Field(id: "ip", label: "IP address", value: entry.ip.isEmpty ? nil : entry.ip, isMonospaced: true, isCopyable: !entry.ip.isEmpty, wrapsValue: false),
            Field(
                id: "request",
                label: "Request",
                value: requestText.isEmpty ? nil : requestText,
                isMonospaced: true,
                isCopyable: !requestText.isEmpty,
                wrapsValue: requestText.count > 34
            ),
        ]

        let context = RelayAdminActivityFormat.Context(sessions: sessions, controllers: controllers)
        let actor = RelayAdminActivityFormat.actor(for: entry, context: context)
        let rawActorID = entry.actorID ?? entry.sessionID
        var builtActorFields: [Field] = []
        if let actor {
            builtActorFields.append(Field(id: "actor-kind", label: "Kind", value: Self.actorKindLabel(actor.kind), isMonospaced: false, isCopyable: false, wrapsValue: false))
            let statusSuffix: String? = switch actor.kind {
            case .admin where !actor.isLive: " (signed out)"
            case .controller where !actor.isLive: " (deleted)"
            default: nil
            }
            let actorDisplay = actor.label + (statusSuffix ?? "")
            builtActorFields.append(Field(id: "actor-label", label: "Actor", value: actorDisplay, isMonospaced: false, isCopyable: false, wrapsValue: actorDisplay.count > 36))
            if let rawActorID, !rawActorID.isEmpty, actor.kind != .system {
                builtActorFields.append(Field(id: "actor-id", label: "Actor ID", value: rawActorID, isMonospaced: true, isCopyable: true, wrapsValue: rawActorID.count > 34))
            }
            if actor.kind != .system {
                filterableActorKey = actor.key
                filterableActorLabel = actor.label
            } else {
                filterableActorKey = nil
                filterableActorLabel = nil
            }
        } else if let kind = entry.actorKind {
            builtActorFields.append(Field(id: "actor-kind", label: "Kind", value: Self.rawActorKindLabel(kind), isMonospaced: false, isCopyable: false, wrapsValue: false))
            if let label = entry.actorLabel, !label.isEmpty {
                builtActorFields.append(Field(id: "actor-label", label: "Actor", value: label, isMonospaced: false, isCopyable: false, wrapsValue: label.count > 36))
            }
            if let rawActorID, !rawActorID.isEmpty {
                builtActorFields.append(Field(id: "actor-id", label: "Actor ID", value: rawActorID, isMonospaced: true, isCopyable: true, wrapsValue: rawActorID.count > 34))
            }
            filterableActorKey = nil
            filterableActorLabel = nil
        } else {
            filterableActorKey = nil
            filterableActorLabel = nil
        }
        actorFields = builtActorFields

        let pairs = RelayAdminActivityPresentation.allDetailPairs(for: entry)
        detailFields = pairs.map { pair in
            let mono = RelayAdminActivityPresentation.isMonospacedDetail(key: pair.key, value: pair.value)
            let wraps = pair.value.count > 34 || pair.value.contains("\n")
            return Field(
                id: "detail-\(pair.key)",
                label: RelayAdminActivityPresentation.detailKeyLabel(pair.key),
                value: pair.value,
                isMonospaced: mono,
                isCopyable: true,
                wrapsValue: wraps
            )
        }
    }

    private static func actorKindLabel(_ kind: RelayAdminActor.Kind) -> String {
        switch kind {
        case .admin: "Browser admin"
        case .controller: "Controller"
        case .guest: "Guest"
        case .system: "Relay (automatic)"
        }
    }

    private static func rawActorKindLabel(_ kind: RelayAdminActorKind) -> String {
        switch kind {
        case .admin: "Browser admin"
        case .controller: "Controller"
        case .device: "Device"
        case .system: "Relay (automatic)"
        case .guest: "Guest"
        case let .unrecognized(value): RelayAdminFormat.humanize(value)
        }
    }
}
