import Photos
import UIKit

/// Presents a standard system share sheet for captured media (images or videos)
/// stored in owner-only temporary files, ensuring deletion on completion, dismissal,
/// or forced teardown.
@MainActor
enum RemoteMediaShareSheet {
    static func present(
        file: TemporaryShareFile,
        store: TemporaryShareFiles,
        deleteOnFinish: Bool = true,
        from presenter: UIViewController,
        sourceView: UIView,
        completion: (@MainActor (_ completed: Bool) -> Void)? = nil
    ) {
        let sheet = UIActivityViewController(activityItems: [file.url], applicationActivities: nil)
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = sourceView
            popover.sourceRect = sourceView.bounds
        }
        sheet.completionWithItemsHandler = { activity, completed, _, _ in
            guard completed || activity == nil else { return }
            Task { @MainActor in
                if deleteOnFinish { store.remove(file) }
                completion?(completed)
            }
        }
        if deleteOnFinish {
            ShareFileReaper.attach(to: sheet) {
                store.remove(file)
            }
        }
        presenter.present(sheet, animated: true)
    }

    static func writeTemporaryMedia(
        data: Data,
        filename: String,
        in store: TemporaryShareFiles
    ) throws -> TemporaryShareFile {
        let file = try store.makeFile(named: filename)
        do {
            try data.write(to: file.url, options: .atomic)
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.complete, .posixPermissions: 0o600],
                ofItemAtPath: file.url.path
            )
            return file
        } catch {
            store.remove(file)
            throw error
        }
    }

    static func timestampSlug() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }
}
