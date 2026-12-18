import Foundation
import RctlRealtime
import UIKit
import XCTest
@testable import Rctl

/// Photos save errors, temporary roots swept after a crash, and one
/// screenshot share store per session.
@MainActor
final class RemoteSharedFilesTests: XCTestCase {
    func testPhotosDenialMapsToAccessDeniedOnEveryPath() {
        // PhotoKit (iOS 14+ add-only) and the iOS 13 UIKit album functions.
        XCTAssertEqual(RemotePhotoLibraryError(saveError: NSError(domain: "PHPhotosErrorDomain", code: 3311)), .accessDenied)
        XCTAssertEqual(RemotePhotoLibraryError(saveError: NSError(domain: "PHPhotosErrorDomain", code: 3310)), .accessDenied)
        XCTAssertEqual(RemotePhotoLibraryError(saveError: NSError(domain: "ALAssetsLibraryErrorDomain", code: -3311)), .accessDenied)
        let other = NSError(domain: NSCocoaErrorDomain, code: 4, userInfo: [NSLocalizedDescriptionKey: "No space left."])
        XCTAssertEqual(RemotePhotoLibraryError(saveError: other), .saveFailed("No space left."))
        XCTAssertEqual(RemotePhotoLibraryError(saveError: nil), .saveFailed("Could not save to Photos."))
    }

    func testTemporaryRootsLeftByAnEarlierRunAreSwept() throws {
        let manager = FileManager.default
        let earlier = Date().addingTimeInterval(-3_600)
        var leftovers: [URL] = []
        for root in [RemoteTemporaryRoots.transfers, RemoteTemporaryRoots.cameraExport, RemoteTemporaryRoots.screenshotShare] {
            let entry = root.appendingPathComponent("leftover-\(UUID().uuidString)", isDirectory: true)
            try manager.createDirectory(at: entry, withIntermediateDirectories: true)
            try Data("partial".utf8).write(to: entry.appendingPathComponent("partial.bin"))
            try manager.setAttributes([.creationDate: earlier], ofItemAtPath: entry.path)
            leftovers.append(entry)
        }
        RemoteTemporaryRoots.sweepEarlierRuns()
        for entry in leftovers {
            XCTAssertFalse(manager.fileExists(atPath: entry.path), "\(entry.deletingLastPathComponent().lastPathComponent) is swept")
        }
    }

    func testScreenshotShareFilesAreOneStorePerSession() throws {
        let services = RemoteDeviceServices(
            http: nil, realtime: RctlRealtimeSession { _ in }, deviceName: "Test iPad",
            featureContext: RemoteFeatureContext(isLocal: true, scopes: nil, deviceFeatures: nil, channels: [:], connected: true),
            isDemo: true
        )
        let host = UIViewController()
        let coordinator = RemoteToolCoordinator(services: services, model: nil, host: host)
        let first = coordinator.screenshotShareFiles
        XCTAssertTrue(first === coordinator.screenshotShareFiles, "every screenshot reuses the session's store")

        let file = try first.makeFile(named: "screenshot.png")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.url.path))
        services.invalidate()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path), "the session end removes its share files")
    }
}
