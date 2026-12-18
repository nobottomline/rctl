import Photos
import RctlRealtime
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

/// Saves media from the controlled device into this phone's Photos library.
/// Shared by Photos, Camera and Screenshot so there is one authorization path.
protocol RemotePhotoLibrarySaving: Sendable {
    func savePhotoData(_ data: Data) async throws
    /// Saves a downloaded original. The file is copied, never moved.
    func saveFile(at url: URL, kind: DeviceMediaKind) async throws
}

extension RemotePhotoLibrarySaving {
    func saveVideoFile(at url: URL) async throws {
        try await saveFile(at: url, kind: .video)
    }
}

/// Add-only authorization on iOS 14+. iOS 13 has no add-only PhotoKit API:
/// `PHPhotoLibrary` authorization there means full read access, which needs a
/// usage string this app deliberately does not declare (requesting it would
/// terminate the app). On iOS 13 the UIKit save functions are used instead;
/// they show the system's add-only prompt themselves.
final class SystemRemotePhotoLibrarySaver: RemotePhotoLibrarySaving {
    static let shared = SystemRemotePhotoLibrarySaver()

    func savePhotoData(_ data: Data) async throws {
        guard #available(iOS 14, *) else {
            // The UIKit path decodes the whole image first; refuse huge canvases.
            try RemoteImageLimits.validate(data, maxSide: RemoteImageLimits.maxLibraryPixelsPerSide,
                                        maxPixels: RemoteImageLimits.maxLibraryPixels)
            guard let image = UIImage(data: data) else {
                throw RemotePhotoLibraryError.saveFailed("Could not read this image.")
            }
            try await LegacyPhotoAlbumWriter.saveImage(image)
            return
        }
        try await ensureAddOnlyAuthorization()
        try await performLibraryChange {
            PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil)
        }
    }

    func saveFile(at url: URL, kind: DeviceMediaKind) async throws {
        guard #available(iOS 14, *) else {
            if kind == .video {
                try await LegacyPhotoAlbumWriter.saveVideo(at: url)
            } else {
                let data = try Data(contentsOf: url, options: .mappedIfSafe)
                try RemoteImageLimits.validate(data, maxSide: RemoteImageLimits.maxLibraryPixelsPerSide,
                                        maxPixels: RemoteImageLimits.maxLibraryPixels)
                guard let image = UIImage(data: data) else {
                    throw RemotePhotoLibraryError.saveFailed("Could not read this image.")
                }
                try await LegacyPhotoAlbumWriter.saveImage(image)
            }
            return
        }
        try await ensureAddOnlyAuthorization()
        try await performLibraryChange {
            let options = PHAssetResourceCreationOptions()
            options.shouldMoveFile = false
            PHAssetCreationRequest.forAsset().addResource(with: kind == .video ? .video : .photo,
                                                         fileURL: url, options: options)
        }
    }

    @available(iOS 14, *)
    private func ensureAddOnlyAuthorization() async throws {
        let granted: Bool
        switch PHPhotoLibrary.authorizationStatus(for: .addOnly) {
        case .authorized, .limited:
            granted = true
        case .notDetermined:
            let next = await withCheckedContinuation { continuation in
                PHPhotoLibrary.requestAuthorization(for: .addOnly) { continuation.resume(returning: $0) }
            }
            granted = next == .authorized || next == .limited
        default:
            granted = false
        }
        guard granted else { throw RemotePhotoLibraryError.accessDenied }
    }

    private func performLibraryChange(_ changes: @escaping @Sendable () -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges(changes) { success, error in
                if success {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: RemotePhotoLibraryError(saveError: error))
                }
            }
        }
    }
}

extension RemotePhotoLibraryError {
    /// Maps a save failure from PhotoKit or the UIKit album functions. A
    /// denial arrives as `PHPhotosErrorDomain` 3311/3310 (user denied /
    /// restricted) or, from the UIKit functions on iOS 13, as the legacy
    /// assets-library codes -3311/-3310.
    init(saveError error: Error?) {
        guard let error else {
            self = .saveFailed("Could not save to Photos.")
            return
        }
        let nsError = error as NSError
        let denied: Set<Int>
        switch nsError.domain {
        case "PHPhotosErrorDomain": denied = [3310, 3311, 3312]
        case "ALAssetsLibraryErrorDomain": denied = [-3310, -3311, -3312]
        default: denied = []
        }
        self = denied.contains(nsError.code) ? .accessDenied : .saveFailed(nsError.localizedDescription)
    }
}

/// iOS 13 only: `UIImageWriteToSavedPhotosAlbum` and
/// `UISaveVideoAtPathToSavedPhotosAlbum` report through an Objective-C
/// target/selector pair. Each save gets its own one-shot target that keeps
/// itself alive until UIKit calls back.
@MainActor
private final class LegacyPhotoAlbumWriter: NSObject {
    private var continuation: CheckedContinuation<Void, Error>?
    private var retainedSelf: LegacyPhotoAlbumWriter?

    static func saveImage(_ image: UIImage) async throws {
        try await LegacyPhotoAlbumWriter().run { writer in
            UIImageWriteToSavedPhotosAlbum(image, writer,
                                           #selector(LegacyPhotoAlbumWriter.image(_:didFinishSavingWithError:contextInfo:)),
                                           nil)
        }
    }

    static func saveVideo(at url: URL) async throws {
        guard UIVideoAtPathIsCompatibleWithSavedPhotosAlbum(url.path) else {
            throw RemotePhotoLibraryError.saveFailed("This video can't be saved to Photos.")
        }
        try await LegacyPhotoAlbumWriter().run { writer in
            UISaveVideoAtPathToSavedPhotosAlbum(url.path, writer,
                                                #selector(LegacyPhotoAlbumWriter.video(_:didFinishSavingWithError:contextInfo:)),
                                                nil)
        }
    }

    private func run(_ start: (LegacyPhotoAlbumWriter) -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.continuation = continuation
            retainedSelf = self
            start(self)
        }
    }

    @objc private func image(_ image: UIImage, didFinishSavingWithError error: NSError?,
                             contextInfo: UnsafeMutableRawPointer?) {
        finish(error)
    }

    @objc private func video(_ path: String, didFinishSavingWithError error: NSError?,
                             contextInfo: UnsafeMutableRawPointer?) {
        finish(error)
    }

    private func finish(_ error: NSError?) {
        let continuation = continuation
        self.continuation = nil
        retainedSelf = nil
        if let error {
            continuation?.resume(throwing: RemotePhotoLibraryError(saveError: error))
        } else {
            continuation?.resume()
        }
    }
}

/// Debug demo and tests: never prompts and never writes to the library.
final class DemoRemotePhotoLibrarySaver: RemotePhotoLibrarySaving {
    func savePhotoData(_ data: Data) async throws {}
    func saveFile(at url: URL, kind: DeviceMediaKind) async throws {}
}
