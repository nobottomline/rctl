import Foundation

/// Safe helpers for remote device POSIX paths (treated strictly as opaque
/// remote data, never as local controller filesystem paths).
public enum DeviceFilePath: Sendable {
    public static let maxPathBytes = 4_096
    public static let maxNameBytes = 1_024
    public static let maxEntries = 50_000

    /// Common quick-jump roots exposed in the Files browser.
    public static let commonRoots: [(title: String, path: String)] = [
        ("Root", "/"),
        ("Mobile", "/var/mobile"),
        ("Media", "/var/mobile/Media"),
        ("Home (root)", "/var/root"),
    ]

    /// Validates and normalizes an absolute remote POSIX path.
    /// Collapses repeated slashes, resolves `.` and `..` within `/`, removes
    /// trailing slashes (except `/`), and rejects NUL or ASCII control chars.
    public static func normalize(_ raw: String) -> String? {
        guard !raw.isEmpty, raw.hasPrefix("/"), raw.utf8.count <= maxPathBytes else { return nil }
        guard !containsForbiddenPathScalars(raw) else { return nil }

        var stack: [Substring] = []
        for component in raw.split(separator: "/", omittingEmptySubsequences: true) {
            if component == "." { continue }
            if component == ".." {
                if !stack.isEmpty { stack.removeLast() }
                continue
            }
            guard component.utf8.count <= maxNameBytes else { return nil }
            stack.append(component)
        }
        let normalized = stack.isEmpty ? "/" : "/" + stack.joined(separator: "/")
        guard normalized.utf8.count <= maxPathBytes else { return nil }
        return normalized
    }

    /// Validates a single directory entry filename returned by or sent to the device.
    public static func isValidEntryName(_ name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != "..", name.utf8.count <= maxNameBytes else { return false }
        for scalar in name.unicodeScalars {
            if scalar == "/" || scalar.value == 0 || scalar.value < 0x20 || scalar.value == 0x7F {
                return false
            }
        }
        return true
    }

    /// Joins a remote directory path and a single validated filename.
    public static func join(_ directory: String, _ name: String) -> String? {
        guard let normalizedDir = normalize(directory), isValidEntryName(name) else { return nil }
        let joined = normalizedDir == "/" ? "/\(name)" : "\(normalizedDir)/\(name)"
        guard joined.utf8.count <= maxPathBytes else { return nil }
        return joined
    }

    /// Parent directory of `path`, or `nil` for `"/"` or invalid paths.
    public static func parent(of path: String) -> String? {
        guard let normalized = normalize(path), normalized != "/" else { return nil }
        guard let slash = normalized.lastIndex(of: "/") else { return nil }
        if slash == normalized.startIndex { return "/" }
        return String(normalized[..<slash])
    }

    /// Last component of `path`, or `"/"` for the root directory.
    public static func lastComponent(of path: String) -> String {
        guard let normalized = normalize(path), normalized != "/" else { return "/" }
        return String(normalized.split(separator: "/").last ?? "/")
    }

    /// Ordered breadcrumbs from `"/"` down to `path`.
    public static func breadcrumbs(for path: String) -> [(name: String, path: String)] {
        guard let normalized = normalize(path) else { return [("/", "/")] }
        var result: [(name: String, path: String)] = [("/", "/")]
        let parts = normalized.split(separator: "/")
        var current = ""
        for part in parts {
            current += "/\(part)"
            result.append((String(part), current))
        }
        return result
    }

    /// Derives a safe single filename for writing a downloaded remote file into
    /// the local app's temporary directory. Never trusts remote separators or
    /// control characters.
    public static func safeLocalFilename(for remoteName: String, fallback: String = "download") -> String {
        let base = remoteName.split(separator: "/").last.map(String.init) ?? remoteName
        var cleaned = String()
        cleaned.reserveCapacity(min(base.count, 180))
        for scalar in base.unicodeScalars {
            if scalar == "/" || scalar == "\\" || scalar == ":" || scalar.value < 0x20 || scalar.value == 0x7F {
                cleaned.append("_")
            } else {
                cleaned.unicodeScalars.append(scalar)
            }
        }
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != ".", trimmed != ".." else { return fallback }

        let maxBytes = 200
        if trimmed.utf8.count <= maxBytes { return trimmed }

        // Preserve a short extension when truncating long names.
        if let dot = trimmed.lastIndex(of: "."), dot != trimmed.startIndex {
            let ext = String(trimmed[dot...])
            if ext.utf8.count <= 24 {
                let stemBudget = maxBytes - ext.utf8.count
                let stem = truncateUTF8(String(trimmed[..<dot]), maxBytes: stemBudget)
                if !stem.isEmpty { return stem + ext }
            }
        }
        let truncated = truncateUTF8(trimmed, maxBytes: maxBytes)
        return truncated.isEmpty || truncated == "." || truncated == ".." ? fallback : truncated
    }

    private static func containsForbiddenPathScalars(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.value == 0 || $0.value < 0x20 || $0.value == 0x7F }
    }

    private static func truncateUTF8(_ text: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        var bytes = 0
        var end = text.startIndex
        for index in text.indices {
            let next = text.index(after: index)
            let count = text[index..<next].utf8.count
            if bytes + count > maxBytes { break }
            bytes += count
            end = next
        }
        return String(text[..<end])
    }
}

/// One file or directory entry from `GET /v1/ls`.
public struct DeviceFileEntry: Equatable, Hashable, Sendable, Decodable {
    public let name: String
    public let isDirectory: Bool
    public let size: Int64

    enum CodingKeys: String, CodingKey {
        case name
        case isDirectory = "dir"
        case size
    }

    public init(name: String, isDirectory: Bool, size: Int64) throws {
        guard DeviceFilePath.isValidEntryName(name), size >= 0 else {
            throw LocalDeviceAPIError.invalidResponse
        }
        self.name = name
        self.isDirectory = isDirectory
        self.size = size
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let name = try container.decode(String.self, forKey: .name)
        let isDirectory = try container.decode(Bool.self, forKey: .isDirectory)
        let size = try container.decode(Int64.self, forKey: .size)
        try self.init(name: name, isDirectory: isDirectory, size: size)
    }
}

/// Validated directory listing from `GET /v1/ls`.
public struct DeviceDirectoryListing: Equatable, Sendable, Decodable {
    public let path: String
    public let entries: [DeviceFileEntry]

    enum CodingKeys: String, CodingKey {
        case path
        case entries
    }

    public init(path: String, entries: [DeviceFileEntry]) throws {
        guard let normalized = DeviceFilePath.normalize(path),
              entries.count <= DeviceFilePath.maxEntries else {
            throw LocalDeviceAPIError.invalidResponse
        }
        // Reject duplicate entry names inside one directory listing.
        var seen = Set<String>()
        seen.reserveCapacity(entries.count)
        for entry in entries {
            guard seen.insert(entry.name).inserted else {
                throw LocalDeviceAPIError.invalidResponse
            }
        }
        self.path = normalized
        self.entries = entries
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let path = try container.decode(String.self, forKey: .path)
        let entries = try container.decode([DeviceFileEntry].self, forKey: .entries)
        try self.init(path: path, entries: entries)
    }
}

/// Validated response from `POST /v1/push`.
public struct DeviceFileUploadResult: Equatable, Sendable, Decodable {
    public let ok: Bool
    public let bytes: Int64

    public init(ok: Bool, bytes: Int64) throws {
        guard ok, bytes >= 0 else { throw LocalDeviceAPIError.invalidResponse }
        self.ok = ok
        self.bytes = bytes
    }

    public init(from decoder: Decoder) throws {
        enum CodingKeys: String, CodingKey { case ok, bytes }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let ok = try container.decode(Bool.self, forKey: .ok)
        let bytes = try container.decode(Int64.self, forKey: .bytes)
        try self.init(ok: ok, bytes: bytes)
    }
}
