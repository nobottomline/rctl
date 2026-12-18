import Combine
import Foundation
import RctlRealtime

enum RemoteFilesSort: String, CaseIterable, Sendable {
    case nameAscending
    case nameDescending
    case sizeDescending
    case sizeAscending

    var title: String {
        switch self {
        case .nameAscending: "Name (A to Z)"
        case .nameDescending: "Name (Z to A)"
        case .sizeDescending: "Largest first"
        case .sizeAscending: "Smallest first"
        }
    }
}

struct RemoteFileRowItem: Identifiable, Equatable, Hashable, Sendable {
    let fullPath: String
    let entry: DeviceFileEntry

    var id: String { fullPath }
    var name: String { entry.name }
    var isDirectory: Bool { entry.isDirectory }
    var size: Int64 { entry.size }
}

enum RemoteFilesPhase: Equatable, Sendable {
    case loading
    case loaded
    case failed(message: String, failedPath: String)
    case unavailable(RemoteFeatureBlock)
}

enum RemoteFilesDownloadDestination: Sendable {
    case share
    case exportToFiles
}

@MainActor
final class RemoteFilesModel: ObservableObject {
    @Published private(set) var currentPath: String
    @Published private(set) var phase: RemoteFilesPhase = .loading
    @Published private(set) var visibleItems: [RemoteFileRowItem] = []
    @Published private(set) var totalEntryCount: Int = 0
    @Published private(set) var sortOrder: RemoteFilesSort = .nameAscending
    @Published private(set) var searchQuery: String = ""
    @Published private(set) var isRefreshing = false
    @Published private(set) var activeTransfer: RemoteTransferBannerView.State?
    @Published private(set) var canWrite: Bool = false

    let services: RemoteDeviceServices
    let fileStore: RemoteTransferFileStore
    private let service: any RemoteFilesService

    private var rawEntries: [DeviceFileEntry] = []
    private var loadSequence = 0
    private var loadTask: Task<Void, Never>?
    private var transferTask: Task<Void, Never>?
    private var activeDownloadTempFile: RemoteTempFile?
    private var contextCancellable: AnyCancellable?
    private var isEnded = false

    init(
        services: RemoteDeviceServices,
        service: (any RemoteFilesService)? = nil,
        fileStore: RemoteTransferFileStore = RemoteTransferFileStore(),
        initialPath: String = "/"
    ) {
        self.services = services
        self.fileStore = fileStore
        if let service {
            self.service = service
        } else if services.isDemo {
            self.service = DemoRemoteFilesService()
        } else {
            self.service = LiveRemoteFilesService(services: services)
        }
        self.currentPath = DeviceFilePath.normalize(initialPath) ?? "/"
        self.canWrite = services.availability(of: .filesWrite).isAvailable

        services.onInvalidate { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
        contextCancellable = services.$featureContext.sink { [weak self] _ in
            MainActor.assumeIsolated { self?.syncCapabilities() }
        }
    }

    var canNavigateUp: Bool {
        DeviceFilePath.parent(of: currentPath) != nil
    }

    var breadcrumbs: [(name: String, path: String)] {
        DeviceFilePath.breadcrumbs(for: currentPath)
    }

    var hasEntryNamed: (String) -> Bool {
        { [weak self] name in
            self?.rawEntries.contains { $0.name == name } ?? false
        }
    }

    func start() {
        guard !isEnded else { return }
        syncCapabilities()
        if case .unavailable = phase { return }
        loadDirectory(at: currentPath, userInitiatedRefresh: false)
    }

    func navigate(to path: String) {
        guard !isEnded, let normalized = DeviceFilePath.normalize(path) else { return }
        searchQuery = ""
        loadDirectory(at: normalized, userInitiatedRefresh: false)
    }

    func navigateUp() {
        guard let parent = DeviceFilePath.parent(of: currentPath) else { return }
        navigate(to: parent)
    }

    func refresh() async {
        guard !isEnded else { return }
        syncCapabilities()
        if case .unavailable = phase { return }
        await performLoad(at: currentPath, userInitiatedRefresh: true)
    }

    func retry() {
        switch phase {
        case let .failed(_, failedPath):
            loadDirectory(at: failedPath, userInitiatedRefresh: false)
        default:
            loadDirectory(at: currentPath, userInitiatedRefresh: false)
        }
    }

    func setSearchQuery(_ query: String) {
        guard query != searchQuery else { return }
        searchQuery = query
        rebuildVisibleItems()
    }

    func setSortOrder(_ order: RemoteFilesSort) {
        guard order != sortOrder else { return }
        sortOrder = order
        rebuildVisibleItems()
    }

    // MARK: Transfers and mutations

    func cancelActiveTransfer() {
        transferTask?.cancel()
        transferTask = nil
        if let temp = activeDownloadTempFile {
            activeDownloadTempFile = nil
            fileStore.remove(temp)
        }
        activeTransfer = nil
    }

    /// Streams `item` to an owner-only temporary file and invokes `onReady` with
    /// the downloaded file on success. Cancelling removes the temp file.
    func download(
        _ item: RemoteFileRowItem,
        destination: RemoteFilesDownloadDestination,
        onReady: @escaping @MainActor (RemoteTempFile, RemoteFilesDownloadDestination) -> Void,
        onFailure: @escaping @MainActor (String) -> Void
    ) {
        guard !isEnded, !item.isDirectory else { return }
        if case let .unavailable(block) = services.availability(of: RemoteCapability.files) {
            onFailure(block.message)
            return
        }
        cancelActiveTransfer()

        let tempFile: RemoteTempFile
        do {
            tempFile = try fileStore.makeFile(forRemoteName: item.name)
        } catch {
            onFailure("Could not prepare temporary storage on this device.")
            return
        }
        activeDownloadTempFile = tempFile
        activeTransfer = RemoteTransferBannerView.State(
            icon: .download,
            title: "Downloading \(item.name)",
            detail: item.size > 0 ? "0 B of \(RemoteFormatters.byteCount(item.size))" : "Starting…",
            fraction: item.size > 0 ? 0 : nil,
            cancellable: true
        )

        let service = self.service
        let remotePath = item.fullPath
        let name = item.name
        let expectedFallback = item.size > 0 ? item.size : nil
        let onProgress: @Sendable (Int64, Int64?) -> Void = { [weak self] received, expected in
            let total = expected ?? expectedFallback
            let progress = RemoteFormatters.transferProgress(completed: received, total: total)
            Task { @MainActor [weak self] in
                guard let self, self.activeDownloadTempFile == tempFile else { return }
                self.activeTransfer = RemoteTransferBannerView.State(
                    icon: .download,
                    title: "Downloading \(name)",
                    detail: progress.detail,
                    fraction: progress.fraction,
                    cancellable: true
                )
            }
        }

        transferTask = Task { [weak self] in
            do {
                _ = try await service.downloadFile(at: remotePath, to: tempFile.url, progress: onProgress)
                guard !Task.isCancelled, let self, !self.isEnded else {
                    self?.fileStore.remove(tempFile)
                    return
                }
                self.activeDownloadTempFile = nil
                self.transferTask = nil
                self.activeTransfer = nil
                onReady(tempFile, destination)
            } catch is CancellationError {
                self?.fileStore.remove(tempFile)
                self?.clearTransferIfCurrent(tempFile)
            } catch {
                self?.fileStore.remove(tempFile)
                self?.clearTransferIfCurrent(tempFile)
                onFailure(Self.describe(error, fallback: "Could not download \(name)."))
            }
        }
    }

    /// Uploads a local file URL into `targetPath`, showing progress and
    /// refreshing the current folder on completion.
    func upload(
        localFile: URL,
        to targetPath: String,
        displayName: String,
        cleanupLocalFile: Bool = false,
        onComplete: @escaping @MainActor (Result<Int64, Error>) -> Void
    ) {
        guard !isEnded else { return }
        if case let .unavailable(block) = services.availability(of: .filesWrite) {
            if cleanupLocalFile { try? FileManager.default.removeItem(at: localFile) }
            onComplete(.failure(RemoteFilesError.unavailable(block)))
            return
        }
        guard let normalizedTarget = DeviceFilePath.normalize(targetPath) else {
            if cleanupLocalFile { try? FileManager.default.removeItem(at: localFile) }
            onComplete(.failure(RemoteFilesError.invalidPath))
            return
        }
        cancelActiveTransfer()

        let localSize = (try? FileManager.default.attributesOfItem(atPath: localFile.path)[.size] as? NSNumber)?.int64Value
        activeTransfer = RemoteTransferBannerView.State(
            icon: .upload,
            title: "Uploading \(displayName)",
            detail: localSize.map { "0 B of \(RemoteFormatters.byteCount($0))" } ?? "Starting…",
            fraction: localSize.map { $0 > 0 ? 0 : 1 },
            cancellable: true
        )

        let service = self.service
        let onProgress: @Sendable (Int64, Int64?) -> Void = { [weak self] sent, expected in
            let total = expected ?? localSize
            let progress = RemoteFormatters.transferProgress(completed: sent, total: total)
            Task { @MainActor [weak self] in
                guard let self, self.transferTask != nil else { return }
                self.activeTransfer = RemoteTransferBannerView.State(
                    icon: .upload,
                    title: "Uploading \(displayName)",
                    detail: progress.detail,
                    fraction: progress.fraction,
                    cancellable: true
                )
            }
        }
        transferTask = Task { [weak self] in
            defer {
                if cleanupLocalFile { try? FileManager.default.removeItem(at: localFile) }
            }
            do {
                let reply = try await service.uploadFile(from: localFile, to: normalizedTarget, progress: onProgress)
                guard !Task.isCancelled, let self, !self.isEnded else { return }
                self.transferTask = nil
                self.activeTransfer = nil
                onComplete(.success(reply.bytes))
                self.loadDirectory(at: self.currentPath, userInitiatedRefresh: true)
            } catch is CancellationError {
                self?.transferTask = nil
                self?.activeTransfer = nil
            } catch {
                self?.transferTask = nil
                self?.activeTransfer = nil
                onComplete(.failure(error))
            }
        }
    }

    /// Deletes a confirmed target path via `file_delete` confirmation token + `/v1/rm`.
    func deleteConfirmed(at path: String) async throws {
        guard !isEnded else { throw CancellationError() }
        if case let .unavailable(block) = services.availability(of: .filesWrite) {
            throw RemoteFilesError.unavailable(block)
        }
        guard let normalized = DeviceFilePath.normalize(path), normalized != "/" else {
            throw RemoteFilesError.invalidPath
        }
        try await service.deleteFile(at: normalized)
        guard !isEnded else { return }
        // Remove optimistically if still viewing its parent, then refresh cleanly.
        if DeviceFilePath.parent(of: normalized) == currentPath {
            let name = DeviceFilePath.lastComponent(of: normalized)
            rawEntries.removeAll { $0.name == name }
            rebuildVisibleItems()
        }
        loadDirectory(at: currentPath, userInitiatedRefresh: true)
    }

    func suspendForBackground() {
        loadTask?.cancel()
        loadTask = nil
        cancelActiveTransfer()
    }

    func end() {
        guard !isEnded else { return }
        isEnded = true
        contextCancellable = nil
        loadTask?.cancel()
        loadTask = nil
        cancelActiveTransfer()
        fileStore.removeAll()
    }

    // MARK: Internals

    private func syncCapabilities() {
        canWrite = services.availability(of: .filesWrite).isAvailable
        if case let .unavailable(block) = services.availability(of: RemoteCapability.files) {
            loadTask?.cancel()
            loadTask = nil
            cancelActiveTransfer()
            rawEntries = []
            visibleItems = []
            totalEntryCount = 0
            phase = .unavailable(block)
        } else if case .unavailable = phase {
            loadDirectory(at: currentPath, userInitiatedRefresh: false)
        }
    }

    private func loadDirectory(at path: String, userInitiatedRefresh: Bool) {
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            await self?.performLoad(at: path, userInitiatedRefresh: userInitiatedRefresh)
        }
    }

    private func performLoad(at path: String, userInitiatedRefresh: Bool) async {
        guard !isEnded else { return }
        if case let .unavailable(block) = services.availability(of: RemoteCapability.files) {
            phase = .unavailable(block)
            return
        }

        loadSequence += 1
        let sequence = loadSequence
        if userInitiatedRefresh {
            isRefreshing = true
        } else {
            phase = .loading
        }

        do {
            let listing = try await service.listDirectory(at: path)
            guard !Task.isCancelled, !isEnded, sequence == loadSequence else { return }
            currentPath = listing.path
            rawEntries = listing.entries
            totalEntryCount = listing.entries.count
            isRefreshing = false
            phase = .loaded
            rebuildVisibleItems()
        } catch is CancellationError {
            if sequence == loadSequence { isRefreshing = false }
        } catch {
            guard !isEnded, sequence == loadSequence else { return }
            isRefreshing = false
            if case let RemoteFilesError.unavailable(block) = error {
                rawEntries = []
                visibleItems = []
                totalEntryCount = 0
                phase = .unavailable(block)
            } else {
                rawEntries = []
                visibleItems = []
                totalEntryCount = 0
                phase = .failed(message: Self.describe(error, fallback: "Could not open this folder."), failedPath: path)
            }
        }
    }

    private func rebuildVisibleItems() {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered: [DeviceFileEntry]
        if trimmed.isEmpty {
            filtered = rawEntries
        } else {
            filtered = rawEntries.filter { $0.name.localizedCaseInsensitiveContains(trimmed) }
        }
        let sorted = filtered.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            switch sortOrder {
            case .nameAscending:
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            case .nameDescending:
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedDescending
            case .sizeDescending:
                if lhs.size != rhs.size { return lhs.size > rhs.size }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            case .sizeAscending:
                if lhs.size != rhs.size { return lhs.size < rhs.size }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        }
        visibleItems = sorted.compactMap { entry in
            guard let full = DeviceFilePath.join(currentPath, entry.name) else { return nil }
            return RemoteFileRowItem(fullPath: full, entry: entry)
        }
    }

    private func clearTransferIfCurrent(_ file: RemoteTempFile) {
        if activeDownloadTempFile == file {
            activeDownloadTempFile = nil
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
