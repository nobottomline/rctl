import Combine
import Foundation
import RctlRealtime
import UIKit

enum RemotePhotosPhase: Equatable, Sendable {
    case loading
    case loaded
    case failed(message: String)
    case unavailable(RemoteFeatureBlock)
}

@MainActor
final class RemotePhotosModel: ObservableObject {
    @Published private(set) var filter: DeviceMediaFilter = .all
    @Published private(set) var searchQuery: String = ""
    @Published private(set) var items: [DeviceMediaAsset] = [] {
        didSet { itemsRevision &+= 1 }
    }
    private(set) var itemsRevision: Int = 0
    @Published private(set) var totalCount: Int = 0
    @Published private(set) var hasMore: Bool = false
    @Published private(set) var phase: RemotePhotosPhase = .loading
    @Published private(set) var isRefreshing = false
    @Published private(set) var isLoadingMore = false
    @Published private(set) var loadMoreError: String?
    @Published private(set) var staleError: String?
    private var reloadOnForeground = false
    @Published private(set) var generation: Int = 0
    @Published private(set) var canDelete: Bool = false
    @Published private(set) var activeTransfer: RemoteTransferBannerView.State?

    let services: RemoteDeviceServices
    let service: any RemotePhotosService
    let thumbnailCache: RemotePhotoThumbnailCache
    let fileStore: RemoteTransferFileStore
    private let photoSaver: any RemotePhotoLibrarySaving

    private struct CursorToken: Equatable {
        let cursor: Int
        let filter: DeviceMediaFilter
        let query: String
    }

    private var seenIDs: Set<String> = []
    private var nextCursor: CursorToken?
    private var requestSequence = 0
    private var loadTask: Task<Void, Never>?
    private var debounceTask: Task<Void, Never>?
    private var transferTask: Task<Void, Never>?
    private var activeTempFile: RemoteTempFile?
    private var contextCancellable: AnyCancellable?
    private var isEnded = false

    init(
        services: RemoteDeviceServices,
        service: (any RemotePhotosService)? = nil,
        thumbnailCache: RemotePhotoThumbnailCache = RemotePhotoThumbnailCache(),
        fileStore: RemoteTransferFileStore = RemoteTransferFileStore(),
        photoSaver: any RemotePhotoLibrarySaving = SystemRemotePhotoLibrarySaver.shared
    ) {
        self.services = services
        if let service {
            self.service = service
        } else if services.isDemo {
            self.service = DemoRemotePhotosService()
        } else {
            self.service = LiveRemotePhotosService(services: services)
        }
        self.thumbnailCache = thumbnailCache
        self.fileStore = fileStore
        self.photoSaver = photoSaver
        self.canDelete = services.availability(of: .photosDelete).isAvailable

        services.onInvalidate { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
        contextCancellable = services.$featureContext.sink { [weak self] _ in
            MainActor.assumeIsolated { self?.syncCapabilities() }
        }
    }

    var navigationTitle: String {
        let base: String = switch filter {
        case .all: "Media"
        case .photo: "Photos"
        case .video: "Videos"
        }
        guard phase == .loaded else { return base }
        return "\(base) · \(totalCount)"
    }

    func start() {
        guard !isEnded else { return }
        syncCapabilities()
        if case .unavailable = phase { return }
        loadFirstPage(refresh: false)
    }

    func setFilter(_ next: DeviceMediaFilter) {
        guard next != filter else { return }
        filter = next
        debounceTask?.cancel()
        loadFirstPage(refresh: false)
    }

    func setSearchQuery(_ query: String, debounceNanoseconds: UInt64 = 250_000_000) {
        guard query != searchQuery else { return }
        searchQuery = query
        debounceTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || debounceNanoseconds == 0 {
            loadFirstPage(refresh: false)
            return
        }
        debounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: debounceNanoseconds)
            guard !Task.isCancelled else { return }
            self?.loadFirstPage(refresh: false)
        }
    }

    func refresh() async {
        guard !isEnded else { return }
        syncCapabilities()
        if case .unavailable = phase { return }
        await performLoad(cursor: 0, refresh: true)
    }

    func retry() {
        loadFirstPage(refresh: false)
    }

    func loadMoreIfNeeded() {
        guard !isEnded, !isLoadingMore, loadMoreError == nil, let token = nextCursor else { return }
        guard token.filter == filter, token.query == searchQuery.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return
        }
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            await self?.performLoad(cursor: token.cursor, refresh: false)
        }
    }

    func retryLoadMore() {
        loadMoreError = nil
        loadMoreIfNeeded()
    }

    // MARK: Transfers (Save to Photos, Share, Download to Files)

    func cancelActiveTransfer() {
        transferTask?.cancel()
        transferTask = nil
        if let file = activeTempFile {
            activeTempFile = nil
            fileStore.remove(file)
        }
        activeTransfer = nil
    }

    func saveToPhotos(
        _ asset: DeviceMediaAsset,
        onComplete: @escaping @MainActor (Result<Void, Error>) -> Void
    ) {
        guard !isEnded else { return }
        if case let .unavailable(block) = services.availability(of: RemoteCapability.photos) {
            onComplete(.failure(RemotePhotosError.unavailable(block)))
            return
        }
        cancelActiveTransfer()

        let tempFile: RemoteTempFile
        do {
            tempFile = try fileStore.makeFile(forRemoteName: asset.name)
        } catch {
            onComplete(.failure(error))
            return
        }
        activeTempFile = tempFile
        activeTransfer = RemoteTransferBannerView.State(
            icon: .download,
            title: "Saving \(asset.name)",
            detail: asset.size > 0 ? "0 B of \(RemoteFormatters.byteCount(asset.size))" : "Starting…",
            fraction: asset.size > 0 ? 0 : nil,
            cancellable: true
        )

        let service = self.service
        let saver = self.photoSaver
        let expectedFallback = asset.size > 0 ? asset.size : nil
        let onProgress: @Sendable (Int64, Int64?) -> Void = { [weak self] received, expected in
            let total = expected ?? expectedFallback
            let progress = RemoteFormatters.transferProgress(completed: received, total: total)
            Task { @MainActor [weak self] in
                guard let self, self.activeTempFile == tempFile else { return }
                self.activeTransfer = RemoteTransferBannerView.State(
                    icon: .download,
                    title: "Saving \(asset.name)",
                    detail: progress.detail,
                    fraction: progress.fraction,
                    cancellable: true
                )
            }
        }

        transferTask = Task { [weak self] in
            defer {
                self?.fileStore.remove(tempFile)
            }
            do {
                _ = try await service.downloadOriginal(
                    asset: asset,
                    motionResource: false,
                    to: tempFile.url,
                    maxBytes: LocalDeviceHTTP.defaultFileDownloadLimit,
                    progress: onProgress
                )
                try Task.checkCancellation()
                try await saver.saveFile(at: tempFile.url, kind: asset.kind)
                guard !Task.isCancelled, let self, !self.isEnded else { return }
                self.clearTransferIfCurrent(tempFile)
                onComplete(.success(()))
            } catch is CancellationError {
                self?.clearTransferIfCurrent(tempFile)
            } catch {
                self?.clearTransferIfCurrent(tempFile)
                onComplete(.failure(error))
            }
        }
    }

    /// Downloads the original asset to an owner-only temp file for Share or Save to Files.
    func downloadForExport(
        _ asset: DeviceMediaAsset,
        onReady: @escaping @MainActor (RemoteTempFile) -> Void,
        onFailure: @escaping @MainActor (String) -> Void
    ) {
        guard !isEnded else { return }
        if case let .unavailable(block) = services.availability(of: RemoteCapability.photos) {
            onFailure(block.message)
            return
        }
        cancelActiveTransfer()

        let tempFile: RemoteTempFile
        do {
            tempFile = try fileStore.makeFile(forRemoteName: asset.name)
        } catch {
            onFailure("Could not prepare temporary storage on this device.")
            return
        }
        activeTempFile = tempFile
        activeTransfer = RemoteTransferBannerView.State(
            icon: .download,
            title: "Preparing \(asset.name)",
            detail: asset.size > 0 ? "0 B of \(RemoteFormatters.byteCount(asset.size))" : "Starting…",
            fraction: asset.size > 0 ? 0 : nil,
            cancellable: true
        )

        let service = self.service
        let expectedFallback = asset.size > 0 ? asset.size : nil
        let onProgress: @Sendable (Int64, Int64?) -> Void = { [weak self] received, expected in
            let total = expected ?? expectedFallback
            let progress = RemoteFormatters.transferProgress(completed: received, total: total)
            Task { @MainActor [weak self] in
                guard let self, self.activeTempFile == tempFile else { return }
                self.activeTransfer = RemoteTransferBannerView.State(
                    icon: .download,
                    title: "Preparing \(asset.name)",
                    detail: progress.detail,
                    fraction: progress.fraction,
                    cancellable: true
                )
            }
        }

        transferTask = Task { [weak self] in
            do {
                _ = try await service.downloadOriginal(
                    asset: asset,
                    motionResource: false,
                    to: tempFile.url,
                    maxBytes: LocalDeviceHTTP.defaultFileDownloadLimit,
                    progress: onProgress
                )
                guard !Task.isCancelled, let self, !self.isEnded else {
                    self?.fileStore.remove(tempFile)
                    return
                }
                self.activeTempFile = nil
                self.transferTask = nil
                self.activeTransfer = nil
                onReady(tempFile)
            } catch is CancellationError {
                self?.fileStore.remove(tempFile)
                self?.clearTransferIfCurrent(tempFile)
            } catch {
                self?.fileStore.remove(tempFile)
                self?.clearTransferIfCurrent(tempFile)
                onFailure(Self.describe(error, fallback: "Could not download \(asset.name)."))
            }
        }
    }

    /// Moves a confirmed asset to Recently Deleted via the daemon's two-step token flow.
    func deleteConfirmed(_ asset: DeviceMediaAsset) async throws {
        guard !isEnded else { throw CancellationError() }
        if case let .unavailable(block) = services.availability(of: .photosDelete) {
            throw RemotePhotosError.unavailable(block)
        }
        guard asset.isDeletable else {
            throw RemotePhotosError.notDeletable
        }
        try await service.deleteAsset(id: asset.id)
        guard !isEnded else { return }
        if let index = items.firstIndex(where: { $0.id == asset.id }) {
            items.remove(at: index)
            seenIDs.remove(asset.id)
            totalCount = max(0, totalCount - 1)
        }
        loadFirstPage(refresh: true)
    }

    func suspendForBackground() {
        // A first-page load cut short here would leave the screen loading
        // forever; it starts again on return (`resumeFromBackground`).
        if phase == .loading, !isEnded { reloadOnForeground = true }
        debounceTask?.cancel()
        loadTask?.cancel()
        loadTask = nil
        cancelActiveTransfer()
        thumbnailCache.cancelAllLoads()
    }

    func resumeFromBackground() {
        guard reloadOnForeground, !isEnded else { return }
        reloadOnForeground = false
        syncCapabilities()
        if case .unavailable = phase { return }
        loadFirstPage(refresh: false)
    }

    func end() {
        guard !isEnded else { return }
        isEnded = true
        contextCancellable = nil
        debounceTask?.cancel()
        loadTask?.cancel()
        loadTask = nil
        cancelActiveTransfer()
        thumbnailCache.clear()
        fileStore.removeAll()
    }

    // MARK: Internals

    private func syncCapabilities() {
        let nextCanDelete = services.availability(of: .photosDelete).isAvailable
        if canDelete != nextCanDelete {
            canDelete = nextCanDelete
        }
        if case let .unavailable(block) = services.availability(of: RemoteCapability.photos) {
            debounceTask?.cancel()
            loadTask?.cancel()
            loadTask = nil
            cancelActiveTransfer()
            thumbnailCache.clear()
            if !items.isEmpty { items = [] }
            if !seenIDs.isEmpty { seenIDs = [] }
            if totalCount != 0 { totalCount = 0 }
            nextCursor = nil
            if hasMore { hasMore = false }
            if phase != .unavailable(block) {
                phase = .unavailable(block)
            }
        } else if case .unavailable = phase {
            loadFirstPage(refresh: false)
        }
    }

    private func loadFirstPage(refresh: Bool) {
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            await self?.performLoad(cursor: 0, refresh: refresh)
        }
    }

    private func performLoad(cursor: Int, refresh: Bool) async {
        guard !isEnded else { return }
        if case let .unavailable(block) = services.availability(of: RemoteCapability.photos) {
            phase = .unavailable(block)
            return
        }

        requestSequence += 1
        let sequence = requestSequence
        let activeFilter = filter
        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)

        if cursor > 0 {
            isLoadingMore = true
            loadMoreError = nil
        } else if refresh {
            isRefreshing = true
            staleError = nil
        } else {
            phase = .loading
            staleError = nil
            loadMoreError = nil
            nextCursor = nil
            hasMore = false
        }

        do {
            let page = try await service.listMedia(
                filter: activeFilter,
                query: trimmedQuery,
                cursor: cursor,
                limit: DeviceMediaLimits.defaultPageSize,
                refresh: refresh
            )
            guard !Task.isCancelled, !isEnded, sequence == requestSequence else { return }

            if cursor == 0 {
                var deduped: [DeviceMediaAsset] = []
                deduped.reserveCapacity(page.items.count)
                var nextSeen = Set<String>()
                nextSeen.reserveCapacity(page.items.count)
                for asset in page.items where nextSeen.insert(asset.id).inserted {
                    deduped.append(asset)
                }
                items = deduped
                seenIDs = nextSeen
                if refresh { generation += 1 }
            } else {
                var appended = items
                appended.reserveCapacity(items.count + page.items.count)
                for asset in page.items where seenIDs.insert(asset.id).inserted {
                    appended.append(asset)
                }
                items = appended
            }

            totalCount = page.total
            // A cursor that does not move forward would request the same page
            // again forever; treat it as the end of the library.
            if let next = page.next, next > cursor {
                nextCursor = CursorToken(cursor: next, filter: activeFilter, query: trimmedQuery)
                hasMore = true
            } else {
                nextCursor = nil
                hasMore = false
            }
            isRefreshing = false
            isLoadingMore = false
            loadMoreError = nil
            staleError = nil
            phase = .loaded
        } catch is CancellationError {
            if sequence == requestSequence {
                isRefreshing = false
                isLoadingMore = false
            }
        } catch {
            guard !isEnded, sequence == requestSequence else { return }
            isRefreshing = false
            isLoadingMore = false
            if case let RemotePhotosError.unavailable(block) = error {
                items = []
                seenIDs = []
                totalCount = 0
                nextCursor = nil
                hasMore = false
                phase = .unavailable(block)
            } else if cursor > 0 {
                loadMoreError = Self.describe(error, fallback: "Could not load more items.")
            } else if refresh && !items.isEmpty {
                staleError = Self.describe(error, fallback: "Could not refresh the library.")
                phase = .loaded
            } else {
                items = []
                seenIDs = []
                totalCount = 0
                nextCursor = nil
                hasMore = false
                phase = .failed(message: Self.describe(error, fallback: "Could not load Photos."))
            }
        }
    }

    private func clearTransferIfCurrent(_ file: RemoteTempFile) {
        if activeTempFile == file {
            activeTempFile = nil
            transferTask = nil
            activeTransfer = nil
        }
    }

    static func describe(_ error: Error, fallback: String) -> String {
        if let localized = (error as? LocalizedError)?.errorDescription, !localized.isEmpty {
            return localized
        }
        return fallback
    }
}
