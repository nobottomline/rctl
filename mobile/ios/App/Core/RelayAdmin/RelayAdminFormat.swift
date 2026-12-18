import Foundation
import RctlClient

/// Display text for relay administration. Pure functions of their inputs
/// (pass `now` and `locale`), so every rule is unit-tested without UIKit.
/// Relay timestamps are unix seconds.
enum RelayAdminFormat {
    static let missing = "—"

    // MARK: Time

    /// "just now", "5m ago", "3h ago", "4d ago", then the short date.
    /// Future times read as a countdown instead of "just now".
    static func relative(_ seconds: Int64?, now: Date, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        guard let seconds, seconds > 0 else { return missing }
        let difference = now.timeIntervalSince1970 - Double(seconds)
        if difference < -45 { return countdown(seconds, now: now) }
        if difference < 45 { return "just now" }
        let minutes = Int((difference / 60).rounded())
        if minutes < 60 { return "\(minutes)m ago" }
        let hours = Int((Double(minutes) / 60).rounded())
        if hours < 24 { return "\(hours)h ago" }
        let days = Int((Double(hours) / 24).rounded())
        if days < 30 { return "\(days)d ago" }
        return absolute(seconds, locale: locale, timeZone: timeZone)
    }

    /// "in 4m", "in 5h", "in 3d", or "expired".
    static func countdown(_ seconds: Int64?, now: Date) -> String {
        guard let seconds, seconds > 0 else { return missing }
        let remaining = Double(seconds) - now.timeIntervalSince1970
        if remaining <= 0 { return "expired" }
        let minutes = max(1, Int((remaining / 60).rounded()))
        if minutes < 60 { return "in \(minutes)m" }
        let hours = Int((Double(minutes) / 60).rounded())
        if hours < 48 { return "in \(hours)h" }
        return "in \(Int((Double(hours) / 24).rounded()))d"
    }

    /// Month, day and time in the user's locale ("Dec 18, 2:22 PM").
    static func absolute(_ seconds: Int64?, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        guard let seconds, seconds > 0 else { return missing }
        return shortDateFormatter(locale: locale, timeZone: timeZone).string(from: Date(timeIntervalSince1970: TimeInterval(seconds)))
    }

    /// "3d 4h", "4h 12m", "12m" or "40s".
    static func uptime(_ seconds: Int64?) -> String {
        guard let seconds, seconds > 0 else { return missing }
        let days = seconds / 86_400
        let hours = (seconds % 86_400) / 3_600
        let minutes = (seconds % 3_600) / 60
        if days > 0 { return "\(days)d \(hours)h" }
        if hours > 0 { return "\(hours)h \(minutes)m" }
        if minutes > 0 { return "\(minutes)m" }
        return "\(seconds)s"
    }

    /// "30 days", "1 hour", "5 minutes", for retention windows and lifetimes.
    static func durationWords(_ seconds: Int64?) -> String {
        guard let seconds, seconds > 0 else { return missing }
        let days = Int((Double(seconds) / 86_400).rounded())
        if days >= 1 { return plural(days, "day") }
        let hours = Int((Double(seconds) / 3_600).rounded())
        if hours >= 1 { return plural(hours, "hour") }
        return plural(max(1, Int((Double(seconds) / 60).rounded())), "minute")
    }

    // MARK: Values

    /// Base-1024 sizes: "512 B", "1.5 KB", "240 MB".
    static func bytes(_ count: Int64?) -> String {
        guard let count, count > 0 else { return missing }
        let units = ["B", "KB", "MB", "GB", "TB"]
        var value = Double(count)
        var unit = 0
        while value >= 1024, unit < units.count - 1 {
            value /= 1024
            unit += 1
        }
        let digits = value >= 100 || unit == 0 ? 0 : 1
        return String(format: "%.\(digits)f %@", locale: Locale(identifier: "en_US_POSIX"), value, units[unit])
    }

    /// "abcdefgh…wxyz". Short identifiers are returned unchanged.
    static func shortID(_ id: String, head: Int = 8, tail: Int = 4) -> String {
        guard id.count > head + tail + 1 else { return id }
        return "\(id.prefix(head))…\(tail > 0 ? String(id.suffix(tail)) : "")"
    }

    static func plural(_ count: Int, _ noun: String, _ pluralNoun: String? = nil) -> String {
        "\(count) \(count == 1 ? noun : pluralNoun ?? noun + "s")"
    }

    // MARK: Clients

    /// "Safari · iPad" from a User-Agent. iPadOS Safari sends a macOS
    /// User-Agent in desktop mode, so more than one touch point means iPad.
    static func describeUserAgent(_ userAgent: String?, touchPoints: Int? = nil) -> String {
        guard let userAgent, !userAgent.isEmpty else { return "Unknown client" }
        func has(_ token: String) -> Bool { userAgent.contains(token) }
        let browser: String = if has("Edg/") { "Edge" }
            else if has("OPR/") || has("Opera") { "Opera" }
            else if has("Firefox/") { "Firefox" }
            else if has("Chrome/") { "Chrome" }
            else if has("Safari/") { "Safari" }
            else if has("curl/") { "curl" }
            else { "" }
        let system: String = if has("iPhone") { "iPhone" }
            else if has("iPad") { "iPad" }
            else if has("Android") { "Android" }
            else if has("Mac OS X") || has("Macintosh") { (touchPoints ?? 0) > 1 ? "iPad" : "macOS" }
            else if has("Windows") { "Windows" }
            else if has("Linux") { "Linux" }
            else { "" }
        switch (browser.isEmpty, system.isEmpty) {
        case (false, false): return "\(browser) · \(system)"
        case (false, true): return browser
        case (true, false): return system
        case (true, true): return userAgent.count > 28 ? String(userAgent.prefix(28)) + "…" : userAgent
        }
    }

    /// Prefers the Sec-CH-UA brand (Brave, Edge and Opera send Chrome's
    /// User-Agent) and keeps the operating system from the User-Agent.
    static func describeClient(userAgent: String?, hints: String?, touchPoints: Int? = nil) -> String {
        let full = describeUserAgent(userAgent, touchPoints: touchPoints)
        guard let brand = brand(fromHints: hints) else { return full }
        let parts = full.components(separatedBy: " · ")
        return parts.count == 2 ? "\(brand) · \(parts[1])" : brand
    }

    private static func brand(fromHints hints: String?) -> String? {
        guard let hints, !hints.isEmpty else { return nil }
        let brands = hints.components(separatedBy: "\"").enumerated().filter { $0.offset % 2 == 1 }.map(\.element)
        func any(_ pattern: String) -> Bool {
            brands.contains { $0.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil }
        }
        if any("Brave") { return "Brave" }
        if any("Edge") { return "Edge" }
        if any("OPR|Opera") { return "Opera" }
        if any("Google Chrome") { return "Chrome" }
        return nil
    }

    /// "iPhone 15 Pro · iOS 18.2" from a controller's reported profile, or
    /// its platform when it has not reported one yet.
    static func controllerDevice(_ controller: RelayAdminController) -> String {
        guard let client = controller.client else {
            return controller.platform.isEmpty ? "Profile not reported yet" : "\(controller.platform.uppercased()) · profile not reported yet"
        }
        let model = client.modelName ?? client.model
        let system = [client.systemName, client.systemVersion].compactMap { $0 }.joined(separator: " ")
        return [model, system.isEmpty ? nil : system].compactMap { $0 }.joined(separator: " · ")
    }

    static func isTablet(_ controller: RelayAdminController) -> Bool {
        controller.client?.idiom == "pad"
    }

    // MARK: Phases

    static func hostUpdatePhase(_ phase: RelayAdminHostUpdates.Phase) -> String {
        switch phase {
        case .idle: "Ready"
        case .checking: "Checking releases"
        case .downloading: "Downloading verified release"
        case .installing: "Installing and verifying"
        case .recovering: "Recovering previous deployment"
        case .succeeded: "Update complete"
        case .failed: "Update failed"
        case .interrupted: "Interrupted update recovered"
        case .recoveryRequired: "Recovery required"
        case .checkFailed: "Release check unavailable"
        case .storageError: "Update storage error"
        case .unavailable: "Status unavailable"
        case let .unrecognized(value): humanize(value)
        }
    }

    /// Device update phases are open-ended; underscores become words.
    static func deviceUpdatePhase(_ phase: String) -> String {
        humanize(phase)
    }

    /// "controller_renamed" → "Controller renamed". Fallback for codes without curated text.
    static func humanize(_ code: String) -> String {
        let words = code.split(whereSeparator: { $0 == "_" || $0 == "-" }).joined(separator: " ")
        guard let first = words.first else { return code }
        return first.uppercased() + words.dropFirst()
    }

    // MARK: Formatters

    private static let formatterLock = NSLock()
    nonisolated(unsafe) private static var formatters: [String: DateFormatter] = [:]

    private static func shortDateFormatter(locale: Locale, timeZone: TimeZone) -> DateFormatter {
        let key = "\(locale.identifier)|\(timeZone.identifier)"
        formatterLock.lock()
        defer { formatterLock.unlock() }
        if let formatter = formatters[key] { return formatter }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.setLocalizedDateFormatFromTemplate("MMMdjmm")
        formatters[key] = formatter
        return formatter
    }
}
