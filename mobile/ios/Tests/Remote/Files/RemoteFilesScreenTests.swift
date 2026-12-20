import Foundation
import RctlRealtime
import UIKit
import XCTest
@testable import Rctl

@MainActor
final class RemoteFilesScreenTests: XCTestCase {
    private func makeServices(isLocal: Bool) -> RemoteDeviceServices {
        let context = RemoteFeatureContext(
            isLocal: isLocal,
            scopes: isLocal ? nil : ["screen.view"],
            deviceFeatures: ["files.streaming", "destructive.confirmation"],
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

    func testRelayUnavailableStateRendersExplanationWithoutOverflow() {
        let services = makeServices(isLocal: false)
        let model = RemoteFilesModel(services: services, service: DemoRemoteFilesService())
        let controller = RemoteFilesViewController(model: model)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()

        controller.beginAppearanceTransition(true, animated: false)
        controller.endAppearanceTransition()
        controller.view.layoutIfNeeded()

        XCTAssertEqual(model.phase, .unavailable(.deviceUpdateRequired("controller.operations_v1")))
        let emptyViews = subviews(of: RCEmptyStateView.self, in: controller.view)
        XCTAssertEqual(emptyViews.count, 1)
        XCTAssertLessThanOrEqual(emptyViews[0].frame.maxX, controller.view.bounds.width + 1)
    }

    func testFailedEmptyAndAccessibilityLayoutsStayWithinBounds() async {
        let failing = FailingFilesService()
        let services = makeServices(isLocal: true)
        let model = RemoteFilesModel(services: services, service: failing)
        let controller = RemoteFilesViewController(model: model)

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
            return self.subviews(of: RCButton.self, in: controller.view).contains { $0.accessibilityIdentifier == "files-retry" }
        }
        XCTAssertTrue(failed)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()

        // Verify retry button is visible and nothing overflows sideways at XXL text size.
        let retryButtons = subviews(of: RCButton.self, in: controller.view).filter { $0.accessibilityIdentifier == "files-retry" }
        XCTAssertEqual(retryButtons.count, 1)
        XCTAssertLessThanOrEqual(retryButtons[0].frame.maxX, controller.view.bounds.width + 1)

        // Switch service to empty folder and verify empty state renders cleanly.
        failing.mode = .empty
        model.retry()
        let loaded = await waitUntil {
            model.phase == .loaded
                && self.subviews(of: RCEmptyStateView.self, in: controller.view).count == 1
                && !self.subviews(of: RCButton.self, in: controller.view).contains { $0.accessibilityIdentifier == "files-retry" }
        }
        XCTAssertTrue(loaded)
        controller.view.layoutIfNeeded()
        XCTAssertTrue(model.visibleItems.isEmpty)
        XCTAssertEqual(subviews(of: RCEmptyStateView.self, in: controller.view).count, 1)
    }
}

private final class FailingFilesService: RemoteFilesService, @unchecked Sendable {
    enum Mode { case fail, empty }
    private let lock = NSLock()
    private var _mode: Mode = .fail
    var mode: Mode {
        get { lock.withLock { _mode } }
        set { lock.withLock { _mode = newValue } }
    }

    func listDirectory(at path: String) async throws -> DeviceDirectoryListing {
        if mode == .fail { throw RemoteFilesError.device("Connection reset") }
        return try DeviceDirectoryListing(path: path, entries: [])
    }

    func downloadFile(at path: String, to destination: URL, progress: (@Sendable (Int64, Int64?) -> Void)?) async throws -> Int64 { 0 }
    func uploadFile(from localFile: URL, to remotePath: String, progress: (@Sendable (Int64, Int64?) -> Void)?) async throws -> DeviceFileUploadResult {
        try DeviceFileUploadResult(ok: true, bytes: 0)
    }
    func deleteFile(at path: String) async throws {}
}
