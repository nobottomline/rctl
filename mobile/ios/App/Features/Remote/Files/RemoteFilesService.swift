import Foundation
import RctlRealtime

enum RemoteFilesError: LocalizedError, Equatable, Sendable {
    case unavailable(RemoteFeatureBlock)
    case invalidPath
    case notFound
    case alreadyExists
    case directoryNotEmpty
    case targetIsDirectory(String)
    /// A relay controller without `terminal` writes only inside /var/mobile.
    case outsideUserArea
    case protectedPath
    /// Biometrics or passcode did not confirm a root-equivalent write.
    case authentication(String)
    case device(String)

    var errorDescription: String? {
        switch self {
        case let .unavailable(block): block.message
        case .invalidPath: "That path is not valid on the device."
        case .notFound: "The item no longer exists on the device."
        case .alreadyExists: "An item with that name already exists."
        case .directoryNotEmpty: "Only empty folders can be deleted."
        case let .targetIsDirectory(name): "A folder named \"\(name)\" is already there, so the file can't replace it."
        case .outsideUserArea: "Over the relay, this controller can change files only inside /var/mobile. Changes elsewhere need terminal access."
        case .protectedPath: "This location is protected on the device."
        case let .authentication(message): message
        case let .device(message): message
        }
    }
}

/// Narrow async boundary for the Files screen so production (`LocalDeviceHTTP`),
/// demo mode, and unit tests share one model and UI.
protocol RemoteFilesService: Sendable {
    func listDirectory(at path: String) async throws -> DeviceDirectoryListing
    @discardableResult
    func downloadFile(
        at path: String,
        to destination: URL,
        progress: (@Sendable (Int64, Int64?) -> Void)?
    ) async throws -> Int64
    @discardableResult
    func uploadFile(
        from localFile: URL,
        to remotePath: String,
        progress: (@Sendable (Int64, Int64?) -> Void)?
    ) async throws -> DeviceFileUploadResult
    /// `replacing`: the person confirmed replacing an existing file. The
    /// relay needs it to ask for the overwrite confirmation; the LAN upload
    /// replaces either way.
    @discardableResult
    func uploadFile(
        from localFile: URL,
        to remotePath: String,
        replacing: Bool,
        progress: (@Sendable (Int64, Int64?) -> Void)?
    ) async throws -> DeviceFileUploadResult
    func deleteFile(at path: String) async throws
}

extension RemoteFilesService {
    @discardableResult
    func uploadFile(
        from localFile: URL,
        to remotePath: String,
        replacing: Bool,
        progress: (@Sendable (Int64, Int64?) -> Void)?
    ) async throws -> DeviceFileUploadResult {
        try await uploadFile(from: localFile, to: remotePath, progress: progress)
    }
}

/// Live LAN implementation backed by `RemoteDeviceServices.http(for:)`.
/// Checks capability availability on the main actor at each call site and fails
/// closed without issuing a request when unavailable (for example on relay).
final class LiveRemoteFilesService: RemoteFilesService, @unchecked Sendable {
    private let services: RemoteDeviceServices

    init(services: RemoteDeviceServices) {
        self.services = services
    }

    func listDirectory(at path: String) async throws -> DeviceDirectoryListing {
        let http = try await resolveHTTP(for: .files)
        return try await http.listDirectory(at: path)
    }

    @discardableResult
    func downloadFile(
        at path: String,
        to destination: URL,
        progress: (@Sendable (Int64, Int64?) -> Void)?
    ) async throws -> Int64 {
        let http = try await resolveHTTP(for: .files)
        return try await http.downloadFile(at: path, to: destination, progress: progress)
    }

    @discardableResult
    func uploadFile(
        from localFile: URL,
        to remotePath: String,
        progress: (@Sendable (Int64, Int64?) -> Void)?
    ) async throws -> DeviceFileUploadResult {
        let http = try await resolveHTTP(for: .filesWrite)
        return try await http.uploadFile(from: localFile, to: remotePath, progress: progress)
    }

    func deleteFile(at path: String) async throws {
        let http = try await resolveHTTP(for: .filesWrite)
        try await http.deleteFile(at: path)
    }

    private func resolveHTTP(for capability: RemoteCapability) async throws -> LocalDeviceHTTP {
        let result: Result<LocalDeviceHTTP, RemoteFilesError> = await MainActor.run {
            switch services.availability(of: capability) {
            case .available:
                if let http = services.http(for: capability) {
                    return .success(http)
                }
                return .failure(.unavailable(.localNetworkOnly))
            case let .unavailable(block):
                return .failure(.unavailable(block))
            }
        }
        return try result.get()
    }
}

/// Synthetic in-memory filesystem for `--rctl-remote-demo=live --rctl-remote-tool=files`
/// and screen tests. Contains only invented placeholder content.
final class DemoRemoteFilesService: RemoteFilesService, @unchecked Sendable {
    private enum Node {
        case directory([String: Node])
        case file(Data)
    }

    private let lock = NSLock()
    private var root: Node
    private let simulatedLatencyNanoseconds: UInt64

    init(simulatedLatencyNanoseconds: UInt64 = 0) {
        self.simulatedLatencyNanoseconds = simulatedLatencyNanoseconds
        self.root = Self.makeSampleTree()
    }

    func listDirectory(at path: String) async throws -> DeviceDirectoryListing {
        if simulatedLatencyNanoseconds > 0 {
            try await Task.sleep(nanoseconds: simulatedLatencyNanoseconds)
        }
        guard let normalized = DeviceFilePath.normalize(path) else {
            throw RemoteFilesError.invalidPath
        }
        let entries: [DeviceFileEntry] = try lock.withLock {
            guard case let .directory(children)? = lookupLocked(normalized) else {
                throw RemoteFilesError.notFound
            }
            return try children.map { name, node in
                switch node {
                case .directory:
                    try DeviceFileEntry(name: name, isDirectory: true, size: 0)
                case let .file(data):
                    try DeviceFileEntry(name: name, isDirectory: false, size: Int64(data.count))
                }
            }
        }
        return try DeviceDirectoryListing(path: normalized, entries: entries)
    }

    @discardableResult
    func downloadFile(
        at path: String,
        to destination: URL,
        progress: (@Sendable (Int64, Int64?) -> Void)?
    ) async throws -> Int64 {
        guard let normalized = DeviceFilePath.normalize(path) else {
            throw RemoteFilesError.invalidPath
        }
        let payload: Data = try lock.withLock {
            guard case let .file(data)? = lookupLocked(normalized) else {
                throw RemoteFilesError.notFound
            }
            return data
        }
        let total = Int64(payload.count)
        progress?(0, total)
        if simulatedLatencyNanoseconds > 0 {
            try await Task.sleep(nanoseconds: simulatedLatencyNanoseconds)
        }
        try Task.checkCancellation()
        let manager = FileManager.default
        try? manager.removeItem(at: destination)
        guard manager.createFile(atPath: destination.path, contents: payload, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        progress?(total, total)
        return total
    }

    @discardableResult
    func uploadFile(
        from localFile: URL,
        to remotePath: String,
        progress: (@Sendable (Int64, Int64?) -> Void)?
    ) async throws -> DeviceFileUploadResult {
        guard let normalized = DeviceFilePath.normalize(remotePath),
              let parent = DeviceFilePath.parent(of: normalized) else {
            throw RemoteFilesError.invalidPath
        }
        let name = DeviceFilePath.lastComponent(of: normalized)
        let data = try Data(contentsOf: localFile)
        let total = Int64(data.count)
        progress?(0, total)
        if simulatedLatencyNanoseconds > 0 {
            try await Task.sleep(nanoseconds: simulatedLatencyNanoseconds)
        }
        try Task.checkCancellation()
        try lock.withLock {
            try setNodeLocked(.file(data), named: name, in: parent)
        }
        progress?(total, total)
        return try DeviceFileUploadResult(ok: true, bytes: total)
    }

    func deleteFile(at path: String) async throws {
        guard let normalized = DeviceFilePath.normalize(path),
              normalized != "/",
              let parent = DeviceFilePath.parent(of: normalized) else {
            throw RemoteFilesError.invalidPath
        }
        if simulatedLatencyNanoseconds > 0 {
            try await Task.sleep(nanoseconds: simulatedLatencyNanoseconds)
        }
        try Task.checkCancellation()
        let name = DeviceFilePath.lastComponent(of: normalized)
        try lock.withLock {
            try removeNodeLocked(named: name, in: parent)
        }
    }

    // MARK: Tree helpers

    private func lookupLocked(_ path: String) -> Node? {
        if path == "/" { return root }
        var current = root
        for part in path.split(separator: "/") {
            guard case let .directory(children) = current, let next = children[String(part)] else {
                return nil
            }
            current = next
        }
        return current
    }

    private func setNodeLocked(_ node: Node, named name: String, in directoryPath: String) throws {
        let components = directoryPath.split(separator: "/").map(String.init)
        root = try updatingLocked(root, path: components[...]) { children in
            children[name] = node
        }
    }

    private func removeNodeLocked(named name: String, in directoryPath: String) throws {
        let components = directoryPath.split(separator: "/").map(String.init)
        root = try updatingLocked(root, path: components[...]) { children in
            guard let existing = children[name] else { throw RemoteFilesError.notFound }
            if case let .directory(nested) = existing, !nested.isEmpty {
                throw RemoteFilesError.directoryNotEmpty
            }
            children.removeValue(forKey: name)
        }
    }

    private func updatingLocked(_ node: Node, path: ArraySlice<String>, mutate: (inout [String: Node]) throws -> Void) throws -> Node {
        guard case var .directory(children) = node else { throw RemoteFilesError.notFound }
        guard let head = path.first else {
            try mutate(&children)
            return .directory(children)
        }
        guard let next = children[head] else { throw RemoteFilesError.notFound }
        children[head] = try updatingLocked(next, path: path.dropFirst(), mutate: mutate)
        return .directory(children)
    }

    private static func makeSampleTree() -> Node {
        let readme = Data("rctl sample workspace\nUse Download, Save to Files, Upload, or Delete.\n".utf8)
        let diagnostics = Data("{\"daemon\":\"0.3.3\",\"protocol\":1,\"mode\":\"demo\"}\n".utf8)
        let logText = Data(repeating: 0x4C, count: 18_432)
        let archive = Data(repeating: 0x50, count: 142_800)
        let plist = Data("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<plist version=\"1.0\"><dict/></plist>\n".utf8)
        let clip = Data(repeating: 0x00, count: 524_288)
        let photo = Data(repeating: 0xFF, count: 84_200)
        let script = Data("#!/bin/sh\necho \"demo\"\n".utf8)

        return .directory([
            "Library": .directory([
                "Logs": .directory([
                    "system.log": .file(logText),
                ]),
                "Preferences": .directory([
                    "com.example.demo.plist": .file(plist),
                ]),
            ]),
            "etc": .directory([
                "hosts": .file(Data("127.0.0.1 localhost\n".utf8)),
            ]),
            "tmp": .directory([
                "scratch.txt": .file(Data("temporary sample\n".utf8)),
            ]),
            "var": .directory([
                "mobile": .directory([
                    "Documents": .directory([
                        "README.txt": .file(readme),
                        "diagnostics.json": .file(diagnostics),
                        "backup-sample.zip": .file(archive),
                    ]),
                    "Media": .directory([
                        "DCIM": .directory([
                            "100APPLE": .directory([
                                "SAMPLE_001.JPG": .file(photo),
                                "CLIP_002.MOV": .file(clip),
                            ]),
                        ]),
                        "Recordings": .directory([
                            "voice-note.m4a": .file(Data(repeating: 0x41, count: 65_536)),
                        ]),
                    ]),
                    "notes.txt": .file(readme),
                    "session.log": .file(logText),
                ]),
                "root": .directory([
                    "check.sh": .file(script),
                    "empty-folder": .directory([:]),
                ]),
            ]),
        ])
    }
}
