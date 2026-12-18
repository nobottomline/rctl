import Photos
import RctlRealtime
import UIKit

/// Saves a downloaded photo or video file into the local device's Photos
/// library using add-only authorization on iOS 14+ and the standard
/// authorization flow on iOS 13.
protocol RemotePhotoLibrarySaving: Sendable {
    func save(fileURL: URL, kind: DeviceMediaKind) async throws
}

final class SystemPhotoLibrarySaver: RemotePhotoLibrarySaving, @unchecked Sendable {
    func save(fileURL: URL, kind: DeviceMediaKind) async throws {
        let authorized = await requestAddAuthorization()
        guard authorized else { throw RemotePhotosError.photoLibraryDenied }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetCreationRequest.forAsset()
                let resourceType: PHAssetResourceType = kind == .video ? .video : .photo
                let options = PHAssetResourceCreationOptions()
                options.shouldMoveFile = false
                request.addResource(with: resourceType, fileURL: fileURL, options: options)
            }, completionHandler: { success, error in
                if success {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: error ?? RemotePhotosError.device("Could not save to Photos."))
                }
            })
        }
    }

    private func requestAddAuthorization() async -> Bool {
        if #available(iOS 14.0, *) {
            let current = PHPhotoLibrary.authorizationStatus(for: .addOnly)
            switch current {
            case .authorized, .limited:
                return true
            case .denied, .restricted:
                return false
            case .notDetermined:
                let granted = await withCheckedContinuation { (continuation: CheckedContinuation<PHAuthorizationStatus, Never>) in
                    PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                        continuation.resume(returning: status)
                    }
                }
                return granted == .authorized || granted == .limited
            @unknown default:
                return false
            }
        } else {
            let current = PHPhotoLibrary.authorizationStatus()
            switch current {
            case .authorized:
                return true
            case .notDetermined:
                let granted = await withCheckedContinuation { (continuation: CheckedContinuation<PHAuthorizationStatus, Never>) in
                    PHPhotoLibrary.requestAuthorization { status in
                        continuation.resume(returning: status)
                    }
                }
                return granted == .authorized
            default:
                return false
            }
        }
    }
}
