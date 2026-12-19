import Foundation
import RctlRealtime

enum RemoteSystemError: LocalizedError, Equatable {
    case unavailable(RemoteFeatureBlock)
    /// The device answered but reported that the tweak did not change.
    case tweakNotChanged(String)
    /// The relay names tweaks by a restricted file name; this one is outside it.
    case unsupportedTweakName(String)

    var errorDescription: String? {
        switch self {
        case let .unavailable(block): block.message
        case let .tweakNotChanged(name): "The device did not change \(name). The list shows its current state."
        case let .unsupportedTweakName(name):
            "\(name) cannot be changed over the relay because of its file name. It works on a local network connection."
        }
    }
}

@MainActor
protocol RemoteSystemServicing: AnyObject {
    func packages() async throws -> [DevicePackage]
    func packageMeta(id: String) async throws -> DevicePackageMeta
    func packageFiles(id: String) async throws -> [String]
    func packageOwner(path: String) async throws -> String?
    func tweaks() async throws -> [DeviceTweak]
    func dylibs() async throws -> DeviceDylibList
    func toggleTweak(path: String, enabled: Bool) async throws -> DeviceTweakToggleResult
    func removePackage(id: String) async throws -> DevicePackageRemoveResult
    func respring() async throws
}

@MainActor
final class LiveRemoteSystemService: RemoteSystemServicing {
    private let services: RemoteDeviceServices

    init(services: RemoteDeviceServices) {
        self.services = services
    }

    private func client(for capability: RemoteCapability) throws -> LocalDeviceHTTP {
        if case let .unavailable(block) = services.availability(of: capability) {
            throw RemoteSystemError.unavailable(block)
        }
        guard let http = services.http(for: capability) else {
            throw RemoteSystemError.unavailable(.localNetworkOnly)
        }
        return http
    }

    func packages() async throws -> [DevicePackage] {
        try await client(for: .system).packages()
    }

    func packageMeta(id: String) async throws -> DevicePackageMeta {
        try await client(for: .system).packageMeta(id: id)
    }

    func packageFiles(id: String) async throws -> [String] {
        try await client(for: .system).packageFiles(id: id)
    }

    func packageOwner(path: String) async throws -> String? {
        try await client(for: .system).packageOwner(path: path)
    }

    func tweaks() async throws -> [DeviceTweak] {
        try await client(for: .system).tweaks()
    }

    func dylibs() async throws -> DeviceDylibList {
        try await client(for: .system).dylibs()
    }

    func toggleTweak(path: String, enabled: Bool) async throws -> DeviceTweakToggleResult {
        try await client(for: .systemDestructive).toggleTweak(path: path, enabled: enabled)
    }

    func removePackage(id: String) async throws -> DevicePackageRemoveResult {
        try await client(for: .systemDestructive).removePackage(id: id)
    }

    func respring() async throws {
        try await client(for: .respring).respring()
    }
}

/// Stateful in-memory synthetic System service for Debug demo and UI tests.
@MainActor
final class DemoRemoteSystemService: RemoteSystemServicing {
    private var storedPackages: [DevicePackage]
    private var storedTweaks: [DeviceTweak]
    private var storedDylibs: [DeviceDylib]
    private var filesByPackage: [String: [String]]
    private var metaByPackage: [String: DevicePackageMeta]

    init() {
        let baseTime: Int64 = 1_760_000_000
        storedPackages = [
            DevicePackage(
                id: "com.example.rctl",
                name: "rctl",
                version: "0.4.0",
                section: "Networking",
                author: "rctl contributors <dev@example.net>",
                description: "Remote screen, input, and system control daemon.",
                size: 2_840_576,
                role: "",
                homepage: "https://example.net/rctl",
                depiction: "https://repo.example.net/depictions/rctl",
                installed: baseTime - 3_600
            ),
            DevicePackage(
                id: "com.example.springgrid",
                name: "SpringGrid",
                version: "2.1.4",
                section: "Tweaks",
                author: "Taylor Kim <taylor@example.net>",
                description: "Adjusts Home Screen icon spacing and dock alignment.",
                size: 184_320,
                role: "",
                homepage: "https://repo.example.net/springgrid",
                depiction: "https://repo.example.net/depictions/springgrid",
                installed: baseTime - 86_400
            ),
            DevicePackage(
                id: "com.example.quietstatus",
                name: "QuietStatus",
                version: "1.0.8",
                section: "Tweaks",
                author: "Jordan Lee <jordan@example.net>",
                description: "Minimal status bar indicators for tablet displays.",
                size: 98_304,
                role: "",
                depiction: "https://repo.example.net/depictions/quietstatus",
                installed: baseTime - 172_800
            ),
            DevicePackage(
                id: "com.example.focusdim",
                name: "FocusDim",
                version: "1.3.0",
                section: "Tweaks",
                author: "Sam Patel",
                description: "Automatically lowers screen backlight during idle periods.",
                size: 131_072,
                role: "",
                installed: baseTime - 432_000
            ),
            DevicePackage(
                id: "com.example.audiohud",
                name: "AudioHUD",
                version: "3.0.1",
                section: "Tweaks",
                author: "Morgan Rivera",
                description: "Compact corner volume overlay with numeric percentage.",
                size: 212_992,
                role: "",
                homepage: "https://repo.example.net/audiohud",
                installed: baseTime - 604_800
            ),
            DevicePackage(
                id: "com.example.netdiag",
                name: "NetDiag CLI",
                version: "1.5.2",
                section: "Networking",
                author: "Alex Chen",
                description: "Command-line route and latency inspection utilities.",
                size: 540_672,
                role: "",
                installed: baseTime - 1_209_600
            ),
            DevicePackage(
                id: "com.example.openssh",
                name: "OpenSSH Server",
                version: "9.3p2",
                section: "Networking",
                author: "OpenBSD Project",
                description: "Secure remote shell daemon and SFTP subsystem.",
                size: 4_194_304,
                role: "",
                installed: baseTime - 2_592_000
            ),
            DevicePackage(
                id: "org.example.sileo",
                name: "Sileo",
                version: "2.5.1",
                section: "Packaging",
                author: "Sileo Team",
                description: "Modern APT package manager for jailbroken iOS.",
                size: 6_291_456,
                role: "cydia",
                installed: baseTime - 3_456_000
            ),
            DevicePackage(
                id: "org.example.libhooker",
                name: "libhooker",
                version: "1.6.9",
                section: "System",
                author: "CoolStar",
                description: "Dynamic library injection and hooking runtime.",
                size: 389_120,
                role: "developer",
                installed: baseTime - 3_456_000
            ),
            DevicePackage(
                id: "org.example.dpkg",
                name: "dpkg",
                version: "1.21.22",
                section: "Packaging",
                author: "Debian Project",
                description: "Low-level package database and installation tool.",
                size: 1_966_080,
                role: "hacker",
                installed: baseTime - 3_456_000
            ),
            DevicePackage(
                id: "org.example.coreutils",
                name: "Core Utilities",
                version: "9.3",
                section: "Utilities",
                author: "GNU Project",
                description: "Standard file, shell, and text command-line tools.",
                size: 5_242_880,
                role: "hacker",
                installed: baseTime - 3_456_000
            ),
            DevicePackage(
                id: "com.example.termtools",
                name: "TermTools",
                version: "0.9.4",
                section: "Utilities",
                author: "Casey Brooks",
                description: "Shell helpers for tmux, zsh, and log inspection.",
                size: 327_680,
                role: "developer",
                installed: baseTime - 900_000
            ),
        ]

        storedTweaks = [
            DeviceTweak(
                name: "SpringGrid",
                path: "/Library/MobileSubstrate/DynamicLibraries/SpringGrid.dylib",
                bundles: ["com.apple.springboard"],
                executables: [],
                size: 94_208,
                present: true,
                enabled: true
            ),
            DeviceTweak(
                name: "QuietStatus",
                path: "/Library/MobileSubstrate/DynamicLibraries/QuietStatus.dylib",
                bundles: ["com.apple.springboard", "com.apple.UIKit"],
                executables: [],
                size: 61_440,
                present: true,
                enabled: true
            ),
            DeviceTweak(
                name: "FocusDim",
                path: "/Library/MobileSubstrate/DynamicLibraries/FocusDim.dylib.disabled",
                bundles: ["com.apple.springboard"],
                executables: ["backboardd"],
                size: 77_824,
                present: true,
                enabled: false
            ),
            DeviceTweak(
                name: "AudioHUD",
                path: "/Library/MobileSubstrate/DynamicLibraries/AudioHUD.dylib",
                bundles: ["com.apple.springboard", "com.apple.MediaRemoteUI"],
                executables: ["mediaserverd"],
                size: 118_784,
                present: true,
                enabled: true
            ),
            DeviceTweak(
                name: "rctlSB",
                path: "/Library/MobileSubstrate/DynamicLibraries/rctlSB.dylib",
                bundles: ["com.apple.springboard"],
                executables: [],
                size: 245_760,
                present: true,
                enabled: true
            ),
            DeviceTweak(
                name: "GlobalFontHelper",
                path: "/Library/MobileSubstrate/DynamicLibraries/GlobalFontHelper.dylib",
                bundles: [],
                executables: [],
                size: 0,
                present: false,
                enabled: true
            ),
        ]

        storedDylibs = [
            DeviceDylib(name: "libhooker.dylib", path: "/Library/Frameworks/libhooker.dylib", size: 286_720, injected: true),
            DeviceDylib(name: "rctlSB.dylib", path: "/Library/MobileSubstrate/DynamicLibraries/rctlSB.dylib", size: 245_760, injected: true),
            DeviceDylib(name: "SpringGrid.dylib", path: "/Library/MobileSubstrate/DynamicLibraries/SpringGrid.dylib", size: 94_208, injected: true),
            DeviceDylib(name: "AudioHUD.dylib", path: "/Library/MobileSubstrate/DynamicLibraries/AudioHUD.dylib", size: 118_784, injected: true),
            DeviceDylib(name: "Foundation", path: "/System/Library/Frameworks/Foundation.framework/Foundation", size: 4_812_800, injected: false),
            DeviceDylib(name: "UIKitCore", path: "/System/Library/PrivateFrameworks/UIKitCore.framework/UIKitCore", size: 18_432_000, injected: false),
            DeviceDylib(name: "libSystem.B.dylib", path: "/usr/lib/libSystem.B.dylib", size: 122_880, injected: false),
            DeviceDylib(name: "libobjc.A.dylib", path: "/usr/lib/libobjc.A.dylib", size: 430_080, injected: false),
        ]

        filesByPackage = [
            "com.example.rctl": [
                "/usr/libexec/rctld",
                "/Library/LaunchDaemons/com.example.rctl.plist",
                "/Library/MobileSubstrate/DynamicLibraries/rctlSB.dylib",
                "/Library/MobileSubstrate/DynamicLibraries/rctlSB.plist",
            ],
            "com.example.springgrid": [
                "/Library/MobileSubstrate/DynamicLibraries/SpringGrid.dylib",
                "/Library/MobileSubstrate/DynamicLibraries/SpringGrid.plist",
                "/Library/PreferenceBundles/SpringGridPrefs.bundle/SpringGridPrefs",
            ],
            "com.example.quietstatus": [
                "/Library/MobileSubstrate/DynamicLibraries/QuietStatus.dylib",
                "/Library/MobileSubstrate/DynamicLibraries/QuietStatus.plist",
            ],
            "com.example.focusdim": [
                "/Library/MobileSubstrate/DynamicLibraries/FocusDim.dylib",
                "/Library/MobileSubstrate/DynamicLibraries/FocusDim.plist",
            ],
            "com.example.audiohud": [
                "/Library/MobileSubstrate/DynamicLibraries/AudioHUD.dylib",
                "/Library/MobileSubstrate/DynamicLibraries/AudioHUD.plist",
            ],
            "org.example.libhooker": [
                "/Library/Frameworks/libhooker.dylib",
                "/usr/lib/libhooker.dylib",
            ],
        ]

        metaByPackage = [
            "com.example.springgrid": DevicePackageMeta(
                depiction: "https://repo.example.net/depictions/springgrid",
                homepage: "https://repo.example.net/springgrid",
                description: "Fine-grained layout controls for Home Screen columns, rows, and dock margins on iPad and iPhone.",
                author: "Taylor Kim <taylor@example.net>",
                maintainer: "Example Repo <repo@example.net>",
                section: "Tweaks",
                version: "2.1.4"
            ),
            "com.example.rctl": DevicePackageMeta(
                depiction: "https://repo.example.net/depictions/rctl",
                homepage: "https://example.net/rctl",
                description: "Native WebRTC screen capture, remote input, audio, camera, and system management daemon.",
                author: "rctl contributors",
                maintainer: "rctl maintainers",
                section: "Networking",
                version: "0.4.0"
            ),
        ]
    }

    func packages() async throws -> [DevicePackage] { storedPackages }

    func packageMeta(id: String) async throws -> DevicePackageMeta {
        _ = try DeviceSystemValidation.validatePackageID(id)
        return metaByPackage[id] ?? DevicePackageMeta()
    }

    func packageFiles(id: String) async throws -> [String] {
        _ = try DeviceSystemValidation.validatePackageID(id)
        return filesByPackage[id] ?? ["/var/lib/dpkg/info/\(id).list"]
    }

    func packageOwner(path: String) async throws -> String? {
        let valid = try DeviceSystemValidation.validateDevicePath(path)
        let normalized = valid.hasSuffix(".disabled") ? String(valid.dropLast(".disabled".count)) : valid
        for (pkgID, files) in filesByPackage where files.contains(normalized) {
            return pkgID
        }
        return nil
    }

    func tweaks() async throws -> [DeviceTweak] { storedTweaks }

    func dylibs() async throws -> DeviceDylibList {
        DeviceDylibList(process: "rctld", dylibs: storedDylibs)
    }

    func toggleTweak(path: String, enabled: Bool) async throws -> DeviceTweakToggleResult {
        let valid = try DeviceSystemValidation.validateTweakPath(path)
        guard let idx = storedTweaks.firstIndex(where: { $0.path == valid }) else {
            return DeviceTweakToggleResult(ok: true, enabled: enabled)
        }
        let current = storedTweaks[idx]
        let basePath = current.path.hasSuffix(".disabled")
            ? String(current.path.dropLast(".disabled".count))
            : current.path
        let nextPath = enabled ? basePath : basePath + ".disabled"
        storedTweaks[idx] = DeviceTweak(
            name: current.name,
            path: nextPath,
            bundles: current.bundles,
            executables: current.executables,
            size: current.size,
            present: current.present,
            enabled: enabled
        )
        return DeviceTweakToggleResult(ok: true, enabled: enabled)
    }

    func removePackage(id: String) async throws -> DevicePackageRemoveResult {
        let valid = try DeviceSystemValidation.validatePackageID(id)
        storedPackages.removeAll { $0.id == valid }
        if let owned = filesByPackage.removeValue(forKey: valid) {
            let ownedSet = Set(owned)
            storedTweaks.removeAll { tweak in
                let normalized = tweak.path.hasSuffix(".disabled")
                    ? String(tweak.path.dropLast(".disabled".count))
                    : tweak.path
                return ownedSet.contains(normalized)
            }
        }
        return DevicePackageRemoveResult(ok: true, output: "Removing \(valid) ...")
    }

    func respring() async throws {}
}
