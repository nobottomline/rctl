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
    static func filterPackages(
        _ packages: [DevicePackage],
        query: String,
        filter: RemotePackageFilter,
        sort: RemotePackageSort
    ) -> [DevicePackage] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var list = packages
        if filter == .user {
            list = list.filter(\.isUserPackage)
        }
        if !needle.isEmpty {
            list = list.filter { pkg in
                pkg.name.lowercased().contains(needle)
                    || pkg.id.lowercased().contains(needle)
                    || pkg.section.lowercased().contains(needle)
                    || pkg.author.lowercased().contains(needle)
                    || pkg.description.lowercased().contains(needle)
            }
        }
        let effectiveSort: RemotePackageSort = filter == .recent ? .installed : sort
        switch effectiveSort {
        case .name:
            list.sort {
                let cmp = $0.name.localizedCaseInsensitiveCompare($1.name)
                return cmp == .orderedSame ? $0.id < $1.id : cmp == .orderedAscending
            }
        case .installed:
            list.sort {
                if $0.installed != $1.installed { return $0.installed > $1.installed }
                return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
        case .size:
            list.sort {
                if $0.size != $1.size { return $0.size > $1.size }
                return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
        }
        return list
    }

    static func filterTweaks(
        _ tweaks: [DeviceTweak],
        query: String,
        filter: RemoteTweakFilter
    ) -> [DeviceTweak] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var list = tweaks
        switch filter {
        case .all: break
        case .enabled: list = list.filter(\.enabled)
        case .disabled: list = list.filter { !$0.enabled }
        }
        if !needle.isEmpty {
            list = list.filter { tweak in
                tweak.name.lowercased().contains(needle)
                    || tweak.path.lowercased().contains(needle)
                    || tweak.bundles.contains { $0.lowercased().contains(needle) }
                    || tweak.executables.contains { $0.lowercased().contains(needle) }
            }
        }
        return list.sorted {
            let cmp = $0.name.localizedCaseInsensitiveCompare($1.name)
            return cmp == .orderedSame ? $0.path < $1.path : cmp == .orderedAscending
        }
    }

    static func filterDylibs(
        _ dylibs: [DeviceDylib],
        query: String,
        filter: RemoteDylibFilter
    ) -> [DeviceDylib] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var list = dylibs
        switch filter {
        case .all: break
        case .injected: list = list.filter(\.injected)
        case .system: list = list.filter { !$0.injected }
        }
        if !needle.isEmpty {
            list = list.filter { dylib in
                dylib.name.lowercased().contains(needle)
                    || dylib.path.lowercased().contains(needle)
            }
        }
        return list.sorted {
            let cmp = $0.name.localizedCaseInsensitiveCompare($1.name)
            return cmp == .orderedSame ? $0.path < $1.path : cmp == .orderedAscending
        }
    }

    static func formatBytes(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "" }
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1_048_576 { return "\(Int((Double(bytes) / 1024.0).rounded())) KB" }
        return String(format: "%.1f MB", locale: Locale(identifier: "en_US_POSIX"), Double(bytes) / 1_048_576.0)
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
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(unixSeconds)))
    }

    static func hostOf(_ url: URL?) -> String? {
        guard let host = url?.host, !host.isEmpty else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}
