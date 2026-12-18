import UIKit

/// A file written for one share sheet.
struct TemporaryShareFile: Equatable, Sendable {
    let url: URL
    /// Its private directory, removed with it.
    let directory: URL
}

/// App-private files that exist only while a share sheet needs them (device
/// packages for AirDrop or Files). Each file lives in its own directory with
/// complete data protection, excluded from backup, and is deleted when the
/// share sheet finishes or is dismissed. `sweep()` removes leftovers from a
/// previous run that ended early.
final class TemporaryShareFiles: Sendable {
    let root: URL

    init(root: URL = FileManager.default.temporaryDirectory.appendingPathComponent("rctl-share", isDirectory: true)) {
        self.root = root
    }

    /// An empty, protected file named `filename` (a sanitized name) in a fresh directory.
    func makeFile(named filename: String) throws -> TemporaryShareFile {
        let manager = FileManager.default
        try createDirectory(root)
        let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try createDirectory(directory)
        let url = directory.appendingPathComponent(filename, isDirectory: false)
        guard manager.createFile(atPath: url.path, contents: nil, attributes: Self.fileAttributes) else {
            try? manager.removeItem(at: directory)
            throw CocoaError(.fileWriteUnknown)
        }
        return TemporaryShareFile(url: url, directory: directory)
    }

    /// Gives a downloaded file its final, user-facing name inside its directory.
    func rename(_ file: TemporaryShareFile, to filename: String) throws -> TemporaryShareFile {
        guard filename != file.url.lastPathComponent else { return file }
        let destination = file.directory.appendingPathComponent(filename, isDirectory: false)
        try FileManager.default.moveItem(at: file.url, to: destination)
        return TemporaryShareFile(url: destination, directory: file.directory)
    }

    func remove(_ file: TemporaryShareFile) {
        try? FileManager.default.removeItem(at: file.directory)
    }

    /// Deletes everything under the root. Called once after launch.
    func sweep() {
        try? FileManager.default.removeItem(at: root)
    }

    private func createDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: Self.fileAttributes)
        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        var target = url
        try target.setResourceValues(excluded)
    }

    private static var fileAttributes: [FileAttributeKey: Any] {
        [.protectionKey: FileProtectionType.complete, .posixPermissions: 0o700]
    }

    /// Presents the system share sheet for `file` and deletes the file when
    /// the sheet completes or is dismissed, whatever the user chose.
    @MainActor
    func presentShareSheet(for file: TemporaryShareFile, from presenter: UIViewController, sourceView: UIView,
                           completion: (@MainActor (_ completed: Bool) -> Void)? = nil) {
        let sheet = UIActivityViewController(activityItems: [file.url], applicationActivities: nil)
        sheet.completionWithItemsHandler = { [weak self] _, completed, _, _ in
            MainActor.assumeIsolated {
                self?.remove(file)
                completion?(completed)
            }
        }
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = sourceView
            popover.sourceRect = sourceView.bounds
        }
        presenter.present(sheet, animated: true)
    }
}
