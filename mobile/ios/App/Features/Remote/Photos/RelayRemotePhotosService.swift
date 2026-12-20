import Foundation
import RctlRealtime

/// Photos over the relay (`files.read` / `files.write`): pages from
/// `media.browse`, thumbnails and previews from `media.preview`, originals
/// from `media.original` (a Live Photo's video by its device path through
/// `files.open`), deletes as the confirmed `media.delete`.
///
/// Current devices apply `q` and `refresh` server-side and set `filtered: true`
/// on search responses. Older devices ignore unknown arguments; for those, a
/// query falls back to client-side name filtering up to `searchPagesPerCall`
/// device pages per call.
final class RelayRemotePhotosService: RemotePhotosService, @unchecked Sendable {
    private let services: RemoteDeviceServices
    private let operations: ControllerOperationsClient
    private let transfers: ControllerTransferClient
    private let lock = NSLock()
    /// Matches found so far for the client-side fallback search.
    private var search: (filter: DeviceMediaFilter, query: String, matches: Int)?

    static let searchPagesPerCall = 10

    @MainActor
    init(services: RemoteDeviceServices, operations: ControllerOperationsClient, transfers: ControllerTransferClient) {
        self.services = services
        self.operations = operations
        self.transfers = transfers
    }

    func listMedia(filter: DeviceMediaFilter, query: String, cursor: Int, limit: Int,
                   refresh: Bool) async throws -> DeviceMediaPage {
        try await require(.photos)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            guard !trimmed.isEmpty else {
                return try await operations.browseMedia(filter: filter, cursor: cursor, refresh: refresh).page
            }
            let first = try await operations.browseMedia(filter: filter, query: trimmed, cursor: cursor, refresh: refresh)
            if first.serverFiltered {
                return first.page
            }
            let wanted = min(max(1, limit), DeviceMediaLimits.maxPageSize)
            var matches: [DeviceMediaAsset] = []
            var next: Int? = cursor
            var pages = 0
            var prefetched: DeviceMediaPage? = first.page
            while let current = next, pages < Self.searchPagesPerCall, matches.count < wanted {
                try Task.checkCancellation()
                let page: DeviceMediaPage
                if let cached = prefetched {
                    page = cached
                    prefetched = nil
                } else {
                    page = try await operations.browseMedia(filter: filter, cursor: current).page
                }
                pages += 1
                var consumed = 0
                for asset in page.items {
                    consumed += 1
                    guard asset.name.localizedCaseInsensitiveContains(trimmed) else { continue }
                    matches.append(asset)
                    if matches.count == wanted { break }
                }
                // Continue after the last asset looked at, also mid-page.
                next = consumed < page.items.count ? current + consumed : page.next
            }
            let found = matches.count
            let total: Int = lock.withLock {
                let earlier = cursor > 0 && search?.filter == filter && search?.query == trimmed ? search?.matches ?? 0 : 0
                search = (filter, trimmed, earlier + found)
                return earlier + found
            }
            return try DeviceMediaPage(items: matches, total: total, next: next)
        } catch {
            throw Self.photosError(error)
        }
    }

    func thumbnailData(id: String) async throws -> Data {
        try await require(.photos)
        guard DeviceMediaLimits.isValidMediaID(id) else { throw RemotePhotosError.assetNotFound }
        do {
            return try await RelayRemoteTransfers.data(.mediaPreview(id: id, thumbnail: true), transfers: transfers,
                                                       maximumBytes: UInt64(DeviceMediaLimits.maxThumbnailBytes))
        } catch {
            throw Self.photosError(error)
        }
    }

    func previewData(id: String) async throws -> Data {
        try await require(.photos)
        guard DeviceMediaLimits.isValidMediaID(id) else { throw RemotePhotosError.assetNotFound }
        do {
            return try await RelayRemoteTransfers.data(.mediaPreview(id: id, thumbnail: false), transfers: transfers,
                                                       maximumBytes: UInt64(DeviceMediaLimits.maxPreviewBytes))
        } catch {
            throw Self.photosError(error)
        }
    }

    @discardableResult
    func downloadOriginal(asset: DeviceMediaAsset, motionResource: Bool, to destination: URL, maxBytes: Int,
                          progress: (@Sendable (Int64, Int64?) -> Void)?) async throws -> Int64 {
        try await require(.photos)
        let source: ControllerTransferSource
        if motionResource {
            guard let motionPath = asset.motionPath else { throw RemotePhotosError.assetNotFound }
            source = .file(path: motionPath)
        } else {
            source = .mediaOriginal(id: asset.id)
        }
        do {
            let result = try await transfers.download(source, to: destination, maximumBytes: UInt64(max(0, maxBytes)),
                                                      progress: RelayRemoteTransfers.progress(progress))
            return Int64(clamping: result.size)
        } catch let error as ControllerTransferError {
            if case .tooLarge = error { throw LocalDeviceAPIError.responseTooLarge }
            throw Self.photosError(error)
        } catch {
            throw Self.photosError(error)
        }
    }

    func deleteAsset(id: String) async throws {
        try await require(.photosDelete)
        guard DeviceMediaLimits.isValidMediaID(id) else { throw RemotePhotosError.assetNotFound }
        do {
            try await operations.deleteMediaAsset(id: id)
        } catch {
            throw Self.photosError(error)
        }
    }

    private func require(_ capability: RemoteCapability) async throws {
        let availability = await MainActor.run { services.availability(of: capability) }
        if case let .unavailable(block) = availability { throw RemotePhotosError.unavailable(block) }
    }

    static func photosError(_ error: Error) -> Error {
        if error is CancellationError || error is RemotePhotosError || error is LocalDeviceAPIError { return error }
        let code = (error as? ControllerTransferError)?.code ?? (error as? ControllerOperationError)?.code
        if code == .notFound || code == .fileUnavailable { return RemotePhotosError.assetNotFound }
        let message = (error as? LocalizedError)?.errorDescription ?? "The device could not complete the action."
        return RemotePhotosError.device(message)
    }
}
