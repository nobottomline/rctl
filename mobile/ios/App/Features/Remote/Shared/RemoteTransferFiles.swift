import RctlRealtime
import UIKit
import UniformTypeIdentifiers

/// One owner-only temporary file created for a remote download, export, preview,
/// or share operation. Lives inside its own `0700` directory so removing the
/// directory cleans up the file and any sidecar metadata atomically.
struct RemoteTempFile: Equatable, Sendable {
    let url: URL
    let directory: URL

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}

/// Temporary roots of the remote tools. Each run deletes what an earlier run
/// left in them (`sweepEarlierRuns`), e.g. after a crash mid-transfer.
enum RemoteTemporaryRoots {
    static var transfers: URL { root("rctl-remote-transfers") }
    static var cameraExport: URL { root("rctl-camera-export") }
    static var screenshotShare: URL { root("rctl-screenshot-share") }

    private static func root(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
    }

    /// Called once at launch, off the main thread. Only entries created
    /// before `launch` are removed, so a tool opened right away keeps its files.
    static func sweepEarlierRuns() {
        RemoteTransferFileStore(root: transfers).sweep()
        TemporaryShareFiles(root: cameraExport).sweep()
        TemporaryShareFiles(root: screenshotShare).sweep()
    }
}

/// Manages temporary files for remote tool transfers (Files downloads, Photos
/// previews/videos/shares). Every file is created with `0600` permissions in an
/// owner-only `0700` directory excluded from backup, tracked for deterministic
/// cleanup, and removed on completion, cancellation, dismissal, or session end.
final class RemoteTransferFileStore: @unchecked Sendable {
    let root: URL
    private let createdAt: Date
    private let lock = NSLock()
    private var outstanding: Set<String> = []

    init(root: URL = RemoteTemporaryRoots.transfers) {
        self.root = root
        createdAt = Date()
    }

    func makeFile(forRemoteName remoteName: String, fallback: String = "download") throws -> RemoteTempFile {
        let filename = DeviceFilePath.safeLocalFilename(for: remoteName, fallback: fallback)
        let manager = FileManager.default
        try createDirectory(root)
        let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        track(directory)
        do {
            try createDirectory(directory)
        } catch {
            untrack(directory)
            try? manager.removeItem(at: directory)
            throw error
        }
        let url = directory.appendingPathComponent(filename, isDirectory: false)
        guard manager.createFile(atPath: url.path, contents: nil, attributes: Self.fileAttributes) else {
            untrack(directory)
            try? manager.removeItem(at: directory)
            throw CocoaError(.fileWriteUnknown)
        }
        return RemoteTempFile(url: url, directory: directory)
    }

    func remove(_ file: RemoteTempFile) {
        file.remove()
        untrack(file.directory)
    }

    func removeAll() {
        let names: Set<String> = lock.withLock {
            let copy = outstanding
            outstanding.removeAll()
            return copy
        }
        for name in names {
            try? FileManager.default.removeItem(at: root.appendingPathComponent(name, isDirectory: true))
        }
    }

    func sweep() {
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: root.path) else { return }
        for name in names where !isOutstanding(name) {
            let entry = root.appendingPathComponent(name)
            let created = (try? manager.attributesOfItem(atPath: entry.path)[.creationDate] as? Date) ?? .distantPast
            guard created < createdAt else { continue }
            try? manager.removeItem(at: entry)
        }
    }

    var outstandingCount: Int {
        lock.withLock { outstanding.count }
    }

    private func track(_ directory: URL) {
        lock.withLock { _ = outstanding.insert(directory.lastPathComponent) }
    }

    private func untrack(_ directory: URL) {
        lock.withLock { _ = outstanding.remove(directory.lastPathComponent) }
    }

    private func isOutstanding(_ name: String) -> Bool {
        lock.withLock { outstanding.contains(name) }
    }

    private func createDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: Self.directoryAttributes)
        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        var target = url
        try target.setResourceValues(excluded)
    }

    private static var directoryAttributes: [FileAttributeKey: Any] {
        [.protectionKey: FileProtectionType.complete, .posixPermissions: 0o700]
    }

    private static var fileAttributes: [FileAttributeKey: Any] {
        [.protectionKey: FileProtectionType.complete, .posixPermissions: 0o600]
    }

    // MARK: System share and Files pickers

    /// Presents `UIActivityViewController` for a downloaded remote file and
    /// deletes the temp file once the sheet finishes, dismisses, or deallocates.
    @MainActor
    func presentShareSheet(
        for file: RemoteTempFile,
        from presenter: UIViewController,
        sourceView: UIView,
        completion: (@MainActor (_ completed: Bool) -> Void)? = nil
    ) {
        let sheet = makeShareSheet(for: file, completion: completion)
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = sourceView
            popover.sourceRect = sourceView.bounds
        }
        presenter.topmostPresented.present(sheet, animated: true)
    }

    @MainActor
    func makeShareSheet(
        for file: RemoteTempFile,
        completion: (@MainActor (_ completed: Bool) -> Void)? = nil
    ) -> UIActivityViewController {
        let sheet = UIActivityViewController(activityItems: [file.url], applicationActivities: nil)
        sheet.completionWithItemsHandler = { [weak self] activity, completed, _, _ in
            guard completed || activity == nil else { return }
            Task { @MainActor in
                self?.remove(file)
                completion?(completed)
            }
        }
        ShareFileReaper.attach(to: sheet) { [weak self] in
            if let self { self.remove(file) } else { file.remove() }
        }
        return sheet
    }

    /// Presents `UIDocumentPickerViewController` to export `file` to the user's
    /// Files app, deleting the temp file once export completes, cancels, or is
    /// torn down. Uses iOS 14+ `forExporting:` when available and iOS 13
    /// `url:in:.exportToService` otherwise.
    @MainActor
    func presentDocumentExport(
        for file: RemoteTempFile,
        from presenter: UIViewController,
        sourceView: UIView,
        completion: (@MainActor (_ exported: Bool) -> Void)? = nil
    ) {
        let picker: UIDocumentPickerViewController
        if #available(iOS 14.0, *) {
            picker = UIDocumentPickerViewController(forExporting: [file.url], asCopy: true)
        } else {
            picker = UIDocumentPickerViewController(url: file.url, in: .exportToService)
        }
        let coordinator = DocumentPickerCoordinator(
            onPick: { [weak self] _ in
                self?.remove(file)
                completion?(true)
            },
            onCancel: { [weak self] in
                self?.remove(file)
                completion?(false)
            }
        )
        coordinator.attach(to: picker)
        ShareFileReaper.attach(to: picker) { [weak self] in
            if let self { self.remove(file) } else { file.remove() }
        }
        if let popover = picker.popoverPresentationController {
            popover.sourceView = sourceView
            popover.sourceRect = sourceView.bounds
        }
        presenter.topmostPresented.present(picker, animated: true)
    }

    /// Presents `UIDocumentPickerViewController` to pick one file from the
    /// phone for upload. Uses iOS 14+ `forOpeningContentTypes:` when available
    /// and iOS 13 `documentTypes:in:.import` otherwise.
    @MainActor
    static func presentDocumentImport(
        from presenter: UIViewController,
        sourceView: UIView,
        onPick: @escaping @MainActor (URL) -> Void,
        onCancel: (@MainActor () -> Void)? = nil
    ) {
        let picker: UIDocumentPickerViewController
        if #available(iOS 14.0, *) {
            picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        } else {
            picker = UIDocumentPickerViewController(documentTypes: ["public.item"], in: .import)
        }
        picker.allowsMultipleSelection = false
        let coordinator = DocumentPickerCoordinator(
            onPick: { urls in
                if let url = urls.first {
                    onPick(url)
                } else {
                    onCancel?()
                }
            },
            onCancel: { onCancel?() }
        )
        coordinator.attach(to: picker)
        if let popover = picker.popoverPresentationController {
            popover.sourceView = sourceView
            popover.sourceRect = sourceView.bounds
        }
        presenter.topmostPresented.present(picker, animated: true)
    }
}

@MainActor
private final class DocumentPickerCoordinator: NSObject, UIDocumentPickerDelegate {
    nonisolated(unsafe) private static var associationKey: UInt8 = 0
    private var onPick: (@MainActor ([URL]) -> Void)?
    private var onCancel: (@MainActor () -> Void)?
    private var finished = false

    init(onPick: @escaping @MainActor ([URL]) -> Void, onCancel: @escaping @MainActor () -> Void) {
        self.onPick = onPick
        self.onCancel = onCancel
    }

    func attach(to picker: UIDocumentPickerViewController) {
        picker.delegate = self
        objc_setAssociatedObject(picker, &Self.associationKey, self, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard !finished else { return }
        finished = true
        let handler = onPick
        onPick = nil
        onCancel = nil
        handler?(urls)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        guard !finished else { return }
        finished = true
        let handler = onCancel
        onPick = nil
        onCancel = nil
        handler?()
    }
}
