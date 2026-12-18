import Photos
import UIKit

enum RemotePhotoLibraryError: LocalizedError, Equatable, Sendable {
    case accessDenied
    case saveFailed(String)

    var errorDescription: String? {
        switch self {
        case .accessDenied:
            return "Photos access is off. Allow adding photos in Settings."
        case let .saveFailed(message):
            return message
        }
    }
}

protocol RemotePhotoLibrarySaving: Sendable {
    func savePhotoData(_ data: Data) async throws
    func saveVideoFile(at url: URL) async throws
}

/// Saves screenshots, camera stills, and remuxed MP4 recordings to the Photos library.
/// Uses the add-only authorization level on iOS 14+ and the legacy authorization API on iOS 13.
final class SystemRemotePhotoLibrarySaver: RemotePhotoLibrarySaving {
    static let shared = SystemRemotePhotoLibrarySaver()

    func savePhotoData(_ data: Data) async throws {
        try await ensureAuthorization()
        try await performLibraryChange {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .photo, data: data, options: nil)
        }
    }

    func saveVideoFile(at url: URL) async throws {
        try await ensureAuthorization()
        try await performLibraryChange {
            guard PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url) != nil else {
                return
            }
        }
    }

    private func ensureAuthorization() async throws {
        let granted: Bool
        if #available(iOS 14, *) {
            let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
            switch status {
            case .authorized, .limited:
                granted = true
            case .notDetermined:
                let next = await withCheckedContinuation { continuation in
                    PHPhotoLibrary.requestAuthorization(for: .addOnly) { result in
                        continuation.resume(returning: result)
                    }
                }
                granted = next == .authorized || next == .limited
            default:
                granted = false
            }
        } else {
            let status = PHPhotoLibrary.authorizationStatus()
            switch status {
            case .authorized:
                granted = true
            case .notDetermined:
                let next = await withCheckedContinuation { continuation in
                    PHPhotoLibrary.requestAuthorization { result in
                        continuation.resume(returning: result)
                    }
                }
                granted = next == .authorized
            default:
                granted = false
            }
        }
        guard granted else { throw RemotePhotoLibraryError.accessDenied }
    }

    private func performLibraryChange(_ changes: @escaping @Sendable () -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges(changes) { success, error in
                if success {
                    continuation.resume()
                } else {
                    let message = error?.localizedDescription ?? "Could not save to Photos."
                    continuation.resume(throwing: RemotePhotoLibraryError.saveFailed(message))
                }
            }
        }
    }
}

/// In-memory photo saver used by Debug demo mode so UI tests and reviewers never
/// trigger the system Photos prompt or write synthetic media into the simulator library.
final class DemoRemotePhotoLibrarySaver: RemotePhotoLibrarySaving {
    func savePhotoData(_ data: Data) async throws {}
    func saveVideoFile(at url: URL) async throws {}
}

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
