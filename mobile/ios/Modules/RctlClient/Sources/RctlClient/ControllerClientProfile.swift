import CryptoKit
import Foundation

/// Static facts a controller reports about itself. Sent once after pairing and
/// again only when the fingerprint changes (an OS or app update), never on a
/// schedule after a compatible schema acknowledgement. Field names and bounds mirror the relay whitelist; the relay drops
/// unknown keys, so adding a field here is backward compatible.
public struct ControllerClientProfile: Codable, Equatable, Sendable {
    /// Bumped when the accepted field contract changes, including additive keys.
    public static let schemaVersion: Int64 = 2

    public var schemaVersion: Int64? = Self.schemaVersion
    public var protocolMajor: Int64?
    public var protocolMinor: Int64?
    public var buildRevision: String?
    public var installChannel: String?
    /// What this build of the app can do, as stable lowercase tokens. The relay
    /// stores them so a future server can decide per controller instead of
    /// guessing from `app_version`.
    public var capabilities: [String] = []
    public var model: String?
    public var modelName: String?
    public var idiom: String?
    public var systemName: String?
    public var systemVersion: String?
    public var osBuild: String?
    public var appVersion: String?
    public var appBuild: String?
    public var bundleID: String?
    public var deviceName: String?
    public var locale: String?
    public var language: String?
    public var timezone: String?
    public var screen: String?
    public var cpuCount: Int64?
    public var memoryBytes: Int64?
    public var diskBytes: Int64?

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case protocolMajor = "protocol_major"
        case protocolMinor = "protocol_minor"
        case buildRevision = "build_revision"
        case installChannel = "install_channel"
        case capabilities
        case model
        case modelName = "model_name"
        case idiom
        case systemName = "system_name"
        case systemVersion = "system_version"
        case osBuild = "os_build"
        case appVersion = "app_version"
        case appBuild = "app_build"
        case bundleID = "bundle_id"
        case deviceName = "device_name"
        case locale, language, timezone, screen
        case cpuCount = "cpu_count"
        case memoryBytes = "memory_bytes"
        case diskBytes = "disk_bytes"
    }

    private static let canonicalEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    /// A copy with every string trimmed and truncated to the relay bounds.
    public func bounded() -> ControllerClientProfile {
        var copy = self
        @inline(__always)
        func clamp(_ value: String?, _ limit: Int) -> String? {
            guard let value, !value.isEmpty else { return nil }
            var copyStr = value
            let fastClean: Bool = copyStr.withUTF8 { utf8 in
                let len = utf8.count
                guard len > 0, utf8[0] > 0x20, utf8[len &- 1] > 0x20 else { return false }
                for idx in 0..<len {
                    let b = utf8[idx]
                    if b < 0x20 || b >= 0x7F { return false }
                }
                return true
            }
            if fastClean {
                if value.utf8.count <= limit { return value }
                return String(value.unicodeScalars.prefix(limit))
            }
            let rawTrimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawTrimmed.isEmpty else { return nil }
            let trimmed: String
            if rawTrimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
                trimmed = rawTrimmed.components(separatedBy: .controlCharacters).joined(separator: " ")
            } else {
                trimmed = rawTrimmed
            }
            guard !trimmed.isEmpty else { return nil }
            return trimmed.unicodeScalars.count > limit
                ? String(String.UnicodeScalarView(trimmed.unicodeScalars.prefix(limit)))
                : trimmed
        }
        copy.model = clamp(model, 64)
        copy.modelName = clamp(modelName, 80)
        copy.idiom = clamp(idiom, 16)
        copy.systemName = clamp(systemName, 32)
        copy.systemVersion = clamp(systemVersion, 32)
        copy.osBuild = clamp(osBuild, 32)
        copy.appVersion = clamp(appVersion, 32)
        copy.appBuild = clamp(appBuild, 32)
        copy.bundleID = clamp(bundleID, 128)
        copy.deviceName = clamp(deviceName, 80)
        copy.locale = clamp(locale, 32)
        copy.language = clamp(language, 32)
        copy.timezone = clamp(timezone, 64)
        copy.screen = clamp(screen, 48)
        copy.installChannel = clamp(installChannel, 24)
        copy.buildRevision = clamp(buildRevision, 64)
        let maxInt: Int64 = 1 << 53
        if let v = copy.cpuCount, v < 0 || v > maxInt { copy.cpuCount = nil }
        if let v = copy.memoryBytes, v < 0 || v > maxInt { copy.memoryBytes = nil }
        if let v = copy.diskBytes, v < 0 || v > maxInt { copy.diskBytes = nil }
        if let v = copy.protocolMajor, v < 0 || v > maxInt { copy.protocolMajor = nil }
        if let v = copy.protocolMinor, v < 0 || v > maxInt { copy.protocolMinor = nil }
        if let v = copy.schemaVersion, v < 0 || v > maxInt { copy.schemaVersion = nil }

        if !capabilities.isEmpty {
            var seen = Set<String>(minimumCapacity: min(capabilities.count, 32))
            var cleaned: [String] = []
            cleaned.reserveCapacity(min(capabilities.count, 32))
            for raw in capabilities {
                guard let normalized = Self.normalizeCapabilityToken(raw) else { continue }
                if seen.insert(normalized).inserted {
                    cleaned.append(normalized)
                }
            }
            cleaned.sort()
            if cleaned.count > 32 {
                cleaned.removeLast(cleaned.count - 32)
            }
            copy.capabilities = cleaned
        }
        return copy
    }

    /// Trims, lowercases, and validates `^[a-z0-9][a-z0-9_.:-]{0,31}$` without regex overhead.
    private static func normalizeCapabilityToken(_ input: String) -> String? {
        var copy = input
        // Fast ASCII trim + lowercase + validation
        enum FastResult { case valid(String), invalid, fallback }
        let fast: FastResult = copy.withUTF8 { utf8 in
            var start = 0
            var end = utf8.count
            while start < end {
                let b = utf8[start]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { start &+= 1 }
                else if b >= 0x80 { return .fallback }
                else { break }
            }
            while end > start {
                let b = utf8[end &- 1]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { end &-= 1 }
                else if b >= 0x80 { return .fallback }
                else { break }
            }
            let len = end &- start
            guard len >= 1, len <= 32 else { return .invalid }
            var needsLower = false
            for idx in start..<end {
                let raw = utf8[idx]
                let b: UInt8
                if raw >= 0x41 && raw <= 0x5A {
                    b = raw &+ 0x20
                    needsLower = true
                } else {
                    b = raw
                }
                let isLowerAlnum = (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39)
                if idx == start {
                    guard isLowerAlnum else { return .invalid }
                } else {
                    guard isLowerAlnum || b == 0x5F || b == 0x2E || b == 0x3A || b == 0x2D else {
                        return .invalid
                    }
                }
            }
            if !needsLower && start == 0 && end == utf8.count {
                return .valid(input)
            }
            var stack: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0) // 32 bytes
            return .valid(withUnsafeMutableBytes(of: &stack) { rawBuf in
                let dst = rawBuf.baseAddress!.assumingMemoryBound(to: UInt8.self)
                for offset in 0..<len {
                    let b = utf8[start &+ offset]
                    dst[offset] = (b >= 0x41 && b <= 0x5A) ? (b &+ 0x20) : b
                }
                return String(decoding: UnsafeBufferPointer(start: dst, count: len), as: UTF8.self)
            })
        }
        switch fast {
        case let .valid(value): return value
        case .invalid: return nil
        case .fallback:
            var trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let valid: Bool = trimmed.withUTF8 { utf8 in
                guard utf8.count >= 1, utf8.count <= 32 else { return false }
                for idx in 0..<utf8.count {
                    let b = utf8[idx]
                    let isLowerAlnum = (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39)
                    if idx == 0 {
                        guard isLowerAlnum else { return false }
                    } else {
                        guard isLowerAlnum || b == 0x5F || b == 0x2E || b == 0x3A || b == 0x2D else {
                            return false
                        }
                    }
                }
                return true
            }
            return valid ? trimmed : nil
        }
    }

    /// Canonical JSON (sorted keys, no nulls) used both on the wire and for the
    /// change fingerprint stored per relay.
    public func canonicalJSON() throws -> Data {
        try Self.canonicalEncoder.encode(bounded())
    }

    public var fingerprint: String {
        guard let data = try? canonicalJSON() else { return "" }
        return Base64URL.encode(SHA256.hash(data: data))
    }
}

/// Dynamic facts carried by the presence heartbeat while the app is in the
/// foreground. Reports are linked to the persistent controller identity.
public struct ControllerTelemetry: Codable, Equatable, Sendable {
    public var batteryLevel: Int? // percent 0...100
    public var batteryState: String? // unplugged | charging | full | unknown
    public var lowPower: Bool?
    public var thermal: String? // nominal | fair | serious | critical
    public var network: String? // wifi | cellular | wired | none | unknown
    public var networkExpensive: Bool? // hotspot or cellular
    public var networkConstrained: Bool? // Low Data Mode
    public var lanIP: String? // private address on the local network, for LAN diagnostics
    public var diskFreeBytes: Int64?
    public var memoryAvailableBytes: Int64?
    public var uptimeSeconds: Int64?

    public init(batteryLevel: Int? = nil, batteryState: String? = nil, lowPower: Bool? = nil,
                thermal: String? = nil, network: String? = nil, networkExpensive: Bool? = nil,
                networkConstrained: Bool? = nil, lanIP: String? = nil, diskFreeBytes: Int64? = nil,
                memoryAvailableBytes: Int64? = nil, uptimeSeconds: Int64? = nil) {
        self.batteryLevel = batteryLevel
        self.batteryState = batteryState
        self.lowPower = lowPower
        self.thermal = thermal
        self.network = network
        self.networkExpensive = networkExpensive
        self.networkConstrained = networkConstrained
        self.lanIP = lanIP
        self.diskFreeBytes = diskFreeBytes
        self.memoryAvailableBytes = memoryAvailableBytes
        self.uptimeSeconds = uptimeSeconds
    }

    private enum CodingKeys: String, CodingKey {
        case batteryLevel = "battery_level"
        case batteryState = "battery_state"
        case lowPower = "low_power"
        case thermal, network
        case networkExpensive = "network_expensive"
        case networkConstrained = "network_constrained"
        case lanIP = "lan_ip"
        case diskFreeBytes = "disk_free_bytes"
        case memoryAvailableBytes = "memory_available_bytes"
        case uptimeSeconds = "uptime_seconds"
    }
}
