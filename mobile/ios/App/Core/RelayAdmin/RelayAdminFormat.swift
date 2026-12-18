import Darwin
import Foundation
import RctlClient
import UIKit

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
        return formatShortDate(seconds, locale: locale, timeZone: timeZone)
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

    private static let byteUnits = ["B", "KB", "MB", "GB", "TB"]

    /// Base-1024 sizes: "512 B", "1.5 KB", "240 MB".
    static func bytes(_ count: Int64?) -> String {
        guard let count, count > 0 else { return missing }
        if count < 1024 { return "\(count) B" }
        var value = Double(count)
        var unit = 0
        while value >= 1024, unit < byteUnits.count - 1 {
            value /= 1024
            unit += 1
        }
        let suffix = byteUnits[unit]
        if value >= 100 {
            return "\(Int64(value.rounded(.toNearestOrEven))) \(suffix)"
        }
        let tenths = Int64((value * 10).rounded(.toNearestOrEven))
        return "\(tenths / 10).\(tenths % 10) \(suffix)"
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
        let (browser, system) = parseUserAgent(userAgent, touchPoints: touchPoints)
        return formatUserAgent(userAgent, browser: browser, system: system)
    }

    /// Prefers the Sec-CH-UA brand (Brave, Edge and Opera send Chrome's
    /// User-Agent) and keeps the operating system from the User-Agent.
    static func describeClient(userAgent: String?, hints: String?, touchPoints: Int? = nil) -> String {
        guard let brand = brand(fromHints: hints) else {
            return describeUserAgent(userAgent, touchPoints: touchPoints)
        }
        guard let userAgent, !userAgent.isEmpty else { return brand }
        let (browser, system) = parseUserAgent(userAgent, touchPoints: touchPoints)
        if !browser.isEmpty && !system.isEmpty {
            return "\(brand) · \(system)"
        }
        if browser.isEmpty && system.isEmpty {
            let truncated = userAgent.count > 28 ? String(userAgent.prefix(28)) + "…" : userAgent
            let parts = truncated.components(separatedBy: " · ")
            if parts.count == 2 { return "\(brand) · \(parts[1])" }
        }
        return brand
    }

    private static func parseUserAgent(_ userAgent: String, touchPoints: Int?) -> (browser: String, system: String) {
        let browser: String = if containsASCII(userAgent, "Edg/") { "Edge" }
            else if containsASCII(userAgent, "OPR/") || containsASCII(userAgent, "Opera") { "Opera" }
            else if containsASCII(userAgent, "Firefox/") { "Firefox" }
            else if containsASCII(userAgent, "Chrome/") { "Chrome" }
            else if containsASCII(userAgent, "Safari/") { "Safari" }
            else if containsASCII(userAgent, "curl/") { "curl" }
            else { "" }
        let system: String = if containsASCII(userAgent, "iPhone") { "iPhone" }
            else if containsASCII(userAgent, "iPad") { "iPad" }
            else if containsASCII(userAgent, "Android") { "Android" }
            else if containsASCII(userAgent, "Mac OS X") || containsASCII(userAgent, "Macintosh") { (touchPoints ?? 0) > 1 ? "iPad" : "macOS" }
            else if containsASCII(userAgent, "Windows") { "Windows" }
            else if containsASCII(userAgent, "Linux") { "Linux" }
            else { "" }
        return (browser, system)
    }

    private static func formatUserAgent(_ userAgent: String, browser: String, system: String) -> String {
        switch (browser.isEmpty, system.isEmpty) {
        case (false, false): return "\(browser) · \(system)"
        case (false, true): return browser
        case (true, false): return system
        case (true, true): return userAgent.count > 28 ? String(userAgent.prefix(28)) + "…" : userAgent
        }
    }

    /// Scans quoted tokens in a Sec-CH-UA header without allocating split arrays
    /// or compiling regular expressions.
    private static func brand(fromHints hints: String?) -> String? {
        guard let hints, !hints.isEmpty else { return nil }
        var hasEdge = false
        var hasOpera = false
        var hasChrome = false

        var result: String?
        hints.utf8.withContiguousStorageIfAvailable { buffer in
            result = scanHintBrands(buffer, hasEdge: &hasEdge, hasOpera: &hasOpera, hasChrome: &hasChrome)
        } ?? {
            let bytes = Array(hints.utf8)
            bytes.withUnsafeBufferPointer { buffer in
                result = scanHintBrands(buffer, hasEdge: &hasEdge, hasOpera: &hasOpera, hasChrome: &hasChrome)
            }
        }()

        if let result { return result }
        if hasEdge { return "Edge" }
        if hasOpera { return "Opera" }
        if hasChrome { return "Chrome" }
        return nil
    }

    private static func scanHintBrands(
        _ buffer: UnsafeBufferPointer<UInt8>,
        hasEdge: inout Bool,
        hasOpera: inout Bool,
        hasChrome: inout Bool
    ) -> String? {
        guard let base = buffer.baseAddress else { return nil }
        let rawBase = UnsafeRawPointer(base)
        let count = buffer.count
        var index = 0
        while index < count {
            guard let openPtr = memchr(base.advanced(by: index), 0x22, count - index) else { break }
            let spanStart = rawBase.distance(to: openPtr) + 1
            if let closePtr = memchr(base.advanced(by: spanStart), 0x22, count - spanStart) {
                let spanEnd = rawBase.distance(to: closePtr)
                if inspectHintSpan(buffer, start: spanStart, end: spanEnd, hasEdge: &hasEdge, hasOpera: &hasOpera, hasChrome: &hasChrome) {
                    return "Brave"
                }
                index = spanEnd + 1
            } else {
                // Preserve `components(separatedBy: "\"")` parity for an unclosed trailing quote.
                if inspectHintSpan(buffer, start: spanStart, end: count, hasEdge: &hasEdge, hasOpera: &hasOpera, hasChrome: &hasChrome) {
                    return "Brave"
                }
                break
            }
        }
        return nil
    }

    /// Returns true immediately if the highest-priority "Brave" brand matches.
    private static func inspectHintSpan(
        _ buffer: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int,
        hasEdge: inout Bool,
        hasOpera: inout Bool,
        hasChrome: inout Bool
    ) -> Bool {
        let len = end - start
        guard len >= 3 else { return false }
        if containsASCIICaseInsensitive(buffer, start: start, end: end, lowerNeedle: "brave") {
            return true
        }
        if !hasEdge, containsASCIICaseInsensitive(buffer, start: start, end: end, lowerNeedle: "edge") {
            hasEdge = true
        }
        if !hasOpera,
           containsASCIICaseInsensitive(buffer, start: start, end: end, lowerNeedle: "opr")
            || containsASCIICaseInsensitive(buffer, start: start, end: end, lowerNeedle: "opera") {
            hasOpera = true
        }
        if !hasChrome, containsASCIICaseInsensitive(buffer, start: start, end: end, lowerNeedle: "google chrome") {
            hasChrome = true
        }
        return false
    }

    static func containsASCII(_ haystack: String, _ needle: StaticString) -> Bool {
        let needleCount = needle.utf8CodeUnitCount
        guard needleCount > 0 else { return true }
        let matched: Bool? = haystack.utf8.withContiguousStorageIfAvailable { buf in
            containsExactBytes(buf, needle.utf8Start, needleCount)
        }
        if let matched { return matched }
        let bytes = Array(haystack.utf8)
        return bytes.withUnsafeBufferPointer { containsExactBytes($0, needle.utf8Start, needleCount) }
    }

    static func containsUTF8Substring(_ haystack: String, _ needle: String) -> Bool {
        guard !needle.isEmpty else { return true }
        let matched: Bool? = haystack.utf8.withContiguousStorageIfAvailable { hBuf -> Bool? in
            needle.utf8.withContiguousStorageIfAvailable { nBuf in
                guard let nBase = nBuf.baseAddress else { return true }
                return containsExactBytes(hBuf, nBase, nBuf.count)
            }
        } ?? nil
        if let matched { return matched }
        return haystack.range(of: needle) != nil
    }

    private static func containsExactBytes(
        _ haystack: UnsafeBufferPointer<UInt8>,
        _ needle: UnsafePointer<UInt8>,
        _ needleCount: Int
    ) -> Bool {
        let limit = haystack.count - needleCount
        guard limit >= 0, let hBase = haystack.baseAddress else { return false }
        let rawBase = UnsafeRawPointer(hBase)
        let first = Int32(needle[0])
        var offset = 0
        while offset <= limit {
            guard let found = memchr(hBase.advanced(by: offset), first, limit - offset + 1) else {
                return false
            }
            let pos = rawBase.distance(to: found)
            if needleCount == 1 || memcmp(hBase.advanced(by: pos + 1), needle.advanced(by: 1), needleCount - 1) == 0 {
                return true
            }
            offset = pos + 1
        }
        return false
    }

    private static func containsASCIICaseInsensitive(
        _ buffer: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int,
        lowerNeedle: StaticString
    ) -> Bool {
        let needleCount = lowerNeedle.utf8CodeUnitCount
        let limit = end - needleCount
        guard limit >= start, let base = buffer.baseAddress else { return false }
        let needle = lowerNeedle.utf8Start
        let first = needle[0]
        var i = start
        while i <= limit {
            var b = base[i]
            if b >= 0x41 && b <= 0x5A { b &+= 0x20 }
            if b == first {
                var j = 1
                while j < needleCount {
                    var c = base[i + j]
                    if c >= 0x41 && c <= 0x5A { c &+= 0x20 }
                    if c != needle[j] { break }
                    j += 1
                }
                if j == needleCount { return true }
            }
            i += 1
        }
        return false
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

    private struct FormatterKey: Hashable {
        let localeID: String
        let timeZoneID: String
    }

    private static let formatterLock = NSLock()
    private static let maxCachedFormatters = 32
    nonisolated(unsafe) private static var formatters: [FormatterKey: DateFormatter] = [:]

    /// Clears cached `DateFormatter`s when system 12h/24h, region, or time-zone settings change.
    nonisolated(unsafe) private static let formatterInvalidationObservers: [NSObjectProtocol] = {
        let names: [Notification.Name] = [
            NSLocale.currentLocaleDidChangeNotification,
            .NSSystemTimeZoneDidChange,
            UIApplication.significantTimeChangeNotification,
        ]
        return names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in
                invalidateFormatterCache()
            }
        }
    }()

    static func invalidateFormatterCache() {
        formatterLock.lock()
        formatters.removeAll(keepingCapacity: true)
        formatterLock.unlock()
    }

#if DEBUG
    static var cachedFormatterCountForTesting: Int {
        formatterLock.lock()
        defer { formatterLock.unlock() }
        return formatters.count
    }
#endif

    /// Formats while holding `formatterLock` so shared `DateFormatter` instances
    /// are never touched concurrently across threads.
    private static func formatShortDate(_ seconds: Int64, locale: Locale, timeZone: TimeZone) -> String {
        _ = formatterInvalidationObservers
        let key = FormatterKey(localeID: locale.identifier, timeZoneID: timeZone.identifier)
        formatterLock.lock()
        defer { formatterLock.unlock() }
        let formatter: DateFormatter
        if let cached = formatters[key] {
            formatter = cached
        } else {
            if formatters.count >= maxCachedFormatters {
                formatters.removeAll(keepingCapacity: true)
            }
            let created = DateFormatter()
            created.locale = locale
            created.timeZone = timeZone
            created.setLocalizedDateFormatFromTemplate("MMMdjmm")
            formatters[key] = created
            formatter = created
        }
        return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(seconds)))
    }
}
