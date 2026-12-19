import Foundation
import RctlRealtime

enum RemoteSystemTab: Int, CaseIterable, Sendable {
    case packages = 0
    case tweaks = 1
    case dylibs = 2

    var title: String {
        switch self {
        case .packages: "Packages"
        case .tweaks: "Tweaks"
        case .dylibs: "Dylibs"
        }
    }

    var searchPlaceholder: String {
        switch self {
        case .packages: "Search packages"
        case .tweaks: "Search tweaks or bundles"
        case .dylibs: "Search loaded libraries"
        }
    }
}

enum RemotePackageFilter: String, CaseIterable, Sendable {
    case user
    case expert
    case recent

    var title: String {
        switch self {
        case .user: "User"
        case .expert: "Expert"
        case .recent: "Recent"
        }
    }
}

enum RemotePackageSort: String, CaseIterable, Sendable {
    case name
    case installed
    case size

    var title: String {
        switch self {
        case .name: "Name"
        case .installed: "Recently installed"
        case .size: "Size"
        }
    }
}

enum RemoteTweakFilter: String, CaseIterable, Sendable {
    case all
    case enabled
    case disabled

    var title: String {
        switch self {
        case .all: "All"
        case .enabled: "Enabled"
        case .disabled: "Disabled"
        }
    }
}

enum RemoteDylibFilter: String, CaseIterable, Sendable {
    case all
    case injected
    case system

    var title: String {
        switch self {
        case .all: "All"
        case .injected: "Injected"
        case .system: "System"
        }
    }
}

enum RemoteSystemRow: Identifiable, Hashable, Sendable {
    case package(DevicePackage)
    case tweak(DeviceTweak)
    case dylib(DeviceDylib)

    var id: String {
        switch self {
        case let .package(pkg): "p:\(pkg.id)"
        case let .tweak(tweak): "t:\(tweak.path)"
        case let .dylib(dylib): "d:\(dylib.path)"
        }
    }
}

/// Pure filtering, sorting, and formatting logic for the System workspace.
enum RemoteSystemPresentation {
    private static let dateFormatterLock = NSLock()
    // Protected by `dateFormatterLock` for cross-thread formatting safety.
    nonisolated(unsafe) private static var dateFormatters: [String: DateFormatter] = [:]
    nonisolated(unsafe) private static let dateFormatterObservers: [NSObjectProtocol] = {
        let center = NotificationCenter.default
        return [
            center.addObserver(forName: NSLocale.currentLocaleDidChangeNotification, object: nil, queue: nil) { _ in
                invalidateDateFormatterCache()
            },
            center.addObserver(forName: .NSSystemTimeZoneDidChange, object: nil, queue: nil) { _ in
                invalidateDateFormatterCache()
            },
        ]
    }()

    static func invalidateDateFormatterCache() {
        dateFormatterLock.lock()
        dateFormatters.removeAll(keepingCapacity: true)
        dateFormatterLock.unlock()
    }

    static func filterPackages(
        _ packages: [DevicePackage],
        query: String,
        filter: RemotePackageFilter,
        sort: RemotePackageSort
    ) -> [DevicePackage] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let asciiNeedle = asciiLowercasedBytesIfASCII(trimmed)
        let lowerNeedle = asciiNeedle == nil ? trimmed.lowercased() : ""
        let onlyUser = filter == .user

        var list: [DevicePackage] = []
        list.reserveCapacity(packages.count)
        if trimmed.isEmpty {
            if onlyUser {
                for pkg in packages where pkg.isUserPackage { list.append(pkg) }
            } else {
                list = packages
            }
        } else if let asciiNeedle {
            for pkg in packages {
                if onlyUser && !pkg.isUserPackage { continue }
                if containsASCII(pkg.name, lowerNeedle: asciiNeedle)
                    || containsASCII(pkg.id, lowerNeedle: asciiNeedle)
                    || containsASCII(pkg.section, lowerNeedle: asciiNeedle)
                    || containsASCII(pkg.author, lowerNeedle: asciiNeedle)
                    || containsASCII(pkg.description, lowerNeedle: asciiNeedle) {
                    list.append(pkg)
                }
            }
        } else {
            for pkg in packages {
                if onlyUser && !pkg.isUserPackage { continue }
                if pkg.name.lowercased().contains(lowerNeedle)
                    || pkg.id.lowercased().contains(lowerNeedle)
                    || pkg.section.lowercased().contains(lowerNeedle)
                    || pkg.author.lowercased().contains(lowerNeedle)
                    || pkg.description.lowercased().contains(lowerNeedle) {
                    list.append(pkg)
                }
            }
        }

        let effectiveSort: RemotePackageSort = filter == .recent ? .installed : sort
        switch effectiveSort {
        case .name:
            list.sort {
                let cmp = compareCaseInsensitive($0.name, $1.name)
                return cmp == .orderedSame ? $0.id < $1.id : cmp == .orderedAscending
            }
        case .installed:
            list.sort {
                if $0.installed != $1.installed { return $0.installed > $1.installed }
                return compareCaseInsensitive($0.name, $1.name) == .orderedAscending
            }
        case .size:
            list.sort {
                if $0.size != $1.size { return $0.size > $1.size }
                return compareCaseInsensitive($0.name, $1.name) == .orderedAscending
            }
        }
        return list
    }

    static func filterTweaks(
        _ tweaks: [DeviceTweak],
        query: String,
        filter: RemoteTweakFilter
    ) -> [DeviceTweak] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let asciiNeedle = asciiLowercasedBytesIfASCII(trimmed)
        let lowerNeedle = asciiNeedle == nil ? trimmed.lowercased() : ""

        var list: [DeviceTweak] = []
        list.reserveCapacity(tweaks.count)
        for tweak in tweaks {
            switch filter {
            case .all: break
            case .enabled: if !tweak.enabled { continue }
            case .disabled: if tweak.enabled { continue }
            }
            if !trimmed.isEmpty {
                let matches: Bool
                if let asciiNeedle {
                    matches = containsASCII(tweak.name, lowerNeedle: asciiNeedle)
                        || containsASCII(tweak.path, lowerNeedle: asciiNeedle)
                        || tweak.bundles.contains { containsASCII($0, lowerNeedle: asciiNeedle) }
                        || tweak.executables.contains { containsASCII($0, lowerNeedle: asciiNeedle) }
                } else {
                    matches = tweak.name.lowercased().contains(lowerNeedle)
                        || tweak.path.lowercased().contains(lowerNeedle)
                        || tweak.bundles.contains { $0.lowercased().contains(lowerNeedle) }
                        || tweak.executables.contains { $0.lowercased().contains(lowerNeedle) }
                }
                if !matches { continue }
            }
            list.append(tweak)
        }
        list.sort {
            let cmp = compareCaseInsensitive($0.name, $1.name)
            return cmp == .orderedSame ? $0.path < $1.path : cmp == .orderedAscending
        }
        return list
    }

    static func filterDylibs(
        _ dylibs: [DeviceDylib],
        query: String,
        filter: RemoteDylibFilter
    ) -> [DeviceDylib] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let asciiNeedle = asciiLowercasedBytesIfASCII(trimmed)
        let lowerNeedle = asciiNeedle == nil ? trimmed.lowercased() : ""

        var list: [DeviceDylib] = []
        list.reserveCapacity(dylibs.count)
        for dylib in dylibs {
            switch filter {
            case .all: break
            case .injected: if !dylib.injected { continue }
            case .system: if dylib.injected { continue }
            }
            if !trimmed.isEmpty {
                let matches: Bool
                if let asciiNeedle {
                    matches = containsASCII(dylib.name, lowerNeedle: asciiNeedle)
                        || containsASCII(dylib.path, lowerNeedle: asciiNeedle)
                } else {
                    matches = dylib.name.lowercased().contains(lowerNeedle)
                        || dylib.path.lowercased().contains(lowerNeedle)
                }
                if !matches { continue }
            }
            list.append(dylib)
        }
        list.sort {
            let cmp = compareCaseInsensitive($0.name, $1.name)
            return cmp == .orderedSame ? $0.path < $1.path : cmp == .orderedAscending
        }
        return list
    }

    static func formatBytes(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "" }
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1_048_576 { return "\(Int((Double(bytes) / 1024.0).rounded())) KB" }
        let tenths = Int64(((Double(bytes) / 1_048_576.0) * 10.0).rounded(.toNearestOrEven))
        return "\(tenths / 10).\(tenths % 10) MB"
    }

    static func targetSummary(for tweak: DeviceTweak) -> String {
        let total = tweak.bundles.count + tweak.executables.count
        if total == 0 { return "Global · no filter" }
        if !tweak.bundles.isEmpty && tweak.executables.isEmpty {
            return tweak.bundles.count == 1 ? "1 app" : "\(tweak.bundles.count) apps"
        }
        return total == 1 ? "1 target" : "\(total) targets"
    }

    static func formatInstallDate(_ unixSeconds: Int64, locale: Locale = .current) -> String? {
        guard unixSeconds > 0 else { return nil }
        _ = dateFormatterObservers
        let key = locale.identifier
        dateFormatterLock.lock()
        defer { dateFormatterLock.unlock() }
        let formatter: DateFormatter
        if let existing = dateFormatters[key] {
            formatter = existing
        } else {
            if dateFormatters.count >= 8 {
                dateFormatters.removeAll(keepingCapacity: true)
            }
            let created = DateFormatter()
            created.locale = locale
            created.timeZone = .autoupdatingCurrent
            created.dateStyle = .medium
            created.timeStyle = .none
            dateFormatters[key] = created
            formatter = created
        }
        return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(unixSeconds)))
    }

    static func hostOf(_ url: URL?) -> String? {
        guard let host = url?.host, !host.isEmpty else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    // MARK: - Fast ASCII helpers

    private static func asciiLowercasedBytesIfASCII(_ text: String) -> [UInt8]? {
        guard !text.isEmpty else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.utf8.count)
        for byte in text.utf8 {
            if byte >= 0x80 { return nil }
            bytes.append((byte >= 0x41 && byte <= 0x5A) ? (byte &+ 0x20) : byte)
        }
        return bytes
    }

    private static func containsASCII(_ haystack: String, lowerNeedle: [UInt8]) -> Bool {
        let needleCount = lowerNeedle.count
        guard needleCount > 0 else { return true }
        let fast: Bool? = haystack.utf8.withContiguousStorageIfAvailable { buf -> Bool? in
            let count = buf.count
            guard count >= needleCount else { return false }
            let first = lowerNeedle[0]
            let limit = count &- needleCount
            var i = 0
            while i <= limit {
                let b = buf[i]
                if b >= 0x80 { return nil }
                let lb = (b >= 0x41 && b <= 0x5A) ? (b &+ 0x20) : b
                if lb == first {
                    var matched = true
                    var j = 1
                    while j < needleCount {
                        let hb = buf[i &+ j]
                        if hb >= 0x80 { return nil }
                        let lhb = (hb >= 0x41 && hb <= 0x5A) ? (hb &+ 0x20) : hb
                        if lhb != lowerNeedle[j] {
                            matched = false
                            break
                        }
                        j &+= 1
                    }
                    if matched { return true }
                }
                i &+= 1
            }
            // Scan tail for non-ASCII so non-ASCII strings with late combining marks fall back cleanly.
            var tail = limit &+ 1
            while tail < count {
                if buf[tail] >= 0x80 { return nil }
                tail &+= 1
            }
            return false
        } ?? nil
        if let fast { return fast }
        return haystack.lowercased().contains(String(decoding: lowerNeedle, as: UTF8.self))
    }

    private static func compareCaseInsensitive(_ lhs: String, _ rhs: String) -> ComparisonResult {
        if let result = lhs.utf8.withContiguousStorageIfAvailable({ a -> ComparisonResult? in
            rhs.utf8.withContiguousStorageIfAvailable { b -> ComparisonResult? in
                let n = a.count
                let m = b.count
                let limit = n < m ? n : m
                var i = 0
                while i < limit {
                    let ca = a[i]
                    let cb = b[i]
                    if ca >= 0x80 || cb >= 0x80 { return nil }
                    let la = (ca >= 0x41 && ca <= 0x5A) ? (ca &+ 0x20) : ca
                    let lb = (cb >= 0x41 && cb <= 0x5A) ? (cb &+ 0x20) : cb
                    if la != lb {
                        return la < lb ? .orderedAscending : .orderedDescending
                    }
                    i &+= 1
                }
                if n != m {
                    return n < m ? .orderedAscending : .orderedDescending
                }
                return .orderedSame
            } ?? nil
        }), let unwrapped = result {
            return unwrapped
        }
        return lhs.localizedCaseInsensitiveCompare(rhs)
    }
}
