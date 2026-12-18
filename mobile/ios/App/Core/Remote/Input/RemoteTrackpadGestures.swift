import CoreGraphics
import Foundation

/// Turns finger touches on the stage into relative mouse actions, the way a
/// laptop trackpad behaves. Pure and timer-free: the caller passes touch
/// events and calls `tick(now:)` so a held finger can turn into a drag.
///
/// - one finger moves the cursor (relative, with mild acceleration);
/// - a short tap clicks; a tap with two fingers is a secondary click;
/// - two fingers dragging scroll vertically;
/// - press and hold, then move, drags with the primary button held;
/// - three or more fingers are ignored until every finger lifts.
struct RemoteTrackpadGestures {
    enum Action: Equatable, Sendable {
        case move(dx: Double, dy: Double)
        case scroll(Double)
        case button(RemotePointerButton, down: Bool)
    }

    struct Tuning: Equatable, Sendable {
        var tapDuration: TimeInterval = 0.25
        var twoFingerTapDuration: TimeInterval = 0.32
        /// Travel (points) that still counts as a tap.
        var tapSlop: CGFloat = 10
        var holdDelay: TimeInterval = 0.42
        var gain: Double = 1.5
        /// Finger points per wheel unit. Wheel units follow the browser's
        /// `deltaY / 100` convention, positive scrolling content down.
        var scrollPointsPerUnit: Double = 16
    }

    private enum Phase: Equatable {
        case idle
        /// One finger: `held` once the hold turned into a drag.
        case single(id: Int, start: TimeInterval, origin: CGPoint, last: CGPoint, lastTime: TimeInterval, travel: CGFloat, held: Bool)
        case double(start: TimeInterval, id0: Int, p0: CGPoint, id1: Int, p1: CGPoint, travel: CGFloat, scrolling: Bool)
        /// Waits until every finger lifted (after a two-finger gesture or with too many fingers).
        case ignoring
    }

    /// Inline small set for active touch IDs so 1- and 2-finger trackpad
    /// gestures allocate zero heap storage.
    private struct TouchIDSet {
        private var count = 0
        private var t0 = 0
        private var t1 = 0
        private var t2 = 0
        private var t3 = 0
        private var overflow: [Int] = []

        var isEmpty: Bool { count == 0 }
        var touchCount: Int { count }

        func contains(_ id: Int) -> Bool {
            if count > 0 && t0 == id { return true }
            if count > 1 && t1 == id { return true }
            if count > 2 && t2 == id { return true }
            if count > 3 && t3 == id { return true }
            return !overflow.isEmpty && overflow.contains(id)
        }

        mutating func insert(_ id: Int) -> Bool {
            if contains(id) { return false }
            switch count {
            case 0: t0 = id
            case 1: t1 = id
            case 2: t2 = id
            case 3: t3 = id
            default: overflow.append(id)
            }
            count &+= 1
            return true
        }

        mutating func remove(_ id: Int) -> Bool {
            if count == 0 { return false }
            if t0 == id {
                removeInline(at: 0)
                return true
            }
            if count > 1 && t1 == id {
                removeInline(at: 1)
                return true
            }
            if count > 2 && t2 == id {
                removeInline(at: 2)
                return true
            }
            if count > 3 && t3 == id {
                removeInline(at: 3)
                return true
            }
            if let idx = overflow.firstIndex(of: id) {
                overflow.remove(at: idx)
                count &-= 1
                return true
            }
            return false
        }

        mutating func removeAll() {
            count = 0
            if !overflow.isEmpty { overflow.removeAll(keepingCapacity: true) }
        }

        private mutating func removeInline(at index: Int) {
            let last: Int
            if !overflow.isEmpty {
                last = overflow.removeLast()
            } else {
                switch count &- 1 {
                case 0: last = t0
                case 1: last = t1
                case 2: last = t2
                default: last = t3
                }
            }
            count &-= 1
            if index < count {
                switch index {
                case 0: t0 = last
                case 1: t1 = last
                case 2: t2 = last
                default: t3 = last
                }
            }
        }
    }

    var tuning = Tuning()
    private var phase: Phase = .idle
    private var touches = TouchIDSet()

    var isDragging: Bool {
        if case let .single(_, _, _, _, _, _, held) = phase { return held }
        return false
    }

    /// True when a stationary single touch is waiting on `holdDelay` to enter a drag.
    var needsHoldTick: Bool {
        if case let .single(_, _, _, _, _, travel, held) = phase {
            return !held && travel <= tuning.tapSlop
        }
        return false
    }

    mutating func began(_ id: Int, at point: CGPoint, time: TimeInterval) -> [Action] {
        guard touches.insert(id) else { return [] }
        switch phase {
        case .idle:
            phase = .single(id: id, start: time, origin: point, last: point, lastTime: time, travel: 0, held: false)
            return []
        case let .single(first, start, _, last, _, travel, held):
            // A second finger joins: a two-finger gesture unless a drag is under way.
            guard !held else { return [] }
            if touches.touchCount == 2 {
                phase = .double(start: min(start, time), id0: first, p0: last, id1: id, p1: point, travel: travel, scrolling: false)
            } else {
                phase = .ignoring
            }
            return []
        case .double:
            phase = .ignoring
            return []
        case .ignoring:
            return []
        }
    }

    mutating func moved(_ id: Int, to point: CGPoint, time: TimeInterval) -> [Action] {
        guard touches.contains(id) else { return [] }
        switch phase {
        case let .single(current, start, origin, last, lastTime, travel, held) where current == id:
            let dx = Double(point.x - last.x)
            let dy = Double(point.y - last.y)
            let total = max(travel, hypot(point.x - origin.x, point.y - origin.y))
            phase = .single(id: id, start: start, origin: origin, last: point, lastTime: time, travel: total, held: held)
            guard dx != 0 || dy != 0 else { return [] }
            let factor = acceleration(distance: hypot(dx, dy), elapsed: time - lastTime)
            return [.move(dx: dx * factor, dy: dy * factor)]
        case let .double(start, id0, p0, id1, p1, travel, scrolling):
            let previous: CGPoint
            let nextP0: CGPoint
            let nextP1: CGPoint
            if id == id0 {
                previous = p0
                nextP0 = point
                nextP1 = p1
            } else if id == id1 {
                previous = p1
                nextP0 = p0
                nextP1 = point
            } else {
                return []
            }
            let moved = hypot(point.x - previous.x, point.y - previous.y)
            let total = travel + moved
            let isScrolling = scrolling || total > tuning.tapSlop
            phase = .double(start: start, id0: id0, p0: nextP0, id1: id1, p1: nextP1, travel: total, scrolling: isScrolling)
            guard isScrolling else { return [] }
            // The centroid moves by half of one finger's motion.
            let centroidDY = Double(point.y - previous.y) * 0.5
            guard centroidDY != 0 else { return [] }
            // Natural scrolling: fingers up move the content up, which is a
            // positive (downward) wheel delta.
            return [.scroll(-centroidDY / tuning.scrollPointsPerUnit)]
        default:
            return []
        }
    }

    mutating func ended(_ id: Int, at point: CGPoint, time: TimeInterval) -> [Action] {
        guard touches.remove(id) else { return [] }
        defer { if touches.isEmpty { phase = .idle } }
        switch phase {
        case let .single(current, start, _, _, _, travel, held) where current == id:
            if held { return [.button(.left, down: false)] }
            if time - start <= tuning.tapDuration, travel <= tuning.tapSlop {
                return [.button(.left, down: true), .button(.left, down: false)]
            }
            return []
        case let .double(start, _, _, _, _, travel, scrolling):
            let tap = !scrolling && travel <= tuning.tapSlop * 2 && time - start <= tuning.twoFingerTapDuration
            phase = .ignoring
            return tap ? [.button(.right, down: true), .button(.right, down: false)] : []
        default:
            return []
        }
    }

    /// Every touch is gone (cancelled, mode change). Releases a held drag.
    mutating func cancelAll() -> [Action] {
        let wasDragging = isDragging
        touches.removeAll()
        phase = .idle
        return wasDragging ? [.button(.left, down: false)] : []
    }

    /// Turns a finger held in place into a drag.
    mutating func tick(now: TimeInterval) -> [Action] {
        guard case let .single(id, start, origin, last, lastTime, travel, held) = phase, !held,
              travel <= tuning.tapSlop, now - start >= tuning.holdDelay else { return [] }
        phase = .single(id: id, start: start, origin: origin, last: last, lastTime: lastTime, travel: travel, held: true)
        return [.button(.left, down: true)]
    }

    /// Slow motion stays precise; a fast flick covers more distance.
    private func acceleration(distance: Double, elapsed: TimeInterval) -> Double {
        guard elapsed > 0.001 else { return tuning.gain }
        let speed = distance / elapsed
        return tuning.gain * (1 + min(max((speed - 250) / 900, 0), 1.2))
    }
}
