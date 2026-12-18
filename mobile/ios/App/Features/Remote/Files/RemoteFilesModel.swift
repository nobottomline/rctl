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
    @Published private(set) var visibleItems: [RemoteFileRowItem] = [] {
        didSet { visibleItemsRevision &+= 1 }
    }
    private(set) var visibleItemsRevision: Int = 0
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
    private var baseDirectories: [RemoteFileRowItem] = []
    private var baseFiles: [RemoteFileRowItem] = []
    private var sortedItems: [RemoteFileRowItem] = []
    private var entriesAreAllASCII = true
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
        applySearchFilter()
    }

    func setSortOrder(_ order: RemoteFilesSort) {
        guard order != sortOrder else { return }
        sortOrder = order
        rebuildSortedItems()
        applySearchFilter()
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
            baseDirectories.removeAll { $0.name == name }
            baseFiles.removeAll { $0.name == name }
            sortedItems.removeAll { $0.name == name }
            totalEntryCount = rawEntries.count
            applySearchFilter()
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
        let nextCanWrite = services.availability(of: .filesWrite).isAvailable
        if canWrite != nextCanWrite {
            canWrite = nextCanWrite
        }
        if case let .unavailable(block) = services.availability(of: RemoteCapability.files) {
            loadTask?.cancel()
            loadTask = nil
            cancelActiveTransfer()
            clearEntries()
            if phase != .unavailable(block) {
                phase = .unavailable(block)
            }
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
            prepareBaseItems(for: listing.path, entries: listing.entries)
            rebuildSortedItems()
            applySearchFilter()
        } catch is CancellationError {
            if sequence == loadSequence { isRefreshing = false }
        } catch {
            guard !isEnded, sequence == loadSequence else { return }
            isRefreshing = false
            if case let RemoteFilesError.unavailable(block) = error {
                clearEntries()
                phase = .unavailable(block)
            } else {
                clearEntries()
                phase = .failed(message: Self.describe(error, fallback: "Could not open this folder."), failedPath: path)
            }
        }
    }

    private func clearEntries() {
        rawEntries = []
        baseDirectories = []
        baseFiles = []
        sortedItems = []
        entriesAreAllASCII = true
        if !visibleItems.isEmpty { visibleItems = [] }
        if totalEntryCount != 0 { totalEntryCount = 0 }
    }

    private func prepareBaseItems(for normalizedDir: String, entries: [DeviceFileEntry]) {
        // listing.path is already normalized and each entry.name was already
        // validated by DeviceFileEntry.init, so only total UTF-8 byte length
        // needs verification before joining once per directory load.
        let prefix = normalizedDir == "/" ? "/" : normalizedDir + "/"
        let prefixBytes = prefix.utf8.count
        var dirs: [RemoteFileRowItem] = []
        var files: [RemoteFileRowItem] = []
        files.reserveCapacity(entries.count)
        var allASCII = true
        for entry in entries {
            guard prefixBytes + entry.name.utf8.count <= DeviceFilePath.maxPathBytes else { continue }
            if allASCII && !Self.isContiguousASCII(entry.name) {
                allASCII = false
            }
            let item = RemoteFileRowItem(fullPath: prefix + entry.name, entry: entry)
            if entry.isDirectory {
                dirs.append(item)
            } else {
                files.append(item)
            }
        }
        baseDirectories = dirs
        baseFiles = files
        entriesAreAllASCII = allASCII
    }

    private func rebuildSortedItems() {
        var dirs = baseDirectories
        var files = baseFiles
        if entriesAreAllASCII {
            switch sortOrder {
            case .nameAscending:
                dirs.sort { Self.compareASCIINatural($0.entry.name, $1.entry.name) == .orderedAscending }
                files.sort { Self.compareASCIINatural($0.entry.name, $1.entry.name) == .orderedAscending }
            case .nameDescending:
                dirs.sort { Self.compareASCIINatural($0.entry.name, $1.entry.name) == .orderedDescending }
                files.sort { Self.compareASCIINatural($0.entry.name, $1.entry.name) == .orderedDescending }
            case .sizeDescending:
                dirs.sort {
                    if $0.entry.size != $1.entry.size { return $0.entry.size > $1.entry.size }
                    return Self.compareASCIINatural($0.entry.name, $1.entry.name) == .orderedAscending
                }
                files.sort {
                    if $0.entry.size != $1.entry.size { return $0.entry.size > $1.entry.size }
                    return Self.compareASCIINatural($0.entry.name, $1.entry.name) == .orderedAscending
                }
            case .sizeAscending:
                dirs.sort {
                    if $0.entry.size != $1.entry.size { return $0.entry.size < $1.entry.size }
                    return Self.compareASCIINatural($0.entry.name, $1.entry.name) == .orderedAscending
                }
                files.sort {
                    if $0.entry.size != $1.entry.size { return $0.entry.size < $1.entry.size }
                    return Self.compareASCIINatural($0.entry.name, $1.entry.name) == .orderedAscending
                }
            }
        } else {
            switch sortOrder {
            case .nameAscending:
                dirs.sort { $0.entry.name.localizedStandardCompare($1.entry.name) == .orderedAscending }
                files.sort { $0.entry.name.localizedStandardCompare($1.entry.name) == .orderedAscending }
            case .nameDescending:
                dirs.sort { $0.entry.name.localizedStandardCompare($1.entry.name) == .orderedDescending }
                files.sort { $0.entry.name.localizedStandardCompare($1.entry.name) == .orderedDescending }
            case .sizeDescending:
                dirs.sort {
                    if $0.entry.size != $1.entry.size { return $0.entry.size > $1.entry.size }
                    return $0.entry.name.localizedStandardCompare($1.entry.name) == .orderedAscending
                }
                files.sort {
                    if $0.entry.size != $1.entry.size { return $0.entry.size > $1.entry.size }
                    return $0.entry.name.localizedStandardCompare($1.entry.name) == .orderedAscending
                }
            case .sizeAscending:
                dirs.sort {
                    if $0.entry.size != $1.entry.size { return $0.entry.size < $1.entry.size }
                    return $0.entry.name.localizedStandardCompare($1.entry.name) == .orderedAscending
                }
                files.sort {
                    if $0.entry.size != $1.entry.size { return $0.entry.size < $1.entry.size }
                    return $0.entry.name.localizedStandardCompare($1.entry.name) == .orderedAscending
                }
            }
        }

        var combined: [RemoteFileRowItem] = []
        combined.reserveCapacity(dirs.count + files.count)
        combined.append(contentsOf: dirs)
        combined.append(contentsOf: files)
        sortedItems = combined
    }

    private func applySearchFilter() {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            visibleItems = sortedItems
            return
        }
        if entriesAreAllASCII && Self.isContiguousASCII(trimmed) {
            let needle = Self.asciiLowercasedBytes(trimmed)
            var matched: [RemoteFileRowItem] = []
            for item in sortedItems {
                if Self.containsASCIICaseInsensitive(item.name, lowerNeedle: needle) {
                    matched.append(item)
                }
            }
            visibleItems = matched
        } else {
            visibleItems = sortedItems.filter { $0.name.localizedCaseInsensitiveContains(trimmed) }
        }
    }

    static func isContiguousASCII(_ text: String) -> Bool {
        text.utf8.withContiguousStorageIfAvailable { buf -> Bool in
            for byte in buf where byte >= 0x80 { return false }
            return true
        } ?? false
    }

    private static func asciiLowercasedBytes(_ text: String) -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.utf8.count)
        for byte in text.utf8 {
            bytes.append((byte >= 0x41 && byte <= 0x5A) ? (byte &+ 0x20) : byte)
        }
        return bytes
    }

    static func containsASCIICaseInsensitive(_ haystack: String, lowerNeedle: [UInt8]) -> Bool {
        let needleCount = lowerNeedle.count
        guard needleCount > 0 else { return true }
        return haystack.utf8.withContiguousStorageIfAvailable { buf -> Bool in
            let count = buf.count
            guard count >= needleCount else { return false }
            let first = lowerNeedle[0]
            let limit = count &- needleCount
            var i = 0
            while i <= limit {
                let b = buf[i]
                let lb = (b >= 0x41 && b <= 0x5A) ? (b &+ 0x20) : b
                if lb == first {
                    var matched = true
                    var j = 1
                    while j < needleCount {
                        let hb = buf[i &+ j]
                        let lhb = (hb >= 0x41 && hb <= 0x5A) ? (hb &+ 0x20) : hb
                        if lhb != lowerNeedle[j] {
                            matched = false
                            break
                        }
                        j &+= 1
                    }
                    if matched { return true }
                }
                i &+= 1
            }
            return false
        } ?? false
    }

    static func compareASCIINatural(_ lhs: String, _ rhs: String) -> ComparisonResult {
        if let result = lhs.utf8.withContiguousStorageIfAvailable({ a in
            rhs.utf8.withContiguousStorageIfAvailable { b in
                compareASCIINaturalBytes(a, b)
            }
        }), let unwrapped = result {
            return unwrapped
        }
        return lhs.localizedStandardCompare(rhs)
    }

    private static func compareASCIINaturalBytes(
        _ a: UnsafeBufferPointer<UInt8>,
        _ b: UnsafeBufferPointer<UInt8>
    ) -> ComparisonResult {
        var i = 0
        var j = 0
        let n = a.count
        let m = b.count
        var tiebreak: ComparisonResult = .orderedSame

        while i < n && j < m {
            let ca = a[i]
            let cb = b[j]
            if (ca >= 0x30 && ca <= 0x39) && (cb >= 0x30 && cb <= 0x39) {
                let startA = i
                let startB = j
                while i < n && a[i] == 0x30 { i &+= 1 }
                while j < m && b[j] == 0x30 { j &+= 1 }
                let nzA = i
                let nzB = j
                while i < n && a[i] >= 0x30 && a[i] <= 0x39 { i &+= 1 }
                while j < m && b[j] >= 0x30 && b[j] <= 0x39 { j &+= 1 }
                let lenA = i &- nzA
                let lenB = j &- nzB
                if lenA != lenB {
                    return lenA < lenB ? .orderedAscending : .orderedDescending
                }
                var k = 0
                while k < lenA {
                    let da = a[nzA &+ k]
                    let db = b[nzB &+ k]
                    if da != db {
                        return da < db ? .orderedAscending : .orderedDescending
                    }
                    k &+= 1
                }
                if tiebreak == .orderedSame {
                    let rawLenA = i &- startA
                    let rawLenB = j &- startB
                    if rawLenA != rawLenB {
                        tiebreak = rawLenA > rawLenB ? .orderedAscending : .orderedDescending
                    }
                }
                continue
            }

            let la = (ca >= 0x41 && ca <= 0x5A) ? (ca &+ 0x20) : ca
            let lb = (cb >= 0x41 && cb <= 0x5A) ? (cb &+ 0x20) : cb
            if la != lb {
                return la < lb ? .orderedAscending : .orderedDescending
            }
            if ca != cb && tiebreak == .orderedSame {
                tiebreak = ca > cb ? .orderedAscending : .orderedDescending
            }
            i &+= 1
            j &+= 1
        }

        if i < n { return .orderedDescending }
        if j < m { return .orderedAscending }
        return tiebreak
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
