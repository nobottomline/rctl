import UIKit

/// A file written for one share sheet.
struct TemporaryShareFile: Equatable, Sendable {
    let url: URL
    /// Its private directory, removed with it.
    let directory: URL

    /// Deletes the file with its directory.
    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}

/// App-private files that exist only while a share sheet needs them (device
/// packages for AirDrop or Files). A package carries a one-time enrollment
/// credential, so every path ends in deletion:
///
/// - each file lives in its own owner-only directory with complete data
///   protection, excluded from backup;
/// - the share sheet deletes it when it completes, is dismissed, or goes away
///   without calling back (a forced dismissal);
/// - `removeAll()` deletes whatever is still outstanding when administration
///   closes;
/// - `sweep()` removes leftovers of a previous run that ended early, never a
///   file this run created.
final class TemporaryShareFiles: @unchecked Sendable {
    let root: URL
    /// Entries created before this moment belong to an earlier run.
    private let createdAt: Date
    private let lock = NSLock()
    /// Names of the directories (direct children of `root`) holding files
    /// this instance made and has not removed yet.
    private var outstanding: Set<String> = []

    init(root: URL = FileManager.default.temporaryDirectory.appendingPathComponent("rctl-share", isDirectory: true)) {
        self.root = root
        createdAt = Date()
    }

    /// An empty, owner-only file named `filename` in a fresh directory.
    /// `filename` must be one plain path component.
    func makeFile(named filename: String) throws -> TemporaryShareFile {
        guard Self.isSafeFilename(filename) else { throw CocoaError(.fileWriteInvalidFileName) }
        let manager = FileManager.default
        try createDirectory(root)
        let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        // Registered first, so a concurrent sweep can never take it.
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
        return TemporaryShareFile(url: url, directory: directory)
    }

    /// Gives a downloaded file its final, user-facing name inside its directory.
    func rename(_ file: TemporaryShareFile, to filename: String) throws -> TemporaryShareFile {
        guard Self.isSafeFilename(filename) else { throw CocoaError(.fileWriteInvalidFileName) }
        guard filename != file.url.lastPathComponent else { return file }
        let destination = file.directory.appendingPathComponent(filename, isDirectory: false)
        try FileManager.default.moveItem(at: file.url, to: destination)
        return TemporaryShareFile(url: destination, directory: file.directory)
    }

    func remove(_ file: TemporaryShareFile) {
        file.remove()
        untrack(file.directory)
    }

    /// Deletes every file this instance made that still exists.
    func removeAll() {
        lock.lock()
        let names = outstanding
        outstanding.removeAll()
        lock.unlock()
        for name in names { try? FileManager.default.removeItem(at: root.appendingPathComponent(name, isDirectory: true)) }
    }

    /// Deletes what an earlier run left under the root. Called once after
    /// launch; entries this run created (outstanding, or created since this
    /// instance) are kept, so a share that starts right after launch survives.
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

    /// One plain path component: not empty, not `.` or `..`, no separators
    /// or control characters, at most 255 UTF-8 bytes.
    static func isSafeFilename(_ name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != "..", name.utf8.count <= 255 else { return false }
        return !name.unicodeScalars.contains { scalar in
            scalar == "/" || scalar == "\\" || scalar == ":" || CharacterSet.controlCharacters.contains(scalar)
        }
    }

    private func track(_ directory: URL) {
        lock.lock()
        outstanding.insert(directory.lastPathComponent)
        lock.unlock()
    }

    private func untrack(_ directory: URL) {
        lock.lock()
        outstanding.remove(directory.lastPathComponent)
        lock.unlock()
    }

    private func isOutstanding(_ name: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return outstanding.contains(name)
    }

    /// Files made and not yet removed.
    var outstandingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return outstanding.count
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

    /// Activities that would copy the package somewhere it outlives the share
    /// or does not belong: the system pasteboard (readable by other apps and
    /// synced by Universal Clipboard), contacts, Reading List, Photos, print.
    static let excludedActivityTypes: [UIActivity.ActivityType] = [
        .copyToPasteboard, .assignToContact, .addToReadingList, .saveToCameraRoll, .print, .openInIBooks, .markupAsPDF,
        .postToFacebook, .postToTwitter, .postToWeibo, .postToTencentWeibo, .postToFlickr, .postToVimeo,
    ]

    /// Presents the system share sheet for `file` and deletes the file when
    /// the sheet completes or is dismissed, whatever the user chose, or when
    /// the sheet is released without calling back.
    @MainActor
    func presentShareSheet(for file: TemporaryShareFile, from presenter: UIViewController, sourceView: UIView,
                           completion: (@MainActor (_ completed: Bool) -> Void)? = nil) {
        let sheet = makeShareSheet(for: file, completion: completion)
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = sourceView
            popover.sourceRect = sourceView.bounds
        }
        presenter.present(sheet, animated: true)
    }

    /// The share sheet `presentShareSheet` shows, with its cleanup attached.
    @MainActor
    func makeShareSheet(for file: TemporaryShareFile, completion: (@MainActor (_ completed: Bool) -> Void)? = nil) -> UIActivityViewController {
        let sheet = UIActivityViewController(activityItems: [file.url], applicationActivities: nil)
        sheet.excludedActivityTypes = Self.excludedActivityTypes
        // UIKit calls this on the main thread but does not declare it; hop
        // instead of assuming, so a future change cannot trap. It also calls
        // it with `completed == false` and an activity when one activity (an
        // AirDrop target, Save to Files) was cancelled while the sheet stays
        // up: the file must survive that. Only a finished share or the sheet
        // closing (no activity) ends it; the reaper covers a forced close.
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
}

/// Deletes a share file when its share sheet is released. A sheet torn down
/// with its presenter (administration closing, a forced dismissal) may never
/// call its completion handler; its deallocation still runs this.
final class ShareFileReaper: NSObject {
    nonisolated(unsafe) private static var key: UInt8 = 0
    private let reap: @Sendable () -> Void

    private init(_ reap: @escaping @Sendable () -> Void) {
        self.reap = reap
    }

    deinit { reap() }

    @MainActor
    static func attach(to sheet: UIViewController, _ reap: @escaping @Sendable () -> Void) {
        objc_setAssociatedObject(sheet, &key, ShareFileReaper(reap), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

#if DEBUG
    @MainActor
    static func isAttached(to sheet: UIViewController) -> Bool {
        objc_getAssociatedObject(sheet, &key) is ShareFileReaper
    }
#endif
}

/// A share sheet for a secret given as text or a link (an enrollment token, a
/// guest invitation). It leaves out the same activities as package files, so
/// the secret never lands on the system pasteboard or in synced lists.
@MainActor
enum SecretShareSheet {
    static func make(items: [Any]) -> UIActivityViewController {
        let sheet = UIActivityViewController(activityItems: items, applicationActivities: nil)
        sheet.excludedActivityTypes = TemporaryShareFiles.excludedActivityTypes
        return sheet
    }
}
