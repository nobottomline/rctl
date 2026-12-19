import CoreGraphics
import XCTest
@testable import Rctl

final class RemoteTrackpadGesturesTests: XCTestCase {
    private typealias Action = RemoteTrackpadGestures.Action

    private func moves(_ actions: [Action]) -> (dx: Double, dy: Double) {
        actions.reduce((0, 0)) { total, action in
            if case let .move(dx, dy) = action { return (total.0 + dx, total.1 + dy) }
            return total
        }
    }

    func testShortTapClicksThePrimaryButton() {
        var gestures = RemoteTrackpadGestures()
        XCTAssertEqual(gestures.began(1, at: CGPoint(x: 100, y: 100), time: 0), [])
        _ = gestures.moved(1, to: CGPoint(x: 102, y: 101), time: 0.05)
        XCTAssertEqual(gestures.ended(1, at: CGPoint(x: 102, y: 101), time: 0.12),
                       [.button(.left, down: true), .button(.left, down: false)])
    }

    func testMovingFingerMovesRelativelyAndDoesNotClick() {
        var gestures = RemoteTrackpadGestures()
        _ = gestures.began(1, at: CGPoint(x: 0, y: 0), time: 0)
        let first = gestures.moved(1, to: CGPoint(x: 30, y: 0), time: 0.1)
        let motion = moves(first)
        XCTAssertGreaterThan(motion.dx, 30, "Gain scales finger travel")
        XCTAssertEqual(motion.dy, 0)
        let back = moves(gestures.moved(1, to: CGPoint(x: 0, y: 0), time: 0.2))
        XCTAssertLessThan(back.dx, 0, "Motion is relative, in both directions")
        XCTAssertEqual(gestures.ended(1, at: CGPoint(x: 0, y: 0), time: 0.22), [], "Travel beyond the slop is not a tap")
    }

    func testFastFlickTravelsFurtherThanSlowMotion() {
        var slow = RemoteTrackpadGestures()
        _ = slow.began(1, at: .zero, time: 0)
        let slowDX = moves(slow.moved(1, to: CGPoint(x: 10, y: 0), time: 0.2)).dx
        var fast = RemoteTrackpadGestures()
        _ = fast.began(1, at: .zero, time: 0)
        let fastDX = moves(fast.moved(1, to: CGPoint(x: 10, y: 0), time: 0.005)).dx
        XCTAssertGreaterThan(fastDX, slowDX)
    }

    func testTwoFingerTapIsASecondaryClick() {
        var gestures = RemoteTrackpadGestures()
        _ = gestures.began(1, at: CGPoint(x: 100, y: 100), time: 0)
        _ = gestures.began(2, at: CGPoint(x: 160, y: 100), time: 0.03)
        XCTAssertEqual(gestures.ended(1, at: CGPoint(x: 100, y: 100), time: 0.15),
                       [.button(.right, down: true), .button(.right, down: false)])
        XCTAssertEqual(gestures.ended(2, at: CGPoint(x: 160, y: 100), time: 0.16), [], "The second lift adds nothing")
        // Back to idle: the next single tap is a primary click again.
        _ = gestures.began(3, at: CGPoint(x: 10, y: 10), time: 1)
        XCTAssertEqual(gestures.ended(3, at: CGPoint(x: 10, y: 10), time: 1.1), [.button(.left, down: true), .button(.left, down: false)])
    }

    func testTwoFingerDragScrollsWithNaturalDirection() {
        var gestures = RemoteTrackpadGestures()
        _ = gestures.began(1, at: CGPoint(x: 100, y: 300), time: 0)
        _ = gestures.began(2, at: CGPoint(x: 160, y: 300), time: 0.01)
        var wheel = 0.0
        for step in 1...10 {
            let y = 300 - CGFloat(step) * 8
            for action in gestures.moved(1, to: CGPoint(x: 100, y: y), time: 0.02 * Double(step)) + gestures.moved(2, to: CGPoint(x: 160, y: y), time: 0.02 * Double(step)) {
                if case let .scroll(value) = action { wheel += value }
                if case .move = action { XCTFail("Two fingers never move the pointer") }
            }
        }
        XCTAssertGreaterThan(wheel, 0, "Fingers moving up scroll the content down (positive wheel)")
        XCTAssertEqual(gestures.ended(1, at: CGPoint(x: 100, y: 220), time: 0.3), [], "A scroll is not a click")
    }

    func testHoldThenMoveDragsWithTheButtonHeld() {
        var gestures = RemoteTrackpadGestures()
        _ = gestures.began(1, at: CGPoint(x: 50, y: 50), time: 0)
        XCTAssertEqual(gestures.tick(now: 0.2), [], "Not yet a hold")
        XCTAssertEqual(gestures.tick(now: 0.45), [.button(.left, down: true)])
        XCTAssertTrue(gestures.isDragging)
        XCTAssertEqual(gestures.tick(now: 0.6), [], "The press is sent once")
        XCTAssertGreaterThan(moves(gestures.moved(1, to: CGPoint(x: 120, y: 50), time: 0.7)).dx, 0)
        XCTAssertEqual(gestures.ended(1, at: CGPoint(x: 120, y: 50), time: 0.9), [.button(.left, down: false)])
    }

    func testMovedFingerNeverBecomesAHold() {
        var gestures = RemoteTrackpadGestures()
        _ = gestures.began(1, at: .zero, time: 0)
        _ = gestures.moved(1, to: CGPoint(x: 40, y: 0), time: 0.1)
        XCTAssertEqual(gestures.tick(now: 1), [])
    }

    func testCancelReleasesAHeldDrag() {
        var gestures = RemoteTrackpadGestures()
        _ = gestures.began(1, at: .zero, time: 0)
        _ = gestures.tick(now: 0.5)
        XCTAssertEqual(gestures.cancelAll(), [.button(.left, down: false)])
        XCTAssertEqual(gestures.cancelAll(), [], "Released once")
        XCTAssertEqual(gestures.ended(1, at: .zero, time: 0.6), [], "A cancelled touch is forgotten")
    }

    func testThreeFingersAreIgnoredUntilAllLift() {
        var gestures = RemoteTrackpadGestures()
        _ = gestures.began(1, at: CGPoint(x: 0, y: 0), time: 0)
        _ = gestures.began(2, at: CGPoint(x: 50, y: 0), time: 0.01)
        _ = gestures.began(3, at: CGPoint(x: 100, y: 0), time: 0.02)
        XCTAssertEqual(gestures.moved(1, to: CGPoint(x: 0, y: 50), time: 0.1), [])
        XCTAssertEqual(gestures.ended(1, at: .zero, time: 0.15), [])
        XCTAssertEqual(gestures.ended(2, at: .zero, time: 0.15), [])
        XCTAssertEqual(gestures.ended(3, at: .zero, time: 0.15), [])
    }
}

final class RemoteHardwareKeyboardTests: XCTestCase {
    func testOrdinaryKeysTapAndIgnoreRepeats() {
        var keyboard = RemoteHardwareKeyboard()
        XCTAssertEqual(keyboard.press(0x04), .tap(0x04))
        XCTAssertNil(keyboard.press(0x04), "A held key does not tap again")
        XCTAssertNil(keyboard.release(0x04), "Taps need no release")
        XCTAssertEqual(keyboard.press(0x04), .tap(0x04), "After release the key taps again")
    }

    func testModifiersArePressedAndReleasedExplicitly() {
        var keyboard = RemoteHardwareKeyboard()
        XCTAssertEqual(keyboard.press(0xe1), .down(0xe1))
        XCTAssertNil(keyboard.press(0xe1))
        XCTAssertEqual(keyboard.release(0xe1), .up(0xe1))
        XCTAssertNil(keyboard.release(0xe1), "Released once")
        XCTAssertNil(keyboard.release(0xe3), "Never releases a key this controller did not press")
    }

    func testReleaseAllReturnsEveryHeldModifierOnce() {
        var keyboard = RemoteHardwareKeyboard()
        _ = keyboard.press(0xe3)
        _ = keyboard.press(0xe0)
        _ = keyboard.press(0x16)
        XCTAssertEqual(keyboard.releaseAll(), [.up(0xe0), .up(0xe3)])
        XCTAssertEqual(keyboard.releaseAll(), [])
        XCTAssertEqual(keyboard.press(0x16), .tap(0x16), "Focus loss also forgets pressed keys")
    }

    func testOnlyKeyboardUsagesAreForwarded() {
        var keyboard = RemoteHardwareKeyboard()
        XCTAssertNil(keyboard.press(0), "Reserved")
        XCTAssertNil(keyboard.press(1), "Error roll-over")
        XCTAssertNil(keyboard.press(0xa5), "Outside the accepted range")
        XCTAssertNil(keyboard.press(0xe8))
        XCTAssertEqual(keyboard.press(0xa4), .tap(0xa4))
        XCTAssertEqual(RemoteHardwareKeyboard.Event.down(4).wireDown, 1)
        XCTAssertEqual(RemoteHardwareKeyboard.Event.up(4).wireDown, 0)
        XCTAssertEqual(RemoteHardwareKeyboard.Event.tap(4).wireDown, 2)
    }
}
