import UIKit
import XCTest
@testable import Rctl

/// A cancelled touch is not a lift: it never ends a finger (which could read
/// as a tap and click), and held mouse buttons are released.
@MainActor
final class RemoteTrackpadOverlayTests: XCTestCase {
    private final class Recorder: RemoteTrackpadInput {
        var log: [String] = []
        func trackpadTouchBegan(_ id: Int, at point: CGPoint, time: TimeInterval) { log.append("began \(id)") }
        func trackpadTouchMoved(_ id: Int, to point: CGPoint, time: TimeInterval) { log.append("moved \(id)") }
        func trackpadTouchEnded(_ id: Int, at point: CGPoint, time: TimeInterval) { log.append("ended \(id)") }
        func trackpadTouchesCancelled() { log.append("cancelled") }
        func indirectMove(dx: Double, dy: Double) { log.append("move") }
        func indirectButton(_ button: RemotePointerButton, down: Bool) { log.append("\(button) \(down ? "down" : "up")") }
        func indirectScroll(dy: Double) { log.append("scroll") }
    }

    private let keys = (0..<3).map { _ in NSObject() }

    private func sample(_ index: Int, indirect: Bool = false) -> RemoteTrackpadOverlayView.TouchSample {
        .init(key: ObjectIdentifier(keys[index]), point: CGPoint(x: 100, y: 100), time: 1, isIndirect: indirect)
    }

    func testCancelledFingerNeverEndsAsATap() {
        let overlay = RemoteTrackpadOverlayView(frame: CGRect(x: 0, y: 0, width: 300, height: 300))
        let recorder = Recorder()
        overlay.controller = recorder

        overlay.began([sample(0)], buttons: [.left])
        XCTAssertTrue(overlay.isRingVisibleForTesting)
        overlay.cancelled([sample(0)])
        XCTAssertEqual(recorder.log, ["began 0", "cancelled"])
        XCTAssertFalse(recorder.log.contains { $0.hasPrefix("ended") }, "a cancel must not report a lift")
        XCTAssertFalse(overlay.isRingVisibleForTesting)
    }

    func testCancellingOneFingerAbandonsTheWholeGesture() {
        let overlay = RemoteTrackpadOverlayView(frame: CGRect(x: 0, y: 0, width: 300, height: 300))
        let recorder = Recorder()
        overlay.controller = recorder

        overlay.began([sample(0), sample(1)], buttons: [.left])
        overlay.cancelled([sample(0)])
        // The finger still down is forgotten: it cannot finish a two-finger tap.
        overlay.moved([sample(1)])
        overlay.ended([sample(1)])
        XCTAssertEqual(recorder.log, ["began 0", "began 1", "cancelled"])
    }

    func testCancelledMouseTouchReleasesItsButtons() {
        let overlay = RemoteTrackpadOverlayView(frame: CGRect(x: 0, y: 0, width: 300, height: 300))
        let recorder = Recorder()
        overlay.controller = recorder

        overlay.began([sample(2, indirect: true)], buttons: [.left, .right])
        overlay.cancelled([sample(2, indirect: true)])
        XCTAssertEqual(recorder.log, ["left down", "right down", "left up", "right up"])
        overlay.cancelled([sample(2, indirect: true)])
        XCTAssertEqual(recorder.log.count, 4, "released once")
    }
}
