import Foundation
import RctlClient

/// Pure view state for the Updates screen: relay server status, action
/// availability, confirmation copy, UTC-to-local maintenance hour helper, and
/// read-only device update targets.
struct RelayAdminUpdatesViewState: Equatable, Sendable {
    struct HourOption: Equatable, Sendable {
        let hourUTC: Int
        let title: String
        let localSubtitle: String
        let isSelected: Bool
    }

    struct LoadedRelayUpdates: Equatable, Sendable {
        let installed: String
        let latestVerified: String
        let latestIsMonospaced: Bool
        let hasAvailableUpdate: Bool
        let phaseText: String
        let phaseTone: RelayAdminTone
        let isPhaseBusy: Bool
        let lastUpdateText: String?
        let lastCheckedText: String?
        let isReconnecting: Bool
        let reconnectingNote: String?
        let errorMessage: String?
        let isBusy: Bool
        let isChecking: Bool
        let isInstalling: Bool
        let isUpdatingPolicy: Bool
        let canCheckNow: Bool
        let canInstallUpdate: Bool
        let installTargetVersion: String?
        let releaseNotesURL: URL?
        let automaticUpdatesEnabled: Bool
        let automaticDetail: String
        let maintenanceHourUTC: Int
        let maintenanceHourUTCText: String
        let maintenanceHourLocalHelper: String
        let canEditPolicy: Bool
    }

    enum RelayServerState: Equatable, Sendable {
        case loading
        case notManaged(String)
        case unavailable(String)
        case loaded(LoadedRelayUpdates)
    }

    struct DeviceTarget: Equatable, Sendable {
        let value: String
        let isMonospaced: Bool
        let isConfigured: Bool
    }

    enum DeviceUpdatesState: Equatable, Sendable {
        case loading
        case unavailable
        case loaded(rootful: DeviceTarget, rootless: DeviceTarget)
    }

    static let notManagedMessage = "Server updates are not managed by the setup wizard."
    static let unavailableMessage = "Waiting for the update service. The relay may be restarting."
    static let reconnectingMessage = "Reconnecting to the relay. Status will update once it is back."
    static let deviceUpdatesFootnote = "Device updates are started individually from each device's detail screen."

    let relayServer: RelayServerState
    let deviceUpdates: DeviceUpdatesState

    init(
        updatesResource: RelayAdminResource<RelayAdminHostUpdates>,
        pendingMutations: Set<String>,
        inlineActionError: String?,
        overviewResource: RelayAdminResource<RelayAdminStatus>,
        now: Date,
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) {
        let isNotManaged = updatesResource.failure?.code == "host_updates_not_managed"

        if isNotManaged {
            relayServer = .notManaged(Self.notManagedMessage)
        } else if let host = updatesResource.value {
            let isReconnecting = updatesResource.failure != nil
            let hasAvailable = host.available && (host.latest?.isEmpty == false)
            let isBusy = !pendingMutations.isEmpty || host.phase.isBusy || isReconnecting
            let isChecking = pendingMutations.contains("check") || host.phase == .checking
            let isInstalling = pendingMutations.contains("install")
                || host.phase == .downloading
                || host.phase == .installing
                || host.phase == .recovering
            let isUpdatingPolicy = pendingMutations.contains("policy")

            let lastUpdateText: String?
            if let job = host.job, job.completedAt != nil, !job.target.isEmpty {
                lastUpdateText = "Last update: \(job.target) · \(RelayAdminFormat.hostUpdatePhase(job.phase))"
            } else {
                lastUpdateText = nil
            }

            let lastCheckedText: String?
            if let checkedAt = host.checkedAt, checkedAt > 0 {
                lastCheckedText = RelayAdminFormat.absolute(checkedAt, locale: locale, timeZone: timeZone)
            } else {
                lastCheckedText = nil
            }

            let hostError = Self.normalizeError(host.error)
            let jobError: String? = if let rawJobError = host.job?.error, rawJobError != host.error {
                Self.normalizeError(rawJobError)
            } else {
                nil
            }
            let combinedErrors = [inlineActionError, hostError, jobError]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
            var uniqueErrors: [String] = []
            for message in combinedErrors where !uniqueErrors.contains(message) {
                uniqueErrors.append(message)
            }
            let errorMessage = uniqueErrors.isEmpty ? nil : uniqueErrors.joined(separator: "\n")

            let hourUTC = min(23, max(0, host.policy.hourUTC))
            relayServer = .loaded(LoadedRelayUpdates(
                installed: host.installed.isEmpty ? RelayAdminFormat.missing : host.installed,
                latestVerified: host.latest ?? "Not checked",
                latestIsMonospaced: host.latest != nil,
                hasAvailableUpdate: hasAvailable,
                phaseText: RelayAdminFormat.hostUpdatePhase(host.phase),
                phaseTone: Self.tone(for: host.phase),
                isPhaseBusy: host.phase.isBusy,
                lastUpdateText: lastUpdateText,
                lastCheckedText: lastCheckedText,
                isReconnecting: isReconnecting,
                reconnectingNote: isReconnecting ? Self.reconnectingMessage : nil,
                errorMessage: errorMessage,
                isBusy: isBusy,
                isChecking: isChecking,
                isInstalling: isInstalling,
                isUpdatingPolicy: isUpdatingPolicy,
                canCheckNow: !isBusy,
                canInstallUpdate: !isBusy && hasAvailable,
                installTargetVersion: hasAvailable ? host.latest : nil,
                releaseNotesURL: Self.releaseNotesURL(for: host.latest),
                automaticUpdatesEnabled: host.policy.automatic,
                automaticDetail: host.policy.automatic
                    ? "Verified releases install during the selected UTC hour"
                    : "Install verified releases manually",
                maintenanceHourUTC: hourUTC,
                maintenanceHourUTCText: Self.utcHourLabel(hourUTC),
                maintenanceHourLocalHelper: Self.localTimeDescription(
                    forHourUTC: hourUTC,
                    now: now,
                    locale: locale,
                    timeZone: timeZone
                ),
                canEditPolicy: !isBusy
            ))
        } else if updatesResource.failure != nil {
            relayServer = .unavailable(Self.unavailableMessage)
        } else {
            relayServer = .loading
        }

        if let status = overviewResource.value {
            deviceUpdates = .loaded(
                rootful: Self.deviceTarget(configured: status.updateConfigured, version: status.updateTargetVersion),
                rootless: Self.deviceTarget(configured: status.rootlessUpdateConfigured, version: status.rootlessUpdateTargetVersion)
            )
        } else if overviewResource.failure != nil {
            deviceUpdates = .unavailable
        } else {
            deviceUpdates = .loading
        }
    }

    // MARK: Pure rules & formatting

    static func tone(for phase: RelayAdminHostUpdates.Phase) -> RelayAdminTone {
        switch phase {
        case .succeeded: .positive
        case .failed, .recoveryRequired, .checkFailed, .storageError: .danger
        case .checking, .downloading, .installing, .recovering: .signal
        case .idle, .interrupted, .unavailable, .unrecognized: .muted
        }
    }

    /// Strict ASCII `^\d+\.\d+\.\d+$` check before constructing the GitHub
    /// release notes link.
    static func releaseNotesURL(for latest: String?) -> URL? {
        guard let latest, isReleaseVersion(latest) else { return nil }
        return URL(string: "https://github.com/nobottomline/rctl/releases/tag/v\(latest)")
    }

    static func isReleaseVersion(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return false }
        return parts.allSatisfy { part in
            !part.isEmpty && part.allSatisfy { $0.isASCII && $0.isNumber }
        }
    }

    static func utcHourLabel(_ hourUTC: Int) -> String {
        let clamped = min(23, max(0, hourUTC))
        return String(format: "%02d:00 UTC", clamped)
    }

    static func localTimeShort(
        forHourUTC hourUTC: Int,
        now: Date = Date(),
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        let clamped = min(23, max(0, hourUTC))
        guard let date = dateForUTCHour(clamped, onDayOf: now) else {
            return String(format: "%02d:00", clamped)
        }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    static func localTimeDescription(
        forHourUTC hourUTC: Int,
        now: Date = Date(),
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        let clamped = min(23, max(0, hourUTC))
        let time = localTimeShort(forHourUTC: clamped, now: now, locale: locale, timeZone: timeZone)
        guard let date = dateForUTCHour(clamped, onDayOf: now) else {
            return "\(time) local time"
        }
        if timeZone.secondsFromGMT(for: date) == 0 {
            return "\(time) local time (UTC)"
        }
        if let abbreviation = timeZone.abbreviation(for: date), !abbreviation.isEmpty {
            return "\(time) local time (\(abbreviation))"
        }
        return "\(time) local time"
    }

    static func hourMenuOptions(
        selectedHourUTC: Int,
        now: Date = Date(),
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> [HourOption] {
        (0..<24).map { hour in
            HourOption(
                hourUTC: hour,
                title: utcHourLabel(hour),
                localSubtitle: "\(localTimeShort(forHourUTC: hour, now: now, locale: locale, timeZone: timeZone)) local",
                isSelected: hour == selectedHourUTC
            )
        }
    }

    static func deviceTarget(configured: Bool, version: String?) -> DeviceTarget {
        guard configured else {
            return DeviceTarget(value: "Not configured", isMonospaced: false, isConfigured: false)
        }
        if let version, !version.isEmpty {
            return DeviceTarget(value: version, isMonospaced: true, isConfigured: true)
        }
        return DeviceTarget(value: "Custom catalog", isMonospaced: false, isConfigured: true)
    }

    /// Prevents raw snake_case relay error tokens from appearing on screen.
    static func normalizeError(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        if isSnakeCaseCode(trimmed) {
            let mapped = RelayAdminFailure.message(status: 500, code: trimmed)
            let generic500 = RelayAdminFailure.message(status: 500, code: "unmapped_code_sentinel")
            if mapped != generic500 {
                return mapped
            }
            return RelayAdminFormat.humanize(trimmed) + "."
        }
        return trimmed
    }

    private static func isSnakeCaseCode(_ value: String) -> Bool {
        guard value.contains("_"), !value.contains(" ") else { return false }
        return value.allSatisfy { ($0.isASCII && $0.isLowercase) || ($0.isASCII && $0.isNumber) || $0 == "_" }
    }

    private static func dateForUTCHour(_ hourUTC: Int, onDayOf reference: Date) -> Date? {
        var calendar = Calendar(identifier: .gregorian)
        guard let utc = TimeZone(secondsFromGMT: 0) else { return nil }
        calendar.timeZone = utc
        var components = calendar.dateComponents([.year, .month, .day], from: reference)
        components.hour = hourUTC
        components.minute = 0
        components.second = 0
        return calendar.date(from: components)
    }

    // MARK: Confirmations & reasons

    static func installConfirmation(version: String) -> AdminConfirmation {
        AdminConfirmation(
            title: "Update relay to \(version)?",
            message: "Remote connections will briefly disconnect. The server creates a backup and verifies the new deployment, with recovery on failure. This does not update connected devices.",
            actionTitle: "Install update",
            glyph: .download,
            isDestructive: false
        )
    }

    static func installOwnerReason(version: String) -> String {
        "Confirm to update the relay server to \(version)"
    }

    static let enableAutomaticConfirmation = AdminConfirmation(
        title: "Enable automatic relay updates?",
        message: "Verified releases will be installed during the selected UTC hour. Active remote connections may be interrupted. Device updates require separate confirmation.",
        actionTitle: "Enable",
        glyph: .download,
        isDestructive: false
    )

    static let enableAutomaticOwnerReason = "Confirm to enable automatic relay updates"

    static func maintenanceHourOwnerReason(hourUTC: Int) -> String {
        "Confirm to move automatic relay updates to \(utcHourLabel(hourUTC))"
    }
}
