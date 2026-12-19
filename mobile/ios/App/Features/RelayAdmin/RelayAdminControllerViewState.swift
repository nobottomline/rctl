import Foundation
import RctlClient

// Display values for the Controllers area: the list, one controller's
// detail, menus and confirmations. Pure functions of the relay's records and
// `now`, so every rule is unit-tested without UIKit.

/// Commands available for one controller. The order is the menu order.
enum RelayAdminControllerAction: Equatable, Sendable {
    case viewDetails
    case editPermissions
    case rename
    /// Admin revoke for any controller except this phone.
    case revoke
    /// This phone's own record: the app's self-revoke flow, which also removes
    /// the profile and keys from the phone. Never the admin revoke route.
    case disconnectThisPhone
    case delete

    var title: String {
        switch self {
        case .viewDetails: "View details"
        case .editPermissions: "Permissions"
        case .rename: "Rename"
        case .revoke: "Revoke access"
        case .disconnectThisPhone: "Disconnect this phone"
        case .delete: "Delete from history"
        }
    }

    var isDestructive: Bool {
        switch self {
        case .revoke, .disconnectThisPhone, .delete: true
        case .viewDetails, .editPermissions, .rename: false
        }
    }

    /// Row menu: details, then the commands for the record's state.
    static func menu(for controller: RelayAdminController, isCurrent: Bool) -> [RelayAdminControllerAction] {
        guard controller.isActive else { return [.viewDetails, .delete] }
        return [.viewDetails, .rename, isCurrent ? .disconnectThisPhone : .revoke]
    }

    /// Detail screen commands. Permissions stays listed (disabled) without a
    /// revision so the reason can be explained.
    static func detail(for controller: RelayAdminController, isCurrent: Bool) -> [RelayAdminControllerAction] {
        guard controller.isActive else { return [.delete] }
        return [.editPermissions, .rename, isCurrent ? .disconnectThisPhone : .revoke]
    }

    /// Permission edits need the relay's compare-and-swap revision; without it
    /// a save could overwrite a change made elsewhere.
    static func canEditPermissions(_ controller: RelayAdminController) -> Bool {
        controller.isActive && controller.authorizationRevision != nil
    }
}

/// Presence or record state shown as a badge, always with text.
struct RelayAdminControllerBadge: Equatable, Sendable {
    let text: String
    let tone: RelayAdminTone
}

/// One controller in the list.
struct RelayAdminControllerRow: Equatable, Sendable {
    let id: String
    let title: String
    /// Model and system, or the platform when no profile was reported.
    let detail: String
    /// Permissions, last request and open sessions. Gives way first when space is short.
    let meta: String
    let isTablet: Bool
    let isActive: Bool
    let isCurrent: Bool
    let badge: RelayAdminControllerBadge
    let actions: [RelayAdminControllerAction]
}

enum RelayAdminControllerSegment: Int, CaseIterable, Sendable {
    case authorized
    case revoked
}

/// The Controllers section from the relay's list.
struct RelayAdminControllersListState: Equatable, Sendable {
    let authorized: [RelayAdminControllerRow]
    let revoked: [RelayAdminControllerRow]
    /// "3 authorized · 2 online"
    let summary: String

    init(controllers: [RelayAdminController], currentControllerID: String?, now: Date) {
        let rows = controllers.map {
            RelayAdminControllerFormat.row(for: $0, isCurrent: $0.id == currentControllerID, now: now)
        }
        authorized = rows.filter(\.isActive)
        revoked = rows.filter { !$0.isActive }
        let online = controllers.filter { $0.isActive && $0.presence == .online }.count
        summary = "\(authorized.count) authorized · \(online) online"
    }

    func rows(for segment: RelayAdminControllerSegment) -> [RelayAdminControllerRow] {
        segment == .authorized ? authorized : revoked
    }

    func segmentTitle(_ segment: RelayAdminControllerSegment) -> String {
        switch segment {
        case .authorized: "Authorized \(authorized.count)"
        case .revoked: "Revoked \(revoked.count)"
        }
    }

    /// Opens on Revoked only when nothing is authorized but history exists.
    var initialSegment: RelayAdminControllerSegment {
        authorized.isEmpty && !revoked.isEmpty ? .revoked : .authorized
    }

    func emptyMessage(for segment: RelayAdminControllerSegment) -> String? {
        guard rows(for: segment).isEmpty else { return nil }
        return switch segment {
        case .authorized: "No authorized controllers. Revoked ones are kept under Revoked."
        case .revoked: "No revoked controllers."
        }
    }

    /// Shown under Revoked. `retentionSeconds` is the relay's history window (0 keeps history).
    static func revokedFootnote(retentionSeconds: Int64?) -> String {
        let cleared = (retentionSeconds ?? 0) > 0
            ? " and are cleared automatically after \(RelayAdminFormat.durationWords(retentionSeconds))"
            : ""
        return "Revoked controllers keep no access; they stay here for reference\(cleared). Activity history is never affected."
    }

    static let presenceExplanation =
        "Online means a foreground heartbeat within 90 seconds. Closing the app or switching relays expires this status; it does not revoke access."
    static let sessionsExplanation =
        "Open sessions are signaling sessions. They do not prove that video is flowing or that someone is using the device."
}

/// Shared wording for controller records.
enum RelayAdminControllerFormat {
    static func row(for controller: RelayAdminController, isCurrent: Bool, now: Date) -> RelayAdminControllerRow {
        RelayAdminControllerRow(
            id: controller.id,
            title: controller.name,
            detail: deviceLine(controller),
            meta: meta(controller, now: now),
            isTablet: isTablet(controller),
            isActive: controller.isActive,
            isCurrent: isCurrent,
            badge: isCurrent && controller.isActive ? currentBadge(controller) : badge(controller),
            actions: RelayAdminControllerAction.menu(for: controller, isCurrent: isCurrent)
        )
    }

    /// "Online", "Offline", "Presence unknown" or "Revoked".
    static func badge(_ controller: RelayAdminController) -> RelayAdminControllerBadge {
        guard controller.isActive else { return RelayAdminControllerBadge(text: "Revoked", tone: .danger) }
        return switch controller.presence {
        case .online: RelayAdminControllerBadge(text: "Online", tone: .positive)
        case .offline: RelayAdminControllerBadge(text: "Offline", tone: .muted)
        default: RelayAdminControllerBadge(text: "Presence unknown", tone: .muted)
        }
    }

    /// This phone is plainly in use while its owner looks at the list, so its
    /// own row says which record it is instead of repeating "Online".
    static func currentBadge(_ controller: RelayAdminController) -> RelayAdminControllerBadge {
        RelayAdminControllerBadge(text: isTablet(controller) ? "This iPad" : "This iPhone", tone: .signal)
    }

    static func isTablet(_ controller: RelayAdminController) -> Bool {
        controller.client?.idiom == "pad"
    }

    /// "iOS", "Android", or the relay's value as given.
    static func platformName(_ platform: String) -> String {
        switch platform.lowercased() {
        case "": "Unknown platform"
        case "ios": "iOS"
        case "ipados": "iPadOS"
        case "android": "Android"
        default: platform.uppercased()
        }
    }

    /// "iPhone 15 Pro · iOS 18.2", or "iOS · profile not reported yet".
    static func deviceLine(_ controller: RelayAdminController) -> String {
        guard let client = controller.client else {
            return "\(platformName(controller.platform)) · profile not reported yet"
        }
        let model = nonEmpty(client.modelName) ?? nonEmpty(client.model)
        let system = [nonEmpty(client.systemName), nonEmpty(client.systemVersion)].compactMap { $0 }.joined(separator: " ")
        let parts = [model, system.isEmpty ? nil : system].compactMap { $0 }
        return parts.isEmpty ? platformName(controller.platform) : parts.joined(separator: " · ")
    }

    /// "10 permissions · seen 5m ago · 1 open session" or "1 permission · revoked 19d ago".
    static func meta(_ controller: RelayAdminController, now: Date) -> String {
        var parts = [RelayAdminFormat.plural(permissionCount(controller), "permission")]
        if controller.isActive {
            parts.append(controller.lastSeenAt.map { "seen \(RelayAdminFormat.relative($0, now: now))" } ?? "not seen yet")
            if controller.openSessions > 0 {
                parts.append(RelayAdminFormat.plural(controller.openSessions, "open session"))
            }
        } else if let revokedAt = controller.revokedAt {
            parts.append("revoked \(RelayAdminFormat.relative(revokedAt, now: now))")
        }
        return parts.joined(separator: " · ")
    }

    /// Every scope the relay reported, including ones this build does not name.
    static func permissionCount(_ controller: RelayAdminController) -> Int {
        controller.scopes.count + controller.unrecognizedScopes.count
    }

    static func nonEmpty(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }
}

// MARK: - Confirmations and feedback

/// Copy for controller commands, matching the browser admin's wording.
enum RelayAdminControllerCopy {
    static func revokeConfirmation(name: String) -> AdminConfirmation {
        AdminConfirmation(
            title: "Revoke controller access?",
            message: "“\(name)” will be signed out immediately and must be paired again to regain access. It stays listed under Revoked until you delete it.",
            actionTitle: "Revoke access", glyph: .logOut
        )
    }

    static func revoked(name: String) -> AdminToast { AdminToast(title: "\(name) access revoked") }

    /// A device that has not confirmed the disconnect gets the same warning as
    /// for guests. A relay that does not report it gets the plain message.
    static func revoked(name: String, result: RelayAdminControllerRevocation) -> AdminToast {
        result.disconnectConfirmed == false ? accessBlocked : revoked(name: name)
    }

    static func deleteConfirmation(name: String) -> AdminConfirmation {
        AdminConfirmation(
            title: "Delete controller from history?",
            message: "“\(name)” is already revoked. Deleting removes its record and reported device profile from this list. Activity history keeps its events.",
            actionTitle: "Delete", glyph: .trash2
        )
    }

    static func deleted(name: String) -> AdminToast { AdminToast(title: "\(name) removed from history") }

    static func clearHistoryConfirmation(count: Int) -> AdminConfirmation {
        AdminConfirmation(
            title: "Clear revoked controllers?",
            message: "\(RelayAdminFormat.plural(count, "revoked controller")) will be removed from this list. Authorized controllers and the activity history are not affected.",
            actionTitle: "Clear history", glyph: .trash2
        )
    }

    static func historyCleared(count: Int) -> AdminToast {
        AdminToast(title: "Removed \(RelayAdminFormat.plural(count, "revoked controller"))")
    }

    /// Same consequences as deleting the relay from the device list: the
    /// relay revokes this controller, then the phone forgets the profile.
    static func disconnectConfirmation(name: String) -> AdminConfirmation {
        AdminConfirmation(
            title: "Disconnect this phone?",
            message: "The relay revokes “\(name)” (this phone) and closes its sessions, then the profile and its keys are removed from this phone. Other relays and saved local devices are not affected.",
            actionTitle: "Revoke and delete", glyph: .logOut
        )
    }

    static let renamed = AdminToast(title: "Controller renamed")
    static let permissionsSaved = AdminToast(title: "Permissions saved. Previous sessions are closing.")

    static func permissionsSaved(_ result: RelayAdminControllerPermissions) -> AdminToast {
        guard result.changed else { return AdminToast(title: RelayAdminGuestCopy.unchanged, tone: .info) }
        switch result.disconnectConfirmed {
        case true?: return AdminToast(title: "Permissions saved", message: "Previous sessions closed.")
        case false?: return accessBlocked
        case nil: return permissionsSaved
        }
    }

    static let accessBlocked = AdminToast(title: "Access blocked", message: RelayAdminGuestCopy.disconnectUnconfirmed, tone: .warning)
}

// MARK: - Detail

/// One labeled value in a detail group.
struct RelayAdminControllerFact: Equatable, Sendable {
    let label: String
    let value: String
    var isMonospaced = false
    /// Copies `copyValue` (or `value`) as a local-only, expiring item.
    var isCopyable = false
    var copyValue: String?
    var tone: Tone = .primary

    enum Tone: Equatable, Sendable { case primary, secondary, danger }
}

/// A permission as shown on the detail screen.
struct RelayAdminControllerPermissionChip: Equatable, Sendable {
    let id: String
    let label: String
    let isElevated: Bool
    /// A scope this build does not know; shown as the relay sent it.
    let isUnrecognized: Bool
}

/// An audit event that concerns one controller.
struct RelayAdminControllerActivityRow: Equatable, Sendable {
    let id: Int64
    let title: String
    /// "by admin", "by Field iPad", "automatic".
    let actor: String
    let time: String
    let tone: RelayAdminTone
}

/// Everything the controller detail shows, from the relay's record.
struct RelayAdminControllerDetailState: Equatable, Sendable {
    let name: String
    let deviceLine: String
    let badges: [RelayAdminControllerBadge]
    let isTablet: Bool
    let access: [RelayAdminControllerFact]
    let permissions: [RelayAdminControllerPermissionChip]
    /// nil when the controller has not reported a profile.
    let device: [RelayAdminControllerFact]?
    let deviceReported: String?
    let capabilities: [String]
    let condition: [RelayAdminControllerFact]?
    let conditionCaption: String?
    let network: [RelayAdminControllerFact]
    let identity: [RelayAdminControllerFact]
    let actions: [RelayAdminControllerAction]
    let canEditPermissions: Bool
    /// Why Permissions is disabled, when it is.
    let permissionsNote: String?

    static let activityLimit = 8
    static let recentTelemetryWindow: Int64 = 90

    init(controller: RelayAdminController, isCurrent: Bool, now: Date, locale: Locale = .current, timeZone: TimeZone = .current) {
        func absolute(_ seconds: Int64?) -> String {
            RelayAdminFormat.absolute(seconds, locale: locale, timeZone: timeZone)
        }
        func relative(_ seconds: Int64?) -> String {
            RelayAdminFormat.relative(seconds, now: now, locale: locale, timeZone: timeZone)
        }
        name = controller.name
        deviceLine = RelayAdminControllerFormat.deviceLine(controller)
        isTablet = RelayAdminControllerFormat.isTablet(controller)
        var badges = [controller.isActive ? RelayAdminControllerBadge(text: "Authorized", tone: .positive)
            : RelayAdminControllerBadge(text: "Revoked", tone: .danger)]
        if controller.isActive { badges.append(RelayAdminControllerFormat.badge(controller)) }
        if isCurrent { badges.append(RelayAdminControllerFormat.currentBadge(controller)) }
        self.badges = badges

        var access = [
            RelayAdminControllerFact(label: "Paired", value: absolute(controller.createdAt)),
            RelayAdminControllerFact(label: "Last request", value: controller.lastSeenAt.map { relative($0) } ?? "never"),
        ]
        if controller.isActive {
            access.append(RelayAdminControllerFact(label: "Foreground heartbeat", value: controller.heartbeatAt.map { relative($0) } ?? "not yet"))
            access.append(RelayAdminControllerFact(label: "Open control sessions", value: String(controller.openSessions)))
        } else {
            access.append(RelayAdminControllerFact(label: "Revoked", value: absolute(controller.revokedAt)))
        }
        self.access = access

        permissions = Self.permissionChips(scopes: controller.scopes, unrecognized: controller.unrecognizedScopes)

        if let client = controller.client {
            device = Self.deviceFacts(client)
            deviceReported = controller.clientUpdatedAt.map { "Reported \(relative($0))" }
            capabilities = client.capabilities
        } else {
            device = nil
            deviceReported = nil
            capabilities = []
        }

        if let telemetry = controller.telemetry {
            condition = Self.conditionFacts(telemetry)
            let age = controller.telemetryUpdatedAt.map { Int64(now.timeIntervalSince1970) - $0 }
            let recent = controller.presence == .online && (age.map { $0 <= Self.recentTelemetryWindow } ?? false)
            conditionCaption = "\(recent ? "Recent" : "Stale") · \(controller.telemetryUpdatedAt.map { relative($0) } ?? RelayAdminFormat.missing)"
        } else {
            condition = nil
            conditionCaption = nil
        }

        network = [
            RelayAdminControllerFact(label: "Paired from", value: controller.pairedIP ?? RelayAdminFormat.missing, isMonospaced: controller.pairedIP != nil),
            RelayAdminControllerFact(label: "Last source IP", value: controller.lastIP ?? RelayAdminFormat.missing, isMonospaced: controller.lastIP != nil),
            RelayAdminControllerFact(label: "Last reported LAN IP", value: controller.telemetry?.lanIP ?? RelayAdminFormat.missing,
                                     isMonospaced: controller.telemetry?.lanIP != nil),
            RelayAdminControllerFact(label: "User-Agent", value: controller.userAgent ?? RelayAdminFormat.missing,
                                     isMonospaced: controller.userAgent != nil),
        ]

        var identity = [RelayAdminControllerFact(label: "Controller ID", value: controller.id, isMonospaced: true, isCopyable: true)]
        if let fingerprint = controller.keyFingerprint {
            identity.append(RelayAdminControllerFact(
                // The row shortens it in the middle to fit; the copy is the bare fingerprint.
                label: "Key fingerprint", value: "SHA-256 \(fingerprint)",
                isMonospaced: true, isCopyable: true, copyValue: fingerprint))
        } else {
            identity.append(RelayAdminControllerFact(label: "Key fingerprint", value: RelayAdminFormat.missing))
        }
        self.identity = identity

        actions = RelayAdminControllerAction.detail(for: controller, isCurrent: isCurrent)
        canEditPermissions = RelayAdminControllerAction.canEditPermissions(controller)
        permissionsNote = controller.isActive && controller.authorizationRevision == nil
            ? "This relay cannot edit permissions safely. Update the relay first." : nil
    }

    /// Catalog order, elevated marked, `relay.admin` last as "Administer relay",
    /// then scopes this build does not know.
    static func permissionChips(scopes: [ControllerScope], unrecognized: [String]) -> [RelayAdminControllerPermissionChip] {
        let known = RelayAdminScopeCatalog.entries.filter { scopes.contains($0.scope) }.map {
            RelayAdminControllerPermissionChip(id: $0.scope.rawValue, label: $0.label, isElevated: $0.isElevated, isUnrecognized: false)
        }
        return known + unrecognized.map {
            RelayAdminControllerPermissionChip(id: $0, label: $0, isElevated: false, isUnrecognized: true)
        }
    }

    static func deviceFacts(_ client: RelayAdminControllerClient) -> [RelayAdminControllerFact] {
        let text = RelayAdminControllerFormat.nonEmpty
        var facts: [RelayAdminControllerFact] = []
        func add(_ label: String, _ value: String?, mono: Bool = false) {
            guard let value = text(value) else { return }
            facts.append(RelayAdminControllerFact(label: label, value: value, isMonospaced: mono))
        }
        add("Model", text(client.modelName) ?? text(client.model))
        if text(client.modelName) != nil { add("Identifier", client.model, mono: true) }
        let system = [text(client.systemName), text(client.systemVersion)].compactMap { $0 }.joined(separator: " ")
        add("System", system.isEmpty ? nil : system + (text(client.osBuild).map { " (\($0))" } ?? ""))
        if let version = text(client.appVersion) {
            let build = text(client.appBuild).map { " (\($0))" } ?? ""
            let channel = text(client.installChannel).flatMap { $0.lowercased() == "appstore" ? nil : " · \(channelName($0))" } ?? ""
            add("App", version + build + channel)
        }
        add("Device name", client.deviceName)
        add("Screen", client.screen, mono: true)
        let locale = [text(client.locale), text(client.timezone)].compactMap { $0 }.joined(separator: " · ")
        add("Locale", locale.isEmpty ? nil : locale)
        add("CPU cores", client.cpuCount.map { String($0) })
        add("Memory", client.memoryBytes.map { RelayAdminFormat.bytes($0) })
        if let major = client.protocolMajor {
            add("Protocol", "v\(major).\(client.protocolMinor ?? 0)")
        }
        add("Build revision", client.buildRevision, mono: true)
        return facts
    }

    static func channelName(_ channel: String) -> String {
        switch channel.lowercased() {
        case "testflight": "TestFlight"
        case "development", "dev": "Development"
        case "enterprise": "Enterprise"
        case "adhoc", "ad-hoc", "ad_hoc": "Ad hoc"
        default: RelayAdminFormat.humanize(channel)
        }
    }

    static func conditionFacts(_ telemetry: ControllerTelemetry) -> [RelayAdminControllerFact] {
        var facts: [RelayAdminControllerFact] = []
        if let level = telemetry.batteryLevel {
            let state = telemetry.batteryState.flatMap { $0 == "unknown" ? nil : $0 }
            facts.append(RelayAdminControllerFact(label: "Battery", value: "\(level)%" + (state.map { " · \($0)" } ?? "")))
        }
        if let lowPower = telemetry.lowPower {
            facts.append(RelayAdminControllerFact(label: "Low Power Mode", value: lowPower ? "On" : "Off"))
        }
        if let network = telemetry.network {
            var flags: [String] = []
            if telemetry.networkExpensive == true { flags.append("metered") }
            if telemetry.networkConstrained == true { flags.append("low data") }
            facts.append(RelayAdminControllerFact(label: "Network", value: networkName(network) + (flags.isEmpty ? "" : " · " + flags.joined(separator: ", "))))
        }
        if let thermal = telemetry.thermal {
            facts.append(RelayAdminControllerFact(label: "Thermal state", value: RelayAdminFormat.humanize(thermal),
                                                  tone: thermal == "serious" || thermal == "critical" ? .danger : .primary))
        }
        if let memory = telemetry.memoryAvailableBytes {
            facts.append(RelayAdminControllerFact(label: "Memory available to app", value: RelayAdminFormat.bytes(memory)))
        }
        return facts
    }

    static func networkName(_ network: String) -> String {
        switch network {
        case "wifi": "Wi-Fi"
        case "cellular": "Cellular"
        case "wired": "Wired"
        case "none": "No network"
        case "unknown": "Unknown"
        default: RelayAdminFormat.humanize(network)
        }
    }

    /// The newest audit events that concern the controller.
    static func activity(for controllerID: String, entries: [RelayAdminAuditEntry], context: RelayAdminActivityFormat.Context,
                         now: Date, limit: Int = activityLimit) -> [RelayAdminControllerActivityRow] {
        entries.lazy
            .filter { RelayAdminActivityFormat.concernsController($0, controllerID: controllerID) }
            .prefix(limit)
            .map { entry in
                RelayAdminControllerActivityRow(
                    id: entry.id,
                    title: RelayAdminActivityFormat.label(for: entry.event),
                    actor: actorText(RelayAdminActivityFormat.actor(for: entry, context: context)),
                    time: RelayAdminFormat.relative(entry.timestamp, now: now),
                    tone: RelayAdminActivityFormat.tone(for: entry.event)
                )
            }
    }

    static func actorText(_ actor: RelayAdminActor?) -> String {
        guard let actor else { return "by the relay" }
        return switch actor.kind {
        case .admin: "by admin"
        case .controller, .guest: "by \(actor.label)"
        case .system: "automatic"
        }
    }
}
