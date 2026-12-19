@preconcurrency import Foundation

// MARK: - System Models

/// Installed dpkg package returned by `GET /v1/packages`.
public struct DevicePackage: Equatable, Hashable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let version: String
    public let section: String
    public let author: String
    public let description: String
    public let size: Int64
    public let role: String
    public let homepage: String
    public let depiction: String
    public let icon: String
    public let installed: Int64

    public init(
        id: String,
        name: String,
        version: String = "",
        section: String = "",
        author: String = "",
        description: String = "",
        size: Int64 = 0,
        role: String = "",
        homepage: String = "",
        depiction: String = "",
        icon: String = "",
        installed: Int64 = 0
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.section = section
        self.author = author
        self.description = description
        self.size = max(0, size)
        self.role = role
        self.homepage = homepage
        self.depiction = depiction
        self.icon = icon
        self.installed = max(0, installed)
    }

    /// True when the package is shown in the default User filter (matches web/Cydia).
    public var isUserPackage: Bool {
        let len = role.utf8.count
        switch len {
        case 5: return !Self.equalsASCIIIgnoringCase(role, "cydia")
        case 6: return !Self.equalsASCIIIgnoringCase(role, "hacker")
        case 9: return !Self.equalsASCIIIgnoringCase(role, "developer")
        default: return true
        }
    }

    private static func equalsASCIIIgnoringCase(_ value: String, _ lowerLiteral: StaticString) -> Bool {
        let targetLen = lowerLiteral.utf8CodeUnitCount
        guard value.utf8.count == targetLen else { return false }
        let lit = lowerLiteral.utf8Start
        var i = 0
        for byte in value.utf8 {
            let lower = (byte >= 0x41 && byte <= 0x5A) ? (byte &+ 0x20) : byte
            if lower != lit[i] { return false }
            i &+= 1
        }
        return true
    }

    public var safeDepictionURL: URL? { DeviceSystemValidation.safeHTTPURL(depiction) }
    public var safeHomepageURL: URL? { DeviceSystemValidation.safeHTTPURL(homepage) }
}

/// Rich repo metadata returned on demand by `GET /v1/pkg_meta?id=<id>`.
public struct DevicePackageMeta: Equatable, Sendable {
    public var depiction: String?
    public var icon: String?
    public var homepage: String?
    public var description: String?
    public var author: String?
    public var maintainer: String?
    public var section: String?
    public var version: String?

    public init(
        depiction: String? = nil,
        icon: String? = nil,
        homepage: String? = nil,
        description: String? = nil,
        author: String? = nil,
        maintainer: String? = nil,
        section: String? = nil,
        version: String? = nil
    ) {
        self.depiction = depiction
        self.icon = icon
        self.homepage = homepage
        self.description = description
        self.author = author
        self.maintainer = maintainer
        self.section = section
        self.version = version
    }

    public var safeDepictionURL: URL? { DeviceSystemValidation.safeHTTPURL(depiction) }
    public var safeHomepageURL: URL? { DeviceSystemValidation.safeHTTPURL(homepage) }
}

extension DevicePackageMeta: Decodable {
    private enum CodingKeys: String, CodingKey {
        case depiction, icon, homepage = "home", description = "desc"
        case author, maintainer, section, version
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        depiction = DeviceInfo.boundedText(try container.decodeIfPresent(String.self, forKey: .depiction), limit: 1024)
        icon = DeviceInfo.boundedText(try container.decodeIfPresent(String.self, forKey: .icon), limit: 1024)
        homepage = DeviceInfo.boundedText(try container.decodeIfPresent(String.self, forKey: .homepage), limit: 1024)
        description = DeviceInfo.boundedText(try container.decodeIfPresent(String.self, forKey: .description), limit: 2048)
        author = DeviceInfo.boundedText(try container.decodeIfPresent(String.self, forKey: .author), limit: 256)
        maintainer = DeviceInfo.boundedText(try container.decodeIfPresent(String.self, forKey: .maintainer), limit: 256)
        section = DeviceInfo.boundedText(try container.decodeIfPresent(String.self, forKey: .section), limit: 128)
        version = DeviceInfo.boundedText(try container.decodeIfPresent(String.self, forKey: .version), limit: 128)
    }
}

/// MobileSubstrate / Substitute / ElleKit tweak returned by `GET /v1/tweaks`.
public struct DeviceTweak: Equatable, Hashable, Sendable, Identifiable {
    public var id: String { path }
    public let name: String
    public let path: String
    public let bundles: [String]
    public let executables: [String]
    public let size: Int64
    public let present: Bool
    public let enabled: Bool

    public init(
        name: String,
        path: String,
        bundles: [String] = [],
        executables: [String] = [],
        size: Int64 = 0,
        present: Bool = true,
        enabled: Bool = true
    ) {
        self.name = name
        self.path = path
        self.bundles = bundles
        self.executables = executables
        self.size = max(0, size)
        self.present = present
        self.enabled = enabled
    }
}

/// Dynamic library mapped into `rctld`, returned by `GET /v1/dylibs`.
public struct DeviceDylib: Equatable, Hashable, Sendable, Identifiable {
    public var id: String { path }
    public let name: String
    public let path: String
    public let size: Int64
    public let injected: Bool

    public init(name: String, path: String, size: Int64 = 0, injected: Bool = false) {
        self.name = name
        self.path = path
        self.size = max(0, size)
        self.injected = injected
    }
}

public struct DeviceDylibList: Equatable, Sendable {
    public let process: String
    public let dylibs: [DeviceDylib]

    public init(process: String, dylibs: [DeviceDylib]) {
        self.process = process
        self.dylibs = dylibs
    }
}

public struct DeviceTweakToggleResult: Equatable, Sendable, Decodable {
    public let ok: Bool
    public let enabled: Bool

    public init(ok: Bool, enabled: Bool) {
        self.ok = ok
        self.enabled = enabled
    }

    private enum CodingKeys: String, CodingKey { case ok, enabled }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ok = try container.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
    }
}

public struct DevicePackageRemoveResult: Equatable, Sendable, Decodable {
    public let ok: Bool
    public let output: String

    public init(ok: Bool, output: String) {
        self.ok = ok
        self.output = output
    }

    private enum CodingKeys: String, CodingKey { case ok, output }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ok = try container.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        let raw = try container.decodeIfPresent(String.self, forKey: .output) ?? ""
        output = String(raw.prefix(64 * 1024))
    }
}

// MARK: - System Validation

public enum DeviceSystemInputError: LocalizedError, Equatable, Sendable {
    case invalidPackageID
    case invalidTweakPath
    case invalidFilePath

    public var errorDescription: String? {
        switch self {
        case .invalidPackageID: return "Invalid package identifier."
        case .invalidTweakPath: return "Invalid tweak library path."
        case .invalidFilePath: return "Enter an absolute file path starting with /."
        }
    }
}

public enum DeviceSystemValidation {
    public static let maxPackages = 10_000
    public static let maxTweaks = 2_000
    public static let maxDylibs = 4_000
    public static let maxPackageFiles = 50_000
    public static let maxFilterTargets = 512

    /// Matches `rctl_safe_id` in `daemon/main.mm`: non-empty, <= 255 bytes, `[a-zA-Z0-9.+_-]`.
    public static func validatePackageID(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 255,
              trimmed.unicodeScalars.allSatisfy({ scalar in
                  let v = scalar.value
                  return (v >= 0x61 && v <= 0x7A)
                      || (v >= 0x41 && v <= 0x5A)
                      || (v >= 0x30 && v <= 0x39)
                      || v == 0x2E || v == 0x2B || v == 0x2D || v == 0x5F
              }) else {
            throw DeviceSystemInputError.invalidPackageID
        }
        return trimmed
    }

    /// Matches `rctl_tweak_toggle` in `daemon/main.mm`.
    public static func validateTweakPath(_ raw: String) throws -> String {
        let path = try validateDevicePath(raw)
        let inTweakDir = path.contains("/DynamicLibraries/") || path.contains("/TweakInject/")
        let validExt = path.hasSuffix(".dylib") || path.hasSuffix(".dylib.disabled")
        guard inTweakDir && validExt else {
            throw DeviceSystemInputError.invalidTweakPath
        }
        return path
    }

    /// Validates an absolute device path for `/v1/owner` or tweak operations.
    public static func validateDevicePath(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/"),
              trimmed.utf8.count <= 1023,
              !trimmed.contains("\0"),
              !trimmed.contains(".."),
              !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) else {
            throw DeviceSystemInputError.invalidFilePath
        }
        return trimmed
    }

    /// Keeps only `http://` and `https://` URLs with a non-empty host from untrusted repo metadata.
    public static func safeHTTPURL(_ raw: String?) -> URL? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty else {
            return nil
        }
        return components.url
    }

    /// Strips `<email@example>` suffixes from dpkg Author/Maintainer fields.
    public static func cleanAuthor(_ raw: String?) -> String {
        guard let raw else { return "" }
        if let idx = raw.firstIndex(of: "<") {
            return raw[..<idx].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Wire Decoders

struct WirePackagesResponse: Decodable {
    struct Item: Decodable {
        let id: String?
        let name: String?
        let version: String?
        let section: String?
        let author: String?
        let desc: String?
        let size: Int64?
        let role: String?
        let home: String?
        let depiction: String?
        let icon: String?
        let installed: Int64?
    }
    let packages: [Item]?
}

struct WireTweaksResponse: Decodable {
    struct Item: Decodable {
        let name: String?
        let path: String?
        let bundles: [String]?
        let executables: [String]?
        let size: Int64?
        let present: Bool?
        let enabled: Bool?
    }
    let tweaks: [Item]?
}

struct WireDylibsResponse: Decodable {
    struct Item: Decodable {
        let name: String?
        let path: String?
        let size: Int64?
        let injected: Bool?
    }
    let process: String?
    let dylibs: [Item]?
}

struct WirePackageFilesResponse: Decodable {
    let files: [String]?
}

struct WireOwnerResponse: Decodable {
    let package: String?
}

extension DevicePackage {
    /// Bounded, de-duplicated packages from untrusted device JSON.
    static func validated(_ items: [WirePackagesResponse.Item]) -> [DevicePackage] {
        var seen = Set<String>()
        var result: [DevicePackage] = []
        result.reserveCapacity(min(items.count, DeviceSystemValidation.maxPackages))
        for item in items.prefix(DeviceSystemValidation.maxPackages) {
            guard let id = DeviceInfo.boundedText(item.id, limit: 255),
                  seen.insert(id).inserted else { continue }
            let name = DeviceInfo.boundedText(item.name, limit: 256) ?? id
            result.append(DevicePackage(
                id: id,
                name: name,
                version: DeviceInfo.boundedText(item.version, limit: 128) ?? "",
                section: DeviceInfo.boundedText(item.section, limit: 128) ?? "",
                author: DeviceInfo.boundedText(item.author, limit: 256) ?? "",
                description: DeviceInfo.boundedText(item.desc, limit: 2048) ?? "",
                size: max(0, item.size ?? 0),
                role: DeviceInfo.boundedText(item.role, limit: 64) ?? "",
                homepage: DeviceInfo.boundedText(item.home, limit: 1024) ?? "",
                depiction: DeviceInfo.boundedText(item.depiction, limit: 1024) ?? "",
                icon: DeviceInfo.boundedText(item.icon, limit: 1024) ?? "",
                installed: max(0, item.installed ?? 0)
            ))
        }
        return result
    }
}

extension DeviceTweak {
    /// Bounded, de-duplicated tweaks from untrusted device JSON.
    static func validated(_ items: [WireTweaksResponse.Item]) -> [DeviceTweak] {
        var seen = Set<String>()
        var result: [DeviceTweak] = []
        result.reserveCapacity(min(items.count, DeviceSystemValidation.maxTweaks))
        for item in items.prefix(DeviceSystemValidation.maxTweaks) {
            guard let path = DeviceInfo.boundedText(item.path, limit: 1024),
                  seen.insert(path).inserted else { continue }
            let name = DeviceInfo.boundedText(item.name, limit: 256) ?? (path as NSString).lastPathComponent
            let bundles = (item.bundles ?? []).prefix(DeviceSystemValidation.maxFilterTargets)
                .compactMap { DeviceInfo.boundedText($0, limit: 256) }
            let executables = (item.executables ?? []).prefix(DeviceSystemValidation.maxFilterTargets)
                .compactMap { DeviceInfo.boundedText($0, limit: 256) }
            result.append(DeviceTweak(
                name: name,
                path: path,
                bundles: bundles,
                executables: executables,
                size: max(0, item.size ?? 0),
                present: item.present ?? true,
                enabled: item.enabled ?? true
            ))
        }
        return result
    }
}

extension DeviceDylib {
    /// Bounded, de-duplicated libraries from untrusted device JSON.
    static func validated(_ items: [WireDylibsResponse.Item]) -> [DeviceDylib] {
        var seen = Set<String>()
        var result: [DeviceDylib] = []
        result.reserveCapacity(min(items.count, DeviceSystemValidation.maxDylibs))
        for item in items.prefix(DeviceSystemValidation.maxDylibs) {
            guard let path = DeviceInfo.boundedText(item.path, limit: 1024),
                  seen.insert(path).inserted else { continue }
            let name = DeviceInfo.boundedText(item.name, limit: 256) ?? (path as NSString).lastPathComponent
            result.append(DeviceDylib(
                name: name,
                path: path,
                size: max(0, item.size ?? 0),
                injected: item.injected ?? false
            ))
        }
        return result
    }
}

extension DeviceSystemValidation {
    /// Bounded package file paths from untrusted device JSON.
    static func packageFiles(_ files: [String]) -> [String] {
        files.prefix(maxPackageFiles).compactMap { DeviceInfo.boundedText($0, limit: 1024) }
    }
}

// MARK: - LocalDeviceHTTP System Endpoints

extension LocalDeviceHTTP {
    public func packages() async throws -> [DevicePackage] {
        let reply = try await json(
            WirePackagesResponse.self,
            LocalDeviceRequest(.get, "/v1/packages", responseLimit: 4 << 20)
        )
        return DevicePackage.validated(reply.packages ?? [])
    }

    public func packageMeta(id: String) async throws -> DevicePackageMeta {
        let validID = try DeviceSystemValidation.validatePackageID(id)
        return try await json(
            DevicePackageMeta.self,
            LocalDeviceRequest(.get, "/v1/pkg_meta", query: [("id", validID)], responseLimit: 128 * 1024)
        )
    }

    public func packageFiles(id: String) async throws -> [String] {
        let validID = try DeviceSystemValidation.validatePackageID(id)
        let reply = try await json(
            WirePackageFilesResponse.self,
            LocalDeviceRequest(.get, "/v1/pkg_files", query: [("id", validID)], responseLimit: 2 << 20)
        )
        return DeviceSystemValidation.packageFiles(reply.files ?? [])
    }

    public func packageOwner(path: String) async throws -> String? {
        let validPath = try DeviceSystemValidation.validateDevicePath(path)
        let reply = try await json(
            WireOwnerResponse.self,
            LocalDeviceRequest(.get, "/v1/owner", query: [("path", validPath)], responseLimit: 16 * 1024)
        )
        return DeviceInfo.boundedText(reply.package, limit: 255)
    }

    public func tweaks() async throws -> [DeviceTweak] {
        let reply = try await json(
            WireTweaksResponse.self,
            LocalDeviceRequest(.get, "/v1/tweaks", responseLimit: 2 << 20)
        )
        return DeviceTweak.validated(reply.tweaks ?? [])
    }

    public func dylibs() async throws -> DeviceDylibList {
        let reply = try await json(
            WireDylibsResponse.self,
            LocalDeviceRequest(.get, "/v1/dylibs", responseLimit: 2 << 20)
        )
        let result = DeviceDylib.validated(reply.dylibs ?? [])
        let process = DeviceInfo.boundedText(reply.process, limit: 128) ?? "rctld"
        return DeviceDylibList(process: process, dylibs: result)
    }

    public func toggleTweak(path: String, enabled: Bool) async throws -> DeviceTweakToggleResult {
        struct Body: Encodable { let path: String; let enabled: Bool; let token: String }
        let validPath = try DeviceSystemValidation.validateTweakPath(path)
        let token = try await confirmationToken(action: "tweak_toggle", target: validPath)
        let request = try LocalDeviceRequest.json(
            "/v1/tweak_toggle",
            body: Body(path: validPath, enabled: enabled, token: token),
            responseLimit: 16 * 1024
        )
        return try await json(DeviceTweakToggleResult.self, request)
    }

    public func removePackage(id: String) async throws -> DevicePackageRemoveResult {
        struct Body: Encodable { let id: String; let token: String }
        let validID = try DeviceSystemValidation.validatePackageID(id)
        let token = try await confirmationToken(action: "package_remove", target: validID)
        var request = try LocalDeviceRequest.json(
            "/v1/pkg_remove",
            body: Body(id: validID, token: token),
            responseLimit: 128 * 1024
        )
        request.timeout = 30
        return try await json(DevicePackageRemoveResult.self, request)
    }
}
