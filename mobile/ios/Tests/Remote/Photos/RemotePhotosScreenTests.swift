import Foundation
import RctlRealtime
import UIKit
import XCTest
@testable import Rctl

@MainActor
final class RemotePhotosScreenTests: XCTestCase {
    private func makeServices(isLocal: Bool) -> RemoteDeviceServices {
        let context = RemoteFeatureContext(
            isLocal: isLocal,
            scopes: isLocal ? nil : ["screen.view"],
            deviceFeatures: ["media.library"],
            channels: ["control": .open],
            connected: true
        )
        return RemoteDeviceServices(
            http: nil,
            realtime: RctlRealtimeSession { _ in },
            deviceName: "Studio iPad",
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

    private func subviews<T: UIView>(of type: T.Type, in view: UIView) -> [T] {
        var result: [T] = []
        for child in view.subviews {
            if let match = child as? T { result.append(match) }
            result += subviews(of: type, in: child)
        }
        return result
    }

    func testRelayUnavailableStateShowsExplanation() {
        let services = makeServices(isLocal: false)
        let model = RemotePhotosModel(services: services, service: DemoRemotePhotosService())
        let controller = RemotePhotosViewController(model: model)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()

        controller.beginAppearanceTransition(true, animated: false)
        controller.endAppearanceTransition()
        controller.view.layoutIfNeeded()

        XCTAssertEqual(model.phase, .unavailable(.deviceUpdateRequired("controller.operations_v1")))
        let emptyViews = subviews(of: RCEmptyStateView.self, in: controller.view)
        XCTAssertEqual(emptyViews.count, 1)
        XCTAssertFalse(emptyViews[0].isHidden)
    }

    func testFailedEmptyPopulatedAndAccessibilityColumns() async {
        XCTAssertEqual(RemotePhotosViewController.columnCount(forWidth: 375, isAccessibilitySize: false), 3)
        XCTAssertEqual(RemotePhotosViewController.columnCount(forWidth: 375, isAccessibilitySize: true), 2)
        XCTAssertEqual(RemotePhotosViewController.columnCount(forWidth: 1_024, isAccessibilitySize: false), 6)

        let stub = ControllablePhotosService()
        let services = makeServices(isLocal: true)
        let model = RemotePhotosModel(services: services, service: stub)
        let controller = RemotePhotosViewController(model: model)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 812))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.setOverrideTraitCollection(
            UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraLarge),
            forChild: controller
        )
        controller.beginAppearanceTransition(true, animated: false)
        controller.endAppearanceTransition()

        let failed = await waitUntil {
            guard case .failed = model.phase else { return false }
            return self.subviews(of: RCButton.self, in: controller.view).contains { $0.accessibilityIdentifier == "photos-retry" }
        }
        XCTAssertTrue(failed)
        controller.view.layoutIfNeeded()
        let retryButtons = subviews(of: RCButton.self, in: controller.view).filter { $0.accessibilityIdentifier == "photos-retry" }
        XCTAssertEqual(retryButtons.count, 1)
        XCTAssertLessThanOrEqual(retryButtons[0].frame.maxX, controller.view.bounds.width + 1)

        stub.mode = .empty
        model.retry()
        let loadedEmpty = await waitUntil {
            model.phase == .loaded
                && self.subviews(of: RCEmptyStateView.self, in: controller.view).contains { !$0.isHidden }
                && !self.subviews(of: RCButton.self, in: controller.view).contains { $0.accessibilityIdentifier == "photos-retry" }
        }
        XCTAssertTrue(loadedEmpty)
        controller.view.layoutIfNeeded()
        XCTAssertTrue(model.items.isEmpty)
    }

    func testViewerRendersCurrentAssetAndBoundsDeleteButton() async {
        let demo = DemoRemotePhotosService(itemCount: 3)
        let services = makeServices(isLocal: true)
        let model = RemotePhotosModel(services: services, service: demo)
        model.start()
        let loaded = await waitUntil { model.phase == .loaded && model.items.count == 3 }
        XCTAssertTrue(loaded)

        let viewer = RemotePhotoViewerViewController(model: model, initialIndex: 0)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = viewer
        window.makeKeyAndVisible()
        viewer.view.layoutIfNeeded()

        XCTAssertEqual(viewer.currentAsset?.id, model.items[0].id)
        let deleteButton = subviews(of: RCIconButton.self, in: viewer.view).first { $0.accessibilityIdentifier == "photo-viewer-delete" }
        XCTAssertNotNil(deleteButton)
        XCTAssertEqual(deleteButton?.isHidden, false)
    }
}

private final class ControllablePhotosService: RemotePhotosService, @unchecked Sendable {
    enum Mode { case fail, empty }
    private let lock = NSLock()
    private var _mode: Mode = .fail
    var mode: Mode {
        get { lock.withLock { _mode } }
        set { lock.withLock { _mode = newValue } }
    }

    func listMedia(filter: DeviceMediaFilter, query: String, cursor: Int, limit: Int, refresh: Bool) async throws -> DeviceMediaPage {
        if mode == .fail { throw RemotePhotosError.device("Offline") }
        return try DeviceMediaPage(items: [], total: 0, next: nil)
    }

    func thumbnailData(id: String) async throws -> Data { Data() }
    func previewData(id: String) async throws -> Data { Data() }
    func downloadOriginal(asset: DeviceMediaAsset, motionResource: Bool, to destination: URL, maxBytes: Int, progress: (@Sendable (Int64, Int64?) -> Void)?) async throws -> Int64 { 0 }
    func deleteAsset(id: String) async throws {}
}
