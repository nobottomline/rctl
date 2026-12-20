import Foundation
import RctlProtocol

// Typed operations of the transfer feature that answer on
// `controller-operations` itself: listings, metadata and the confirmed
// destructive operations. Their bytes, when there are any, travel on
// `controller-transfer` (`ControllerTransferClient`). Replies reuse the LAN
// models and their bounds.

/// One page of `files.list`.
public struct ControllerFilePage: Equatable, Sendable {
    public let entries: [DeviceFileEntry]
    /// Cursor of the next page, or nil after the last one.
    public let next: Int?
    /// The directory holds more entries than the device lists.
    public let truncated: Bool
}

/// `files.stat`.
public struct ControllerFileStat: Equatable, Sendable, Decodable {
    public let name: String
    public let isDirectory: Bool
    public let size: Int64
    public let etag: String

    private enum CodingKeys: String, CodingKey { case name, isDirectory = "directory", size, etag }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        isDirectory = try container.decode(Bool.self, forKey: .isDirectory)
        size = try container.decode(Int64.self, forKey: .size)
        etag = try container.decodeIfPresent(String.self, forKey: .etag) ?? ""
        guard name == "/" || DeviceFilePath.isValidEntryName(name), size >= 0, etag.utf8.count <= 128 else {
            throw DecodingError.dataCorruptedError(forKey: .name, in: container, debugDescription: "Out of range.")
        }
    }
}

/// `system.package_remove`: dpkg's verdict and its bounded output.
public struct ControllerPackageRemoval: Equatable, Sendable, Decodable {
    public let ok: Bool
    public let output: String
    public let truncated: Bool

    private enum CodingKeys: String, CodingKey { case ok, output, truncated }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ok = try container.decode(Bool.self, forKey: .ok)
        output = String((try container.decodeIfPresent(String.self, forKey: .output) ?? "").prefix(64 * 1_024))
        truncated = try container.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
    }
}

/// One page of `media.browse` alongside whether the device filtered `q`
/// server-side (older devices ignore unknown arguments and omit `filtered`).
public struct ControllerMediaBrowsePage: Equatable, Sendable {
    public let page: DeviceMediaPage
    public let serverFiltered: Bool

    public init(page: DeviceMediaPage, serverFiltered: Bool) {
        self.page = page
        self.serverFiltered = serverFiltered
    }
}

public extension ControllerOperationsClient {
    // MARK: files.read

    /// One page of a directory. Unrenderable control-character names (such as
    /// `Icon\r` from older devices) are skipped; structural/path violations
    /// still fail the page.
    func listFiles(at path: String, cursor: Int = 0) async throws -> ControllerFilePage {
        struct Wire: Decodable {
            struct Item: Decodable {
                let name: String
                let directory: Bool
                let size: Int64
            }
            let items: [Item]
            let next: Int?
            let truncated: Bool?
        }
        let wire = try await perform("files.list", ["path": .string(path), "cursor": .integer(Int64(max(0, cursor)))],
                                     as: Wire.self, retryingBusy: true)
        guard wire.items.count <= 1_000, (wire.next ?? 0) >= 0, (wire.next.map { $0 > cursor } ?? true) else {
            throw ControllerOperationError.invalidReply
        }
        var entries: [DeviceFileEntry] = []
        entries.reserveCapacity(wire.items.count)
        for item in wire.items {
            guard !item.name.isEmpty, item.name != ".", item.name != "..", !item.name.contains("/"), item.size >= 0 else {
                throw ControllerOperationError.invalidReply
            }
            if item.name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
                continue
            }
            do {
                entries.append(try DeviceFileEntry(name: item.name, isDirectory: item.directory, size: item.size))
            } catch {
                throw ControllerOperationError.invalidReply
            }
        }
        return ControllerFilePage(entries: entries, next: wire.next, truncated: wire.truncated ?? false)
    }

    func fileStat(at path: String) async throws -> ControllerFileStat {
        try await perform("files.stat", ["path": .string(path)], as: ControllerFileStat.self, retryingBusy: true)
    }

    /// One page of the Photos library (`media.browse`). Optional `query` and
    /// `refresh` are applied server-side when the device supports them; older
    /// devices ignore unknown arguments and omit `filtered`.
    func browseMedia(filter: DeviceMediaFilter, query: String = "", cursor: Int,
                     refresh: Bool = false) async throws -> ControllerMediaBrowsePage {
        struct Wire: Decodable {
            let items: [DeviceMediaAsset]
            let total: Int
            let next: Int?
            let filtered: Bool?
        }
        var arguments: ControllerOperationArguments = [
            "type": .string(filter.rawValue),
            "cursor": .integer(Int64(max(0, cursor))),
        ]
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let clean = String(trimmed.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F })
            if !clean.isEmpty {
                var bounded = ""
                var utf8Bytes = 0
                for scalar in clean.unicodeScalars {
                    let scalarBytes = String(scalar).utf8.count
                    guard utf8Bytes + scalarBytes <= 256 else { break }
                    bounded.unicodeScalars.append(scalar)
                    utf8Bytes += scalarBytes
                }
                if !bounded.isEmpty {
                    arguments["q"] = .string(bounded)
                }
            }
        }
        if refresh {
            arguments["refresh"] = .bool(true)
        }
        do {
            let wire = try await perform("media.browse", arguments, as: Wire.self, retryingBusy: true)
            let page = try DeviceMediaPage(items: wire.items, total: wire.total, next: wire.next)
            if let next = page.next, next <= cursor { throw ControllerOperationError.invalidReply }
            return ControllerMediaBrowsePage(page: page, serverFiltered: wire.filtered ?? false)
        } catch let error as ControllerOperationError {
            throw error
        } catch {
            throw ControllerOperationError.invalidReply
        }
    }

    /// One page of the Photos library (`media.browse`).
    func mediaPage(filter: DeviceMediaFilter, cursor: Int) async throws -> DeviceMediaPage {
        try await browseMedia(filter: filter, cursor: cursor).page
    }

    // MARK: files.write (confirmed)

    /// Deletes one entry (a file, a link itself, or an empty folder) with a
    /// token issued for exactly this path. Call only after the person
    /// confirmed it.
    func deleteFile(at path: String) async throws {
        try await expectConfirmedOK("files.delete", ["path": .string(path)])
    }

    /// Moves a Photos asset to Recently Deleted.
    func deleteMediaAsset(id: String) async throws {
        try await expectConfirmedOK("media.delete", ["id": .string(id)])
    }

    // MARK: system.destructive (confirmed)

    /// Enables or disables a tweak by its library name (the dylib's file
    /// name without `.dylib`).
    func setTweak(named name: String, enabled: Bool) async throws {
        try await expectConfirmedOK("system.tweak_toggle", ["name": .string(name), "enabled": .bool(enabled)])
    }

    /// Runs dpkg's removal. A removal that started finishes even if access
    /// ends; a dpkg failure is a result with `ok: false`.
    func removePackage(id: String) async throws -> ControllerPackageRemoval {
        try await performConfirmed("system.package_remove", ["id": .string(id)], timeout: 120)
            .decode(ControllerPackageRemoval.self)
    }

    func respring() async throws {
        try await expectConfirmedOK("system.respring", [:])
    }

    private func expectConfirmedOK(_ operation: String, _ arguments: ControllerOperationArguments) async throws {
        struct OK: Decodable { let ok: Bool }
        let reply = try await performConfirmed(operation, arguments).decode(OK.self)
        guard reply.ok else { throw ControllerOperationError.invalidReply }
    }
}
