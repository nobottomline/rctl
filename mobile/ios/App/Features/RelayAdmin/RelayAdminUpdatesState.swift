import Foundation
import RctlClient
import UIKit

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

    private static let utcHourLabels: [String] = (0..<24).map { String(format: "%02d:00 UTC", $0) }
    private static let utcShortLabels: [String] = (0..<24).map { String(format: "%02d:00", $0) }

    private struct TimeFormatterKey: Hashable {
        let localeID: String
        let timeZoneID: String
    }

    private static let timeFormatterLock = NSLock()
    private static let maxCachedTimeFormatters = 32
    nonisolated(unsafe) private static var timeFormatters: [TimeFormatterKey: DateFormatter] = [:]

    /// Clears cached `DateFormatter`s when system 12h/24h, region, or time-zone settings change.
    nonisolated(unsafe) private static let timeFormatterInvalidationObservers: [NSObjectProtocol] = {
        let names: [Notification.Name] = [
            NSLocale.currentLocaleDidChangeNotification,
            .NSSystemTimeZoneDidChange,
            UIApplication.significantTimeChangeNotification,
        ]
        return names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in
                invalidateTimeFormatterCache()
            }
        }
    }()

    static func invalidateTimeFormatterCache() {
        timeFormatterLock.lock()
        timeFormatters.removeAll(keepingCapacity: true)
        timeFormatterLock.unlock()
    }

#if DEBUG
    static var cachedTimeFormatterCountForTesting: Int {
        timeFormatterLock.lock()
        defer { timeFormatterLock.unlock() }
        return timeFormatters.count
    }
#endif

    static func utcHourLabel(_ hourUTC: Int) -> String {
        let clamped = min(23, max(0, hourUTC))
        return utcHourLabels[clamped]
    }

    static func localTimeShort(
        forHourUTC hourUTC: Int,
        now: Date = Date(),
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        let clamped = min(23, max(0, hourUTC))
        guard let date = dateForUTCHour(clamped, onDayOf: now) else {
            return utcShortLabels[clamped]
        }
        return formatShortTime(date, locale: locale, timeZone: timeZone)
    }

    static func localTimeDescription(
        forHourUTC hourUTC: Int,
        now: Date = Date(),
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        let clamped = min(23, max(0, hourUTC))
        guard let date = dateForUTCHour(clamped, onDayOf: now) else {
            return "\(utcShortLabels[clamped]) local time"
        }
        let time = formatShortTime(date, locale: locale, timeZone: timeZone)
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
        let dayStart = utcDayStartSeconds(for: now)
        let key = TimeFormatterKey(localeID: locale.identifier, timeZoneID: timeZone.identifier)
        timeFormatterLock.lock()
        defer { timeFormatterLock.unlock() }
        let formatter = cachedShortTimeFormatterLocked(key: key, locale: locale, timeZone: timeZone)
        var options: [HourOption] = []
        options.reserveCapacity(24)
        for hour in 0..<24 {
            let local: String
            if let dayStart {
                let date = Date(timeIntervalSince1970: dayStart + Double(hour) * 3_600)
                local = formatter.string(from: date)
            } else {
                local = utcShortLabels[hour]
            }
            options.append(HourOption(
                hourUTC: hour,
                title: utcHourLabels[hour],
                localSubtitle: "\(local) local",
                isSelected: hour == selectedHourUTC
            ))
        }
        return options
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

    private static func formatShortTime(_ date: Date, locale: Locale, timeZone: TimeZone) -> String {
        _ = timeFormatterInvalidationObservers
        let key = TimeFormatterKey(localeID: locale.identifier, timeZoneID: timeZone.identifier)
        timeFormatterLock.lock()
        defer { timeFormatterLock.unlock() }
        let formatter = cachedShortTimeFormatterLocked(key: key, locale: locale, timeZone: timeZone)
        return formatter.string(from: date)
    }

    private static func cachedShortTimeFormatterLocked(
        key: TimeFormatterKey,
        locale: Locale,
        timeZone: TimeZone
    ) -> DateFormatter {
        if let cached = timeFormatters[key] { return cached }
        if timeFormatters.count >= maxCachedTimeFormatters {
            timeFormatters.removeAll(keepingCapacity: true)
        }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        timeFormatters[key] = formatter
        return formatter
    }

    private static func utcDayStartSeconds(for reference: Date) -> TimeInterval? {
        let ts = reference.timeIntervalSince1970
        guard ts.isFinite else { return nil }
        return floor(ts / 86_400) * 86_400
    }

    private static func dateForUTCHour(_ hourUTC: Int, onDayOf reference: Date) -> Date? {
        guard let dayStart = utcDayStartSeconds(for: reference) else { return nil }
        return Date(timeIntervalSince1970: dayStart + Double(hourUTC) * 3_600)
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
