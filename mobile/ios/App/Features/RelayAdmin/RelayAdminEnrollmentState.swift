import Foundation
import RctlClient

/// Which list of enrollment tokens is visible.
enum RelayAdminEnrollmentSegment: Int, CaseIterable, Equatable, Sendable {
    case active = 0
    case history = 1
}

/// Semantic badge tone for an enrollment row, mapped to `RCStatusBadge.Tone` by the view.
enum RelayAdminEnrollmentBadgeTone: Equatable, Sendable {
    case success
    case danger
    case neutral
}

/// Pure confirmation copy for destructive enrollment actions.
struct RelayAdminEnrollmentConfirmation: Equatable, Sendable {
    let title: String
    let message: String
    let actionTitle: String
}

/// Pure display state for one enrollment token row.
struct RelayAdminEnrollmentRowState: Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let detail: String
    let statusText: String
    let badgeTone: RelayAdminEnrollmentBadgeTone
    let isActive: Bool
    let isBusy: Bool
    let actionTitle: String
    let revokeConfirmation: RelayAdminEnrollmentConfirmation?

    init(
        token: RelayAdminEnrollment,
        isBusy: Bool,
        now: Date,
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) {
        id = token.id
        let displayLabel = token.label.isEmpty ? "Untitled token" : token.label
        title = displayLabel
        let shortID = RelayAdminFormat.shortID(token.id, head: 12, tail: 0)
        let timing = Self.timingText(for: token, now: now, locale: locale, timeZone: timeZone)
        detail = "\(shortID) · \(timing)"
        statusText = Self.statusLabel(for: token.status)
        badgeTone = Self.tone(for: token.status)
        isActive = token.isActive
        self.isBusy = isBusy
        actionTitle = token.isActive ? "Revoke token" : "Delete from history"
        if token.isActive {
            let target = token.label.isEmpty ? "“Untitled token” (\(shortID))" : "“\(token.label)”"
            revokeConfirmation = RelayAdminEnrollmentConfirmation(
                title: "Revoke enrollment token?",
                message: "\(target) will stop working immediately and cannot enroll a device. It stays under History until you delete it.",
                actionTitle: "Revoke token"
            )
        } else {
            revokeConfirmation = nil
        }
    }

    static func timingText(
        for token: RelayAdminEnrollment,
        now: Date,
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        if token.isActive {
            if token.neverExpires { return "never expires" }
            if token.expiresAt > 0 {
                let countdown = RelayAdminFormat.countdown(token.expiresAt, now: now)
                return countdown == "expired" ? "expired" : "expires \(countdown)"
            }
        }
        return "created \(RelayAdminFormat.relative(token.createdAt, now: now, locale: locale, timeZone: timeZone))"
    }

    static func statusLabel(for status: RelayAdminEnrollmentStatus) -> String {
        switch status {
        case .active: "Active"
        case .used: "Used"
        case .expired: "Expired"
        case .revoked: "Revoked"
        case let .unrecognized(raw): raw.isEmpty ? "Unknown" : RelayAdminFormat.humanize(raw)
        }
    }

    static func tone(for status: RelayAdminEnrollmentStatus) -> RelayAdminEnrollmentBadgeTone {
        switch status {
        case .active: .success
        case .revoked: .danger
        case .used, .expired, .unrecognized: .neutral
        }
    }
}

/// Pure display state for the Enrollment section.
struct RelayAdminEnrollmentSectionState: Equatable, Sendable {
    struct SegmentEmpty: Equatable, Sendable {
        let title: String
        let message: String
    }

    let subtitle: String
    let activeCount: Int
    let historyCount: Int
    let segmentTitles: [String]
    let selectedSegment: RelayAdminEnrollmentSegment
    let sectionTitle: String
    let rows: [RelayAdminEnrollmentRowState]
    let showsClearHistory: Bool
    let isClearingHistory: Bool
    let clearHistoryConfirmation: RelayAdminEnrollmentConfirmation?
    let historyFootnote: String?
    let segmentEmpty: SegmentEmpty?

    init(
        enrollments: [RelayAdminEnrollment]?,
        hasFailure: Bool,
        selectedSegment: RelayAdminEnrollmentSegment,
        pendingMutations: Set<String>,
        retentionSeconds: Int64,
        now: Date,
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) {
        self.selectedSegment = selectedSegment
        sectionTitle = selectedSegment == .active ? "Active" : "History"

        guard let enrollments else {
            subtitle = hasFailure ? "Enrollment unavailable" : "Loading tokens…"
            activeCount = 0
            historyCount = 0
            segmentTitles = ["Active 0", "History 0"]
            rows = []
            showsClearHistory = false
            isClearingHistory = false
            clearHistoryConfirmation = nil
            historyFootnote = nil
            segmentEmpty = nil
            return
        }

        let active = enrollments.filter(\.isActive)
        let history = enrollments.filter { !$0.isActive }
        activeCount = active.count
        historyCount = history.count
        subtitle = RelayAdminFormat.plural(activeCount, "active token")
        segmentTitles = ["Active \(activeCount)", "History \(historyCount)"]

        let shown = selectedSegment == .active ? active : history
        rows = shown.map { token in
            let busy = pendingMutations.contains("revoke:\(token.id)") || pendingMutations.contains("delete:\(token.id)")
            return RelayAdminEnrollmentRowState(token: token, isBusy: busy, now: now, locale: locale, timeZone: timeZone)
        }

        showsClearHistory = selectedSegment == .history && historyCount > 0
        isClearingHistory = pendingMutations.contains("clear-history")
        clearHistoryConfirmation = showsClearHistory ? Self.clearConfirmation(count: historyCount) : nil
        historyFootnote = showsClearHistory ? Self.footnote(retentionSeconds: retentionSeconds) : nil

        if !enrollments.isEmpty, rows.isEmpty {
            segmentEmpty = selectedSegment == .active
                ? SegmentEmpty(title: "No active tokens", message: "Used, expired and revoked ones are under History.")
                : SegmentEmpty(title: "No token history", message: "Used, expired and revoked tokens appear here.")
        } else {
            segmentEmpty = nil
        }
    }

    /// Starts on History only when no active tokens exist and history does.
    static func initialSegment(for enrollments: [RelayAdminEnrollment]) -> RelayAdminEnrollmentSegment {
        let hasActive = enrollments.contains(where: \.isActive)
        let hasHistory = enrollments.contains { !$0.isActive }
        return !hasActive && hasHistory ? .history : .active
    }

    static func clearConfirmation(count: Int) -> RelayAdminEnrollmentConfirmation {
        RelayAdminEnrollmentConfirmation(
            title: "Clear token history?",
            message: "\(RelayAdminFormat.plural(count, "used, expired or revoked token")) will be removed from this list. Active tokens and the activity history are not affected.",
            actionTitle: "Clear history"
        )
    }

    static func clearedToast(deletedCount: Int) -> String {
        "Removed \(RelayAdminFormat.plural(deletedCount, "token")) from history"
    }

    static func footnote(retentionSeconds: Int64) -> String {
        let retention = retentionSeconds > 0
            ? " and are cleared automatically after \(RelayAdminFormat.durationWords(retentionSeconds))"
            : ""
        return "Used, expired and revoked tokens cannot enroll a device. They stay here for reference\(retention). Activity history is never affected."
    }
}

/// Pure display state and request builders for the Pair a device form.
struct RelayAdminEnrollmentPairState: Equatable, Sendable {
    let title = "Pair a device"
    let description: String
    let packageAvailable: Bool
    let packageOptions: [RelayAdminStatus.DevicePackage]
    let selectedPackage: RelayAdminStatus.DevicePackage?
    let lifetimeTitle: String
    let architectureTitle: String?
    let primaryButtonTitle: String
    let showsTokenOnlyButton: Bool
    let credentialNotice: String?
    /// The relay's status has not arrived yet: whether it offers packages is
    /// unknown, so the primary button waits rather than create a token where
    /// a package was meant. A failed read falls back to the token workflow.
    let waitsForStatus: Bool

    init(
        status: RelayAdminStatus?,
        isLoadingStatus: Bool,
        statusFailed: Bool = false,
        preferredArchitecture: RelayAdminPackageArchitecture?,
        ttlSeconds: Int
    ) {
        waitsForStatus = status == nil && !statusFailed
        let options = Self.packageOptions(for: status)
        packageOptions = options
        packageAvailable = !options.isEmpty
        let resolved = options.first { $0.architecture == preferredArchitecture } ?? options.first
        selectedPackage = resolved
        lifetimeTitle = Self.lifetimeTitle(for: ttlSeconds)
        architectureTitle = resolved.map { Self.architectureTitle($0.architecture) }

        if let resolved {
            let version = resolved.version.isEmpty ? (status?.devicePackageVersion ?? "") : resolved.version
            description = version.isEmpty
                ? "Download a private rctl package configured for this relay."
                : "Download a private rctl \(version) package configured for this relay."
            primaryButtonTitle = "Download package"
            showsTokenOnlyButton = true
            credentialNotice = "This package contains a one-time enrollment credential and should only be sent to the device being set up."
        } else {
            description = waitsForStatus
                ? "Checking relay package availability…"
                : "Create a one-time token for the manual package workflow."
            primaryButtonTitle = "Create token"
            showsTokenOnlyButton = false
            credentialNotice = nil
        }
    }

    /// Older relays that only advertise `device_package_available` fall back to
    /// a single rootful package entry using `device_package_version`.
    static func packageOptions(for status: RelayAdminStatus?) -> [RelayAdminStatus.DevicePackage] {
        guard let status, status.devicePackageAvailable else { return [] }
        if !status.devicePackages.isEmpty { return status.devicePackages }
        return [RelayAdminStatus.DevicePackage(architecture: .rootful, version: status.devicePackageVersion ?? "")]
    }

    static func architectureTitle(_ architecture: RelayAdminPackageArchitecture) -> String {
        switch architecture {
        case .rootful: "Rootful"
        case .rootless: "Rootless (Dopamine)"
        case let .unrecognized(value): value
        }
    }

    static func lifetimeTitle(for seconds: Int) -> String {
        if let match = RelayAdminChoices.enrollmentLifetimes.first(where: { $0.seconds == seconds }) {
            return match.title
        }
        return seconds < 0 ? "Never" : RelayAdminFormat.durationWords(Int64(seconds))
    }

    static func clampDeviceName(_ value: String) -> String {
        RelayAdminChoices.clampedName(value)
    }

    static func normalizedLabel(_ value: String) -> String? {
        let trimmed = clampDeviceName(value.trimmingCharacters(in: .whitespacesAndNewlines))
        return trimmed.isEmpty ? nil : trimmed
    }

    static func tokenRequest(deviceName: String, ttlSeconds: Int) -> RelayAdminEnrollmentRequest {
        RelayAdminEnrollmentRequest(label: normalizedLabel(deviceName), ttlSeconds: ttlSeconds)
    }

    static func packageRequest(
        deviceName: String,
        architecture: RelayAdminPackageArchitecture?,
        ttlSeconds: Int
    ) -> RelayAdminPackageRequest {
        // An empty deviceName lets the client substitute "Device" for device_name while omitting label.
        RelayAdminPackageRequest(
            deviceName: normalizedLabel(deviceName) ?? "",
            architecture: architecture,
            ttlSeconds: ttlSeconds
        )
    }

    static func ownerAuthReason(forPackage: Bool, deviceName: String) -> String {
        if let label = normalizedLabel(deviceName) {
            return forPackage
                ? "create a device package for “\(label)”"
                : "create an enrollment token for “\(label)”"
        }
        return forPackage ? "create a device package" : "create an enrollment token"
    }

    static func packageReadyToast(filename: String) -> String {
        "\(filename) ready"
    }
}

/// Pure display state for the one-time token reveal screen.
/// Display values of the token screen. The token itself stays in
/// `RelayAdminCreatedEnrollment`, held only by the screen, so this value can
/// be compared, logged by a test failure or captured in a snapshot without
/// carrying the secret.
struct RelayAdminEnrollmentTokenState: Equatable, Sendable {
    let title = "Token created"
    let blockTitle = "relay.env"
    let expiryNote: String
    let copyToastTitle = "Enrollment config copied"

    init(created: RelayAdminCreatedEnrollment, locale: Locale = .current, timeZone: TimeZone = .current) {
        expiryNote = Self.expiryNote(for: created, locale: locale, timeZone: timeZone)
    }

    static func expiryNote(
        for created: RelayAdminCreatedEnrollment,
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        let lead = "Shown once — copy it now. It embeds in the package; keep it private."
        if created.neverExpires {
            return "\(lead) Expires never."
        }
        if let expiresAt = created.expiresAt {
            let formatted = RelayAdminFormat.absolute(Int64(expiresAt.timeIntervalSince1970), locale: locale, timeZone: timeZone)
            return "\(lead) Expires \(formatted)."
        }
        return lead
    }
}
