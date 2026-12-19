import Foundation
import RctlProtocol
import RctlRealtime

/// Files over the relay: listings on `controller-operations` (`files.list`),
/// bytes on `controller-transfer` (`files.open`, `files.upload.*`), deletes
/// as confirmed operations (`files.delete`).
///
/// - Reads see the whole filesystem except protected paths, like the LAN
///   browser (`files.read`).
/// - Writes stay inside /var/mobile (`files.write`). Outside it the device
///   requires `terminal` as well, plus a confirmation token; a controller
///   without `terminal` gets the reason before anything is sent.
/// - With `terminal`, every write that needs a token (replace, delete, or a
///   target outside /var/mobile) asks for Face ID, Touch ID or the passcode
///   before the token is requested: the device alone knows whether a link
///   turns a path inside /var/mobile into a system path, so the phone does
///   not rely on the lexical check. An upload without a token that the
///   device answers with `confirmation_required` (its target resolves
///   outside) asks then.
final class RelayRemoteFilesService: RemoteFilesService, @unchecked Sendable {
    private let services: RemoteDeviceServices
    private let operations: ControllerOperationsClient
    private let transfers: ControllerTransferClient
    private let authentication: DeviceOwnerAuthenticating

    @MainActor
    init(services: RemoteDeviceServices, operations: ControllerOperationsClient, transfers: ControllerTransferClient,
         authentication: DeviceOwnerAuthenticating) {
        self.services = services
        self.operations = operations
        self.transfers = transfers
        self.authentication = authentication
    }

    /// Listings stop at the LAN model's bound; the device lists at most 20,000.
    static let maximumPages = 400

    func listDirectory(at path: String) async throws -> DeviceDirectoryListing {
        try await require(.files)
        guard let normalized = DeviceFilePath.normalize(path) else { throw RemoteFilesError.invalidPath }
        var entries: [DeviceFileEntry] = []
        var names = Set<String>()
        var cursor: Int? = 0
        var pages = 0
        do {
            while let current = cursor, pages < Self.maximumPages, entries.count < DeviceFilePath.maxEntries {
                try Task.checkCancellation()
                let page = try await operations.listFiles(at: normalized, cursor: current)
                for entry in page.entries where names.insert(entry.name).inserted {
                    entries.append(entry)
                }
                cursor = page.next
                pages += 1
            }
        } catch {
            throw Self.filesError(error)
        }
        return try DeviceDirectoryListing(path: normalized, entries: Array(entries.prefix(DeviceFilePath.maxEntries)))
    }

    @discardableResult
    func downloadFile(at path: String, to destination: URL,
                      progress: (@Sendable (Int64, Int64?) -> Void)?) async throws -> Int64 {
        try await require(.files)
        guard let normalized = DeviceFilePath.normalize(path) else { throw RemoteFilesError.invalidPath }
        do {
            let result = try await transfers.download(.file(path: normalized), to: destination,
                                                      progress: RelayRemoteTransfers.progress(progress))
            return Int64(clamping: result.size)
        } catch {
            throw Self.filesError(error)
        }
    }

    @discardableResult
    func uploadFile(from localFile: URL, to remotePath: String,
                    progress: (@Sendable (Int64, Int64?) -> Void)?) async throws -> DeviceFileUploadResult {
        try await uploadFile(from: localFile, to: remotePath, replacing: false, progress: progress)
    }

    @discardableResult
    func uploadFile(from localFile: URL, to remotePath: String, replacing: Bool,
                    progress: (@Sendable (Int64, Int64?) -> Void)?) async throws -> DeviceFileUploadResult {
        try await require(.filesWrite)
        guard let target = DeviceFilePath.normalize(remotePath), target != "/" else { throw RemoteFilesError.invalidPath }
        let terminal = await holdsTerminal()
        let outside = !RemoteUserArea.contains(target)
        if outside, !terminal { throw RemoteFilesError.outsideUserArea }
        let size = try Self.localSize(localFile)
        let arguments = ControllerTransferClient.uploadArguments(path: target, size: size, overwrite: replacing)
        var token: String?
        if replacing || outside {
            token = try await confirmedToken(arguments, path: target, terminal: terminal)
        }
        let adapted = RelayRemoteTransfers.progress(progress)
        do {
            let result: ControllerUploadResult
            do {
                result = try await transfers.upload(from: localFile, to: target, overwrite: replacing, token: token, progress: adapted)
            } catch let error as ControllerTransferError where error.code == .confirmationRequired && token == nil && terminal {
                // The target resolves outside /var/mobile through a link.
                token = try await confirmedToken(arguments, path: target, terminal: terminal)
                result = try await transfers.upload(from: localFile, to: target, overwrite: replacing, token: token, progress: adapted)
            }
            return try DeviceFileUploadResult(ok: true, bytes: Int64(clamping: result.size))
        } catch {
            throw Self.filesError(error)
        }
    }

    func deleteFile(at path: String) async throws {
        try await require(.filesWrite)
        guard let target = DeviceFilePath.normalize(path), target != "/" else { throw RemoteFilesError.invalidPath }
        let terminal = await holdsTerminal()
        if !RemoteUserArea.contains(target), !terminal { throw RemoteFilesError.outsideUserArea }
        if terminal { try await confirmOwner(changing: target) }
        do {
            try await operations.deleteFile(at: target)
        } catch {
            throw Self.filesError(error)
        }
    }

    // MARK: Internals

    private func confirmedToken(_ arguments: ControllerOperationArguments, path: String,
                                terminal: Bool) async throws -> String {
        if terminal { try await confirmOwner(changing: path) }
        do {
            return try await operations.issueConfirmation(for: "files.upload.begin", arguments: arguments).token
        } catch {
            throw Self.filesError(error)
        }
    }

    @MainActor
    private func holdsTerminal() -> Bool {
        RemoteRelayWriteGate(services: services, authentication: authentication).holdsTerminal
    }

    @MainActor
    private func confirmOwner(changing path: String) async throws {
        try await RemoteRelayWriteGate(services: services, authentication: authentication).confirmOwner(changing: path)
    }

    private func require(_ capability: RemoteCapability) async throws {
        let availability = await MainActor.run { services.availability(of: capability) }
        if case let .unavailable(block) = availability { throw RemoteFilesError.unavailable(block) }
    }

    private static func localSize(_ url: URL) throws -> UInt64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let size = (attributes[.size] as? NSNumber)?.uint64Value else { throw CocoaError(.fileReadUnknown) }
        return size
    }

    /// Contract codes the Files screen explains in its own words.
    static func filesError(_ error: Error) -> Error {
        if error is CancellationError || error is RemoteFilesError { return error }
        let code = (error as? ControllerTransferError)?.code ?? (error as? ControllerOperationError)?.code
        switch code {
        case .targetExists?: return RemoteFilesError.alreadyExists
        case .notFound?: return RemoteFilesError.notFound
        case .outsideUserArea?: return RemoteFilesError.outsideUserArea
        case .protectedPath?: return RemoteFilesError.protectedPath
        case .invalidArgument?: return RemoteFilesError.invalidPath
        default: break
        }
        let message = (error as? LocalizedError)?.errorDescription ?? "The device could not complete the action."
        return RemoteFilesError.device(message)
    }
}
