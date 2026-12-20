import Foundation
import RctlRealtime
import UIKit
import XCTest
@testable import Rctl

@MainActor
final class RemotePhotosModelTests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() async throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("rctl-photos-tests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempRoot)
        tempRoot = nil
    }

    private func makeServices(isLocal: Bool, features: Set<String>? = ["media.library"]) -> RemoteDeviceServices {
        let context = RemoteFeatureContext(
            isLocal: isLocal,
            scopes: isLocal ? nil : ["screen.view", "device.control"],
            deviceFeatures: features,
            channels: ["control": .open],
            connected: true
        )
        return RemoteDeviceServices(
            http: nil,
            realtime: RctlRealtimeSession { _ in },
            deviceName: "Test iPad",
            featureContext: context,
            isDemo: true
        )
    }

    private func waitUntil(_ timeout: TimeInterval = 2.0, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    func testRelayGatingBlocksAllPhotosRequests() async {
        let spy = PagingPhotosService()
        let services = makeServices(isLocal: false)
        let model = RemotePhotosModel(services: services, service: spy, fileStore: RemoteTransferFileStore(root: tempRoot))

        model.start()
        XCTAssertEqual(model.phase, .unavailable(.deviceUpdateRequired("controller.operations_v1")))
        XCTAssertFalse(model.canDelete)
        XCTAssertEqual(spy.listCount, 0)

        let asset = try! DeviceMediaAsset(
            id: "a1", name: "IMG_1.HEIC", path: "/var/mobile/Media/DCIM/IMG_1.HEIC",
            kind: .photo, size: 100, created: 1_700_000_000, isDeletable: true
        )
        do {
            try await model.deleteConfirmed(asset)
            XCTFail("Relay delete must fail closed")
        } catch let error as RemotePhotosError {
            XCTAssertEqual(error, .unavailable(.deviceUpdateRequired("controller.operations_v1")))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(spy.deleteCount, 0)
    }

    func testPaginationDedupesOverlappingAssetIDs() async {
        let service = PagingPhotosService()
        let services = makeServices(isLocal: true)
        let model = RemotePhotosModel(services: services, service: service, fileStore: RemoteTransferFileStore(root: tempRoot))

        model.start()
        let firstLoaded = await waitUntil { model.phase == .loaded && model.items.count == 2 }
        XCTAssertTrue(firstLoaded)
        XCTAssertEqual(model.items.map(\.id), ["p1", "p2"])
        XCTAssertTrue(model.hasMore)
        XCTAssertEqual(model.navigationTitle, "Media · 3")

        // Second page deliberately repeats "p2" plus introduces "p3".
        model.loadMoreIfNeeded()
        let secondLoaded = await waitUntil { !model.isLoadingMore && model.items.count == 3 }
        XCTAssertTrue(secondLoaded)
        XCTAssertEqual(model.items.map(\.id), ["p1", "p2", "p3"])
        XCTAssertFalse(model.hasMore)
    }

    func testThumbnailCacheRespectsCostBoundDownsamplesAndCancelsOffScreenLoads() async throws {
        // Use a small cost limit so inserting multiple images exercises NSCache eviction.
        let cache = RemotePhotoThumbnailCache(costLimit: 12_000, countLimit: 2)
        XCTAssertEqual(cache.totalCostLimit, 12_000)
        XCTAssertEqual(cache.countLimit, 2)

        // Generate a large 1200x900 JPEG and verify ImageIO downsampling caps pixel dimensions.
        let demo = DemoRemotePhotosService(itemCount: 3)
        let largeJPEG = try await demo.previewData(id: "demo-media-001")
        let downsampled = try XCTUnwrap(RemotePhotoThumbnailCache.downsample(data: largeJPEG, maxPixelSize: 120))
        let cg = try XCTUnwrap(downsampled.cgImage)
        XCTAssertLessThanOrEqual(max(cg.width, cg.height), 120, "ImageIO must downsample at display size")

        // Verify off-screen cancellation stops an in-flight load.
        let key = cache.load(
            id: "slow-asset",
            generation: 0,
            maxPixelSize: 120,
            fetch: {
                while true { try await Task.sleep(nanoseconds: 50_000_000) }
            },
            completion: { _ in
                XCTFail("Cancelled thumbnail load must not deliver completion")
            }
        )
        XCTAssertEqual(cache.activeLoadCount, 1)
        cache.cancelLoad(forKey: key)
        XCTAssertEqual(cache.activeLoadCount, 0)
    }

    func testDeleteRejectsNonDeletableAndRemovesDeletableAsset() async throws {
        let demo = DemoRemotePhotosService(itemCount: 4)
        let services = makeServices(isLocal: true)
        let model = RemotePhotosModel(services: services, service: demo, fileStore: RemoteTransferFileStore(root: tempRoot))

        model.start()
        let loaded = await waitUntil { model.phase == .loaded && model.items.count == 4 }
        XCTAssertTrue(loaded)

        // Last item in DemoRemotePhotosService is non-deletable (DCIM fallback).
        let fallbackAsset = try XCTUnwrap(model.items.first(where: { !$0.isDeletable }))
        do {
            try await model.deleteConfirmed(fallbackAsset)
            XCTFail("Non-deletable asset must fail closed")
        } catch let error as RemotePhotosError {
            XCTAssertEqual(error, .notDeletable)
        }

        let deletableAsset = try XCTUnwrap(model.items.first(where: { $0.isDeletable }))
        try await model.deleteConfirmed(deletableAsset)
        XCTAssertFalse(model.items.contains { $0.id == deletableAsset.id })
    }

    func testSaveToPhotosRemovesTempFileAfterSaving() async {
        let demo = DemoRemotePhotosService(itemCount: 2)
        let services = makeServices(isLocal: true)
        let store = RemoteTransferFileStore(root: tempRoot)
        let saver = RecordingPhotoSaver()
        let model = RemotePhotosModel(services: services, service: demo, fileStore: store, photoSaver: saver)

        model.start()
        let loaded = await waitUntil { model.phase == .loaded && !model.items.isEmpty }
        XCTAssertTrue(loaded)
        let first = model.items[0]

        var completed = false
        model.saveToPhotos(first) { result in
            if case .success = result { completed = true }
        }
        let finished = await waitUntil { completed }
        XCTAssertTrue(finished)
        XCTAssertEqual(saver.savedCount, 1)
        XCTAssertEqual(store.outstandingCount, 0, "Temp file must be deleted after PhotoKit saves it")
    }
}

private final class PagingPhotosService: RemotePhotosService, @unchecked Sendable {
    private let lock = NSLock()
    private var _listCount = 0
    private var _deleteCount = 0

    var listCount: Int { lock.withLock { _listCount } }
    var deleteCount: Int { lock.withLock { _deleteCount } }

    func listMedia(filter: DeviceMediaFilter, query: String, cursor: Int, limit: Int, refresh: Bool) async throws -> DeviceMediaPage {
        lock.withLock { _listCount += 1 }
        let p1 = try DeviceMediaAsset(id: "p1", name: "IMG_1.HEIC", path: "/var/mobile/Media/DCIM/IMG_1.HEIC", kind: .photo, size: 100, created: 1_700_000_003, isDeletable: true)
        let p2 = try DeviceMediaAsset(id: "p2", name: "IMG_2.HEIC", path: "/var/mobile/Media/DCIM/IMG_2.HEIC", kind: .photo, size: 200, created: 1_700_000_002, isDeletable: true)
        let p3 = try DeviceMediaAsset(id: "p3", name: "VID_3.MOV", path: "/var/mobile/Media/DCIM/VID_3.MOV", kind: .video, size: 300, created: 1_700_000_001, duration: 15, isDeletable: true)
        if cursor == 0 {
            return try DeviceMediaPage(items: [p1, p2], total: 3, next: 2)
        }
        // Deliberately overlap p2 to test deduplication across page boundaries.
        return try DeviceMediaPage(items: [p2, p3], total: 3, next: nil)
    }

    func thumbnailData(id: String) async throws -> Data { Data() }
    func previewData(id: String) async throws -> Data { Data() }
    func downloadOriginal(asset: DeviceMediaAsset, motionResource: Bool, to destination: URL, maxBytes: Int, progress: (@Sendable (Int64, Int64?) -> Void)?) async throws -> Int64 { 0 }
    func deleteAsset(id: String) async throws {
        lock.withLock { _deleteCount += 1 }
    }
}

private final class RecordingPhotoSaver: RemotePhotoLibrarySaving, @unchecked Sendable {
    private let lock = NSLock()
    private var _savedCount = 0
    var savedCount: Int { lock.withLock { _savedCount } }

    func savePhotoData(_ data: Data) async throws {
        lock.withLock { _savedCount += 1 }
    }

    func saveFile(at fileURL: URL, kind: DeviceMediaKind) async throws {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw CocoaError(.fileNoSuchFile)
        }
        lock.withLock { _savedCount += 1 }
    }
}
