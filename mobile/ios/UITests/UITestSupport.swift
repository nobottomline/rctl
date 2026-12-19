import XCTest

/// Shared base class for iOS UI tests.
///
/// Tracks the launched `XCUIApplication` so every test terminates the app in
/// `tearDown`, passes `--rctl-disable-animations` so modal and ambient motion
/// do not stall UI-test quiescence under load, and provides hittability and
/// disappearance synchronization helpers.
@MainActor
class RctlUITestCase: XCTestCase {
    private(set) var launchedApp: XCUIApplication?

    override func setUp() async throws {
        continueAfterFailure = false
    }

    override func tearDown() async throws {
        if let app = launchedApp {
            if app.state != .notRunning {
                app.terminate()
            }
            launchedApp = nil
        }
    }

    /// Launches the app with animations disabled for deterministic UI tests
    /// and tracks the instance for termination in `tearDown`.
    @discardableResult
    func launchApp(_ arguments: [String]) -> XCUIApplication {
        if let previous = launchedApp, previous.state != .notRunning {
            previous.terminate()
        }
        let app = XCUIApplication()
        app.launchArguments = ["--rctl-disable-animations"] + arguments
        app.launch()
        launchedApp = app
        return app
    }

    /// Waits until `element` exists and is hittable.
    @discardableResult
    func waitForHittable(_ element: XCUIElement, timeout: TimeInterval = 5) -> Bool {
        if element.exists && element.isHittable { return true }
        let predicate = NSPredicate(format: "exists == true AND hittable == true")
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    /// Waits until `element` exists and is hittable, asserts readiness, and taps it.
    func tapWhenHittable(
        _ element: XCUIElement,
        timeout: TimeInterval = 5,
        _ message: @autoclosure () -> String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let ready = waitForHittable(element, timeout: timeout)
        let custom = message()
        XCTAssertTrue(
            ready,
            custom.isEmpty ? "Element did not become hittable within \(timeout)s: \(element)" : custom,
            file: file,
            line: line
        )
        element.tap()
    }

    /// Waits for `element` to exist, scrolls it into view if it sits below the
    /// fold of a scrollable screen, and taps it.
    func scrollAndTap(
        _ element: XCUIElement,
        in app: XCUIApplication,
        timeout: TimeInterval = 5,
        _ message: @autoclosure () -> String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let exists = element.waitForExistence(timeout: timeout)
        let custom = message()
        XCTAssertTrue(
            exists,
            custom.isEmpty ? "Element did not appear within \(timeout)s: \(element)" : custom,
            file: file,
            line: line
        )
        var attempts = 0
        while !element.isHittable && attempts < 6 {
            app.swipeUp(velocity: .slow)
            attempts += 1
        }
        if !element.isHittable {
            _ = waitForHittable(element, timeout: 2)
        }
        element.tap()
    }

    /// Waits until `element` no longer exists (`exists == false`).
    @discardableResult
    func waitForDisappearance(_ element: XCUIElement, timeout: TimeInterval = 5) -> Bool {
        if !element.exists { return true }
        let predicate = NSPredicate(format: "exists == false")
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    /// Waits until `predicate` matches `element`.
    @discardableResult
    func waitForPredicate(_ predicate: NSPredicate, on element: XCUIElement, timeout: TimeInterval = 5) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }
}
