import Foundation
import ImageIO
import RctlRealtime
import UIKit
import XCTest
@testable import Rctl

/// Paging recovery, background interruption and bounded animated decodes.
@MainActor
final class RemotePhotosPagingTests: XCTestCase {
    private func makeServices() -> RemoteDeviceServices {
        RemoteDeviceServices(
            http: nil,
            realtime: RctlRealtimeSession { _ in },
            deviceName: "Test iPad",
            featureContext: RemoteFeatureContext(isLocal: true, scopes: nil, deviceFeatures: ["media.library"],
                                                 channels: [:], connected: true),
            isDemo: true
        )
    }

    private func wait(_ timeout: TimeInterval = 2, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return false }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return true
    }

    // MARK: Paging

    func testSearchCanContinueAfterAnEmptyBatch() async throws {
        let service = ScriptedPhotosService()
        service.pages = [0: .page(ids: [], next: 60), 60: .page(ids: ["match"], next: nil)]
        let model = RemotePhotosModel(services: makeServices(), service: service)
        let controller = RemotePhotosViewController(model: model)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        controller.beginAppearanceTransition(true, animated: false)
        controller.endAppearanceTransition()
        _ = await wait { model.phase == .loaded }
        model.setSearchQuery("match", debounceNanoseconds: 0)
        func action() -> RCButton? {
            subviews(of: RCButton.self, in: controller.view).first {
                $0.accessibilityIdentifier == "photos-continue-search"
            }
        }
        let offered = await wait { model.phase == .loaded && model.hasMore && action() != nil }
        XCTAssertTrue(offered)
        let button = try XCTUnwrap(action())
        button.onTap?()
        let found = await wait { model.items.map(\.id) == ["match"] }
        XCTAssertTrue(found)
        XCTAssertEqual(service.requestedCursors.last, 60)
        XCTAssertFalse(model.hasMore)
    }

    func testCursorThatDoesNotAdvanceEndsPaging() async {
        let service = ScriptedPhotosService()
        service.pages = [0: .page(ids: ["a", "b"], next: 2), 2: .page(ids: ["c"], next: 2)]
        let model = RemotePhotosModel(services: makeServices(), service: service)
        model.start()
        _ = await wait { model.phase == .loaded }
        XCTAssertTrue(model.hasMore)

        model.loadMoreIfNeeded()
        let appended = await wait { model.items.count == 3 }
        XCTAssertTrue(appended)
        XCTAssertFalse(model.hasMore, "a repeated cursor would request the same page forever")
        model.loadMoreIfNeeded()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(service.requestedCursors, [0, 2])
    }

    func testFailedPageShowsInTheBannerAndFooterAndRetryRecovers() async throws {
        let service = ScriptedPhotosService()
        service.pages = [0: .page(ids: (0..<60).map { "p\($0)" }, next: 60), 60: .failure]
        let model = RemotePhotosModel(services: makeServices(), service: service)
        let controller = RemotePhotosViewController(model: model)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        controller.beginAppearanceTransition(true, animated: false)
        controller.endAppearanceTransition()
        _ = await wait { model.phase == .loaded }
        controller.view.layoutIfNeeded()

        model.loadMoreIfNeeded()
        let failed = await wait { model.loadMoreError != nil }
        XCTAssertTrue(failed)
        // Scroll to the end so the footer is on screen.
        _ = await wait {
            controller.view.layoutIfNeeded()
            return true
        }
        let collection = try XCTUnwrap(subviews(of: UICollectionView.self, in: controller.view).first)
        collection.layoutIfNeeded()
        collection.setContentOffset(CGPoint(x: 0, y: max(0, collection.contentSize.height - collection.bounds.height)), animated: false)
        collection.layoutIfNeeded()
        let footerFailed = await wait {
            controller.view.layoutIfNeeded()
            return controller.visibleFooterStateForTesting == "failed"
        }
        XCTAssertTrue(footerFailed, "the visible footer offers Retry, not a stuck spinner")
        XCTAssertTrue(controller.isNoticeBannerVisibleForTesting, "the failed page also shows in the banner")

        service.pages[60] = .page(ids: ["last"], next: nil)
        model.retryLoadMore()
        let recovered = await wait { model.items.count == 61 && !model.hasMore }
        XCTAssertTrue(recovered)
        let footerHidden = await wait {
            controller.view.layoutIfNeeded()
            return controller.visibleFooterStateForTesting != "failed"
        }
        XCTAssertTrue(footerHidden)
    }

    func testFirstPageCutShortByBackgroundingReloadsOnReturn() async {
        let service = ScriptedPhotosService()
        service.pages = [0: .page(ids: ["a"], next: nil)]
        service.holdFirstPage = true
        let model = RemotePhotosModel(services: makeServices(), service: service)
        model.start()
        _ = await wait { service.requestedCursors.count == 1 }
        model.suspendForBackground()
        XCTAssertEqual(model.phase, .loading)

        service.holdFirstPage = false
        model.resumeFromBackground()
        let loaded = await wait { model.phase == .loaded }
        XCTAssertTrue(loaded)
        XCTAssertEqual(model.items.map(\.id), ["a"])
    }

    // MARK: Animated decode budget

    func testAnimationPlanFitsTheBudgetByShrinkingThenSkippingFrames() throws {
        let budget = RemotePhotoThumbnailCache.animationDecodeBudget
        // A small animation decodes as is.
        let small = try XCTUnwrap(RemotePhotoThumbnailCache.animationDecodePlan(
            frameCount: 10, pixelWidth: 400, pixelHeight: 300, maxPixelSize: 1_200, maxFrames: 120))
        XCTAssertEqual(small.pixelSize, 400)
        XCTAssertEqual(small.stride, 1)
        XCTAssertEqual(small.decodedFrames, 10)

        // 120 frames at 1200 px would be ~690 MB; frames shrink first.
        let large = try XCTUnwrap(RemotePhotoThumbnailCache.animationDecodePlan(
            frameCount: 120, pixelWidth: 4_000, pixelHeight: 4_000, maxPixelSize: 1_200, maxFrames: 120))
        XCTAssertLessThanOrEqual(large.estimatedBytes, budget)
        XCTAssertLessThan(large.pixelSize, 1_200)
        XCTAssertGreaterThanOrEqual(large.pixelSize, RemotePhotoThumbnailCache.animationMinimumPixelSize)

        // Past the size floor, frames are skipped across the whole animation.
        let long = try XCTUnwrap(RemotePhotoThumbnailCache.animationDecodePlan(
            frameCount: 1_500, pixelWidth: 2_000, pixelHeight: 2_000, maxPixelSize: 1_200, maxFrames: 120))
        XCTAssertLessThanOrEqual(long.estimatedBytes, budget)
        XCTAssertLessThanOrEqual(long.decodedFrames, 120)
        XCTAssertEqual(long.sourceFrames, 1_500)
        XCTAssertGreaterThan(long.stride, 1)

        XCTAssertNil(RemotePhotoThumbnailCache.animationDecodePlan(
            frameCount: 0, pixelWidth: 10, pixelHeight: 10, maxPixelSize: 100, maxFrames: 10))
        XCTAssertNil(RemotePhotoThumbnailCache.animationDecodePlan(
            frameCount: 3, pixelWidth: 0, pixelHeight: 10, maxPixelSize: 100, maxFrames: 10))
    }

    func testAnimatedDecodeStaysWithinItsBudget() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rctl-anim-\(UUID().uuidString).gif")
        defer { try? FileManager.default.removeItem(at: url) }
        try Self.writeGIF(to: url, frames: 24, side: 256)

        // A budget for about four 256 px frames.
        let budget = 256 * 256 * 4 * 4
        let image = try XCTUnwrap(RemotePhotoThumbnailCache.decodeAnimatedImage(from: url, maxPixelSize: 256,
                                                                               maxFrames: 120, budgetBytes: budget))
        let frames = image.images ?? [image]
        let decoded = frames.reduce(0) { total, frame in
            total + (frame.cgImage.map { $0.bytesPerRow * $0.height } ?? 0)
        }
        XCTAssertLessThanOrEqual(decoded, budget)
        XCTAssertGreaterThan(frames.count, 1, "still animates")
    }

    private static func writeGIF(to url: URL, frames: Int, side: Int) throws {
        let type = "com.compuserve.gif" as CFString
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type, frames, nil))
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side),
                                               format: { let f = UIGraphicsImageRendererFormat(); f.scale = 1; return f }())
        for index in 0..<frames {
            let image = renderer.image { context in
                UIColor(hue: CGFloat(index) / CGFloat(frames), saturation: 0.8, brightness: 0.9, alpha: 1).setFill()
                context.fill(CGRect(x: 0, y: 0, width: side, height: side))
            }
            let props = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.05]] as CFDictionary
            CGImageDestinationAddImage(destination, try XCTUnwrap(image.cgImage), props)
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }

    private func subviews<T: UIView>(of type: T.Type, in view: UIView) -> [T] {
        view.subviews.flatMap { child -> [T] in ((child as? T).map { [$0] } ?? []) + subviews(of: type, in: child) }
    }
}

private final class ScriptedPhotosService: RemotePhotosService, @unchecked Sendable {
    enum Page {
        case page(ids: [String], next: Int?)
        case failure
    }

    private let lock = NSLock()
    private var _pages: [Int: Page] = [:]
    private var _cursors: [Int] = []
    private var _holdFirstPage = false

    var pages: [Int: Page] {
        get { lock.withLock { _pages } }
        set { lock.withLock { _pages = newValue } }
    }
    var requestedCursors: [Int] { lock.withLock { _cursors } }
    var holdFirstPage: Bool {
        get { lock.withLock { _holdFirstPage } }
        set { lock.withLock { _holdFirstPage = newValue } }
    }

    func listMedia(filter: DeviceMediaFilter, query: String, cursor: Int, limit: Int, refresh: Bool) async throws -> DeviceMediaPage {
        lock.withLock { _cursors.append(cursor) }
        while cursor == 0, holdFirstPage { try await Task.sleep(nanoseconds: 10_000_000) }
        switch pages[cursor] {
        case let .page(ids, next)?:
            let items = try ids.map {
                try DeviceMediaAsset(id: $0, name: "\($0).JPG", path: "/var/mobile/Media/DCIM/\($0).JPG",
                                     kind: .photo, size: 100, created: 1_700_000_000, isDeletable: true)
            }
            return try DeviceMediaPage(items: items, total: 100, next: next)
        case .failure?, nil:
            throw RemotePhotosError.device("Connection reset")
        }
    }

    func thumbnailData(id: String) async throws -> Data { Data() }
    func previewData(id: String) async throws -> Data { Data() }
    func downloadOriginal(asset: DeviceMediaAsset, motionResource: Bool, to destination: URL, maxBytes: Int,
                          progress: (@Sendable (Int64, Int64?) -> Void)?) async throws -> Int64 { 0 }
    func deleteAsset(id: String) async throws {}
}
