import Foundation
import UIKit
import XCTest
@testable import Rctl

/// Shared test helpers for Sessions, Activity and Updates screen tests.
@MainActor
enum RelayAdminOperationsTestSupport {
    static func makeEnvironment(
        testCase: XCTestCase,
        authResult: DeviceOwnerAuthenticationResult = .authorized
    ) -> (environment: AppEnvironment, harness: RelayAdminModelHarness, auth: StubDeviceOwnerAuthentication) {
        let suite = "rctl.tests.operations.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        testCase.addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let harness = RelayAdminModelHarness()
        let auth = StubDeviceOwnerAuthentication(result: authResult)
        let environment = AppEnvironment(
            appModel: testCase.makeIsolatedControllerAppModel(),
            localDevices: LocalDevicesModel(defaults: defaults),
            appearance: RCAppearanceStore(defaults: defaults),
            relayAdmin: harness.model,
            deviceOwnerAuthentication: auth
        )
        return (environment, harness, auth)
    }

    static func host(_ controller: UIViewController, size: CGSize = CGSize(width: 390, height: 844)) {
        controller.view.frame = CGRect(origin: .zero, size: size)
        controller.view.layoutIfNeeded()
    }

    /// Hosts `controller` under a parent that gives it a horizontal size
    /// class (wide layouts need a regular one). Keep the returned parent.
    static func host(_ controller: UIViewController, size: CGSize, horizontalSizeClass: UIUserInterfaceSizeClass) -> UIViewController {
        let parent = UIViewController()
        parent.view.frame = CGRect(origin: .zero, size: size)
        parent.addChild(controller)
        parent.view.addSubview(controller.view)
        controller.didMove(toParent: parent)
        parent.setOverrideTraitCollection(UITraitCollection(horizontalSizeClass: horizontalSizeClass), forChild: controller)
        controller.view.frame = parent.view.bounds
        controller.view.layoutIfNeeded()
        return parent
    }

    static func visibleView(identifier: String, in root: UIView) -> UIView? {
        if root.accessibilityIdentifier == identifier, !hasHiddenAncestor(root) {
            return root
        }
        for child in root.subviews {
            if let found = visibleView(identifier: identifier, in: child) { return found }
        }
        return nil
    }

    static func allViews(in root: UIView) -> [UIView] {
        [root] + root.subviews.flatMap(allViews(in:))
    }

    static func hasHiddenAncestor(_ view: UIView) -> Bool {
        var current: UIView? = view
        while let candidate = current {
            if candidate.isHidden || candidate.alpha == 0 { return true }
            current = candidate.superview
        }
        return false
    }
}

/// Captures local-only expiring pasteboard writes in unit tests.
@MainActor
final class OperationsRecordingPasteboard: RCPasteboardWriting {
    private(set) var writes: [(value: String, expiration: Date)] = []

    func setExpiringLocalString(_ value: String, expirationDate: Date) {
        writes.append((value, expirationDate))
    }
}
