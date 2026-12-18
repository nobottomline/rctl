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

/// Add-only authorization on iOS 14+, the full authorization API on iOS 13
/// (add-only does not exist there).
final class SystemRemotePhotoLibrarySaver: RemotePhotoLibrarySaving {
    static let shared = SystemRemotePhotoLibrarySaver()

    func savePhotoData(_ data: Data) async throws {
        try await ensureAuthorization()
        try await performLibraryChange {
            PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil)
        }
    }

    func saveFile(at url: URL, kind: DeviceMediaKind) async throws {
        try await ensureAuthorization()
        try await performLibraryChange {
            let options = PHAssetResourceCreationOptions()
            options.shouldMoveFile = false
            PHAssetCreationRequest.forAsset().addResource(with: kind == .video ? .video : .photo,
                                                         fileURL: url, options: options)
        }
    }

    private func ensureAuthorization() async throws {
        let granted: Bool
        if #available(iOS 14, *) {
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
        } else {
            switch PHPhotoLibrary.authorizationStatus() {
            case .authorized:
                granted = true
            case .notDetermined:
                let next = await withCheckedContinuation { continuation in
                    PHPhotoLibrary.requestAuthorization { continuation.resume(returning: $0) }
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

/// Debug demo and tests: never prompts and never writes to the library.
final class DemoRemotePhotoLibrarySaver: RemotePhotoLibrarySaving {
    func savePhotoData(_ data: Data) async throws {}
    func saveFile(at url: URL, kind: DeviceMediaKind) async throws {}
}
