import Foundation
import RctlProtocol

public struct ScheduledControlMessage: Sendable {
    public let message: ControlMessage
    public let delay: TimeInterval
    public init(_ message: ControlMessage, after delay: TimeInterval) {
        self.message = message
        self.delay = delay
    }
}

/// Admission is synchronous, before hopping to the transport queue. One timer
/// drains this bounded buffer; typing never creates one timer per character.
final class RealtimeControlBuffer: @unchecked Sendable {
    struct Entry: Sendable {
        let message: ControlMessage
        let data: Data
        let deadline: TimeInterval
        let keyboard: Bool
        let generation: UInt64
        let keyboardGeneration: UInt64
    }
    static let maximumDelay: TimeInterval = 11
    static let maximumCount = 1024
    static let maximumBytes = 64 * 1024
    private let lock = NSLock()
    private var entries = ControlEntryDeque()
    private var bytes = 0
    private var generation: UInt64 = 0
    private var keyboardGeneration: UInt64 = 0
    private var open = false
    private var scheduledDrain: UInt64?

    var currentGeneration: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return generation
    }

    func scheduleDrain() -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        guard scheduledDrain == nil else { return nil }
        scheduledDrain = generation
        return generation
    }

    func beginDrain(_ revision: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard generation == revision, scheduledDrain == revision else { return false }
        scheduledDrain = nil
        return true
    }

    func reset(open: Bool? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if let open { self.open = open }
        generation &+= 1
        scheduledDrain = nil
        entries.removeAll(keepingCapacity: self.open)
        bytes = 0
    }

    func cancelKeyboard() {
        lock.lock()
        defer { lock.unlock() }
        keyboardGeneration &+= 1
        let removedBytes = entries.removeAll { $0.keyboard }
        bytes -= removedBytes
    }

    func append(_ message: ControlMessage, delay: TimeInterval, keyboard: Bool,
                expectedGeneration: UInt64? = nil,
                now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard delay.isFinite, (0...Self.maximumDelay).contains(delay),
              let data = try? WireJSON.encode(message),
              data.count <= Self.maximumBytes else { return false }
        let deadline = now + delay
        lock.lock()
        defer { lock.unlock() }
        if let expectedGeneration, generation != expectedGeneration { return false }
        guard open, entries.count < Self.maximumCount,
              data.count <= Self.maximumBytes - bytes else { return false }
        let entry = Entry(message: message, data: data, deadline: deadline,
                          keyboard: keyboard, generation: generation,
                          keyboardGeneration: keyboardGeneration)
        entries.insertSorted(entry)
        bytes += data.count
        return true
    }

    func append(_ messages: [ScheduledControlMessage], keyboard: Bool,
                now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard !messages.isEmpty, messages.count <= Self.maximumCount else { return false }
        if messages.count == 1 {
            let first = messages[0]
            return append(first.message, delay: first.delay, keyboard: keyboard, now: now)
        }
        var encoded: [(ScheduledControlMessage, Data)] = []
        encoded.reserveCapacity(messages.count)
        var total = 0
        for value in messages {
            guard value.delay.isFinite, (0...Self.maximumDelay).contains(value.delay),
                  let data = try? WireJSON.encode(value.message),
                  data.count <= Self.maximumBytes - total else { return false }
            encoded.append((value, data))
            total += data.count
        }
        lock.lock()
        defer { lock.unlock() }
        guard open, messages.count <= Self.maximumCount - entries.count,
              total <= Self.maximumBytes - bytes else { return false }
        entries.ensureCapacity(entries.count + encoded.count)
        for (value, data) in encoded {
            let entry = Entry(message: value.message, data: data, deadline: now + value.delay,
                              keyboard: keyboard, generation: generation, keyboardGeneration: keyboardGeneration)
            entries.insertSorted(entry)
        }
        bytes += total
        return true
    }

    func takeDue(now: TimeInterval, revision: UInt64? = nil) -> [Entry] {
        lock.lock()
        defer { lock.unlock() }
        if let revision, revision != generation { return [] }
        guard let firstDeadline = entries.firstDeadline, firstDeadline <= now else { return [] }
        let (due, removedBytes) = entries.popDue(now: now)
        bytes -= removedBytes
        return due
    }

    func isCurrent(_ entry: Entry) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return open && entry.generation == generation &&
            (!entry.keyboard || entry.keyboardGeneration == keyboardGeneration)
    }

    func isCurrent(_ revision: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return open && generation == revision
    }

    var nextDeadline: TimeInterval? {
        lock.lock()
        defer { lock.unlock() }
        return entries.firstDeadline
    }
}

/// Power-of-two circular deque supporting O(1) append/prepend, O(1) front pop,
/// and O(log N) binary-search upper-bound insertion preserving FIFO order for
/// equal deadlines.
private struct ControlEntryDeque {
    private var storage: [RealtimeControlBuffer.Entry?] = []
    private var head = 0
    private(set) var count = 0

    @inline(__always)
    var firstDeadline: TimeInterval? {
        count > 0 ? storage[head]?.deadline : nil
    }

    @inline(__always)
    private var mask: Int { storage.count &- 1 }

    @inline(__always)
    private func physicalIndex(_ logical: Int) -> Int {
        (head &+ logical) & mask
    }

    mutating func ensureCapacity(_ needed: Int) {
        guard needed > storage.count else { return }
        var newCap = max(16, storage.count)
        while newCap < needed { newCap <<= 1 }
        var next = [RealtimeControlBuffer.Entry?](repeating: nil, count: newCap)
        if count > 0 {
            let oldMask = mask
            for i in 0..<count {
                next[i] = storage[(head &+ i) & oldMask]
            }
        }
        storage = next
        head = 0
    }

    /// Inserts `entry` after all existing entries with `deadline <= entry.deadline`.
    mutating func insertSorted(_ entry: RealtimeControlBuffer.Entry) {
        ensureCapacity(count &+ 1)
        let m = mask
        if count == 0 {
            storage[head] = entry
            count = 1
            return
        }
        // Fast path 1 (99%+): monotonic tail append -> O(1)
        let lastIdx = (head &+ count &- 1) & m
        if entry.deadline >= storage[lastIdx]!.deadline {
            storage[(head &+ count) & m] = entry
            count &+= 1
            return
        }
        // Fast path 2: immediate touch ahead of future keyboard schedule -> O(1) prepend
        if entry.deadline < storage[head]!.deadline {
            head = (head &- 1) & m
            storage[head] = entry
            count &+= 1
            return
        }
        // General case: binary search upper-bound preserving equal-deadline FIFO order
        var low = 1
        var high = count
        while low < high {
            let mid = (low &+ high) >> 1
            if storage[(head &+ mid) & m]!.deadline <= entry.deadline {
                low = mid &+ 1
            } else {
                high = mid
            }
        }
        let insertAt = low
        // Shift whichever side of the ring is shorter
        if insertAt <= (count >> 1) {
            let newHead = (head &- 1) & m
            for i in 0..<insertAt {
                storage[(newHead &+ i) & m] = storage[(head &+ i) & m]
            }
            head = newHead
            storage[(head &+ insertAt) & m] = entry
        } else {
            var i = count
            while i > insertAt {
                storage[(head &+ i) & m] = storage[(head &+ i &- 1) & m]
                i &-= 1
            }
            storage[(head &+ insertAt) & m] = entry
        }
        count &+= 1
    }

    mutating func popDue(now: TimeInterval) -> ([RealtimeControlBuffer.Entry], Int) {
        let m = mask
        var dueCount = 0
        while dueCount < count, storage[(head &+ dueCount) & m]!.deadline <= now {
            dueCount &+= 1
        }
        guard dueCount > 0 else { return ([], 0) }
        var result: [RealtimeControlBuffer.Entry] = []
        result.reserveCapacity(dueCount)
        var removedBytes = 0
        for _ in 0..<dueCount {
            let entry = storage[head]!
            storage[head] = nil
            head = (head &+ 1) & m
            removedBytes &+= entry.data.count
            result.append(entry)
        }
        count &-= dueCount
        if count == 0 { head = 0 }
        return (result, removedBytes)
    }

    mutating func removeAll(where shouldRemove: (RealtimeControlBuffer.Entry) -> Bool) -> Int {
        guard count > 0 else { return 0 }
        let m = mask
        var writeOffset = 0
        var removedBytes = 0
        for readOffset in 0..<count {
            let readIdx = (head &+ readOffset) & m
            let entry = storage[readIdx]!
            if shouldRemove(entry) {
                removedBytes &+= entry.data.count
                storage[readIdx] = nil
            } else {
                if writeOffset != readOffset {
                    storage[(head &+ writeOffset) & m] = entry
                    storage[readIdx] = nil
                }
                writeOffset &+= 1
            }
        }
        count = writeOffset
        if count == 0 { head = 0 }
        return removedBytes
    }

    mutating func removeAll(keepingCapacity: Bool) {
        if keepingCapacity {
            if count > 0 {
                let m = mask
                for i in 0..<count {
                    storage[(head &+ i) & m] = nil
                }
            }
        } else {
            storage.removeAll(keepingCapacity: false)
        }
        head = 0
        count = 0
    }
}

struct PressedControlState {
    private struct Key: Hashable { let page: Int; let usage: Int }
    // Inline O(1) storage for standard validated fingers 0...10 (zero Dictionary hashing).
    private var f0: ControlMessage?
    private var f1: ControlMessage?
    private var f2: ControlMessage?
    private var f3: ControlMessage?
    private var f4: ControlMessage?
    private var f5: ControlMessage?
    private var f6: ControlMessage?
    private var f7: ControlMessage?
    private var f8: ControlMessage?
    private var f9: ControlMessage?
    private var f10: ControlMessage?
    private var activeTouchMask: UInt16 = 0
    private var overflowTouches: [Int: ControlMessage]?
    private var keys: Set<Key> = []

    @inline(__always)
    private mutating func setInlineTouch(_ finger: Int, _ value: ControlMessage?) {
        let bit: UInt16 = 1 << UInt16(finger)
        if value != nil { activeTouchMask |= bit } else { activeTouchMask &= ~bit }
        switch finger {
        case 0: f0 = value
        case 1: f1 = value
        case 2: f2 = value
        case 3: f3 = value
        case 4: f4 = value
        case 5: f5 = value
        case 6: f6 = value
        case 7: f7 = value
        case 8: f8 = value
        case 9: f9 = value
        case 10: f10 = value
        default: break
        }
    }

    @inline(__always)
    private mutating func takeInlineTouch(_ finger: Int) -> ControlMessage? {
        switch finger {
        case 0: defer { f0 = nil }; return f0
        case 1: defer { f1 = nil }; return f1
        case 2: defer { f2 = nil }; return f2
        case 3: defer { f3 = nil }; return f3
        case 4: defer { f4 = nil }; return f4
        case 5: defer { f5 = nil }; return f5
        case 6: defer { f6 = nil }; return f6
        case 7: defer { f7 = nil }; return f7
        case 8: defer { f8 = nil }; return f8
        case 9: defer { f9 = nil }; return f9
        case 10: defer { f10 = nil }; return f10
        default: return nil
        }
    }

    mutating func sent(_ message: ControlMessage) {
        switch message {
        case let .touch(phase, finger, x, y):
            let release: ControlMessage? = phase == 2 ? nil : .touch(phase: 2, finger: finger, x: x, y: y)
            if finger >= 0 && finger <= 10 {
                setInlineTouch(finger, release)
            } else if let release {
                if overflowTouches == nil { overflowTouches = [finger: release] }
                else { overflowTouches![finger] = release }
            } else {
                overflowTouches?.removeValue(forKey: finger)
            }
        case let .key(page, usage, down):
            // Pages 0xF0 (toggles), 0xF1 (brightness) and 0xF2 (volume) are
            // stateless SpringBoard commands, not releasable held keys.
            guard page != 0xF0, page != 0xF1, page != 0xF2 else { break }
            let key = Key(page: page, usage: usage)
            if down { keys.insert(key) } else { keys.remove(key) }
        case .keyTap: break
        }
    }

    mutating func releases(keyboardOnly: Bool = false) -> [ControlMessage] {
        let hasTouches = !keyboardOnly && (activeTouchMask != 0 || !(overflowTouches?.isEmpty ?? true))
        let hasKeys = !keys.isEmpty
        guard hasTouches || hasKeys else { return [] }

        var output: [ControlMessage] = []
        output.reserveCapacity((hasTouches ? activeTouchMask.nonzeroBitCount : 0) + (hasKeys ? keys.count : 0))

        if hasTouches {
            if let overflow = overflowTouches, !overflow.isEmpty {
                var all = overflow
                var mask = activeTouchMask
                while mask != 0 {
                    let finger = mask.trailingZeroBitCount
                    mask &= mask &- 1
                    if let msg = takeInlineTouch(finger) { all[finger] = msg }
                }
                activeTouchMask = 0
                overflowTouches = nil
                output.append(contentsOf: all.sorted { $0.key < $1.key }.map(\.value))
            } else {
                var mask = activeTouchMask
                activeTouchMask = 0
                while mask != 0 {
                    let finger = mask.trailingZeroBitCount
                    mask &= mask &- 1
                    if let msg = takeInlineTouch(finger) {
                        output.append(msg)
                    }
                }
            }
        }
        if hasKeys {
            let releasedKeys = keyboardOnly ? keys.filter { $0.page == HIDKeyboard.page } : Array(keys)
            if !releasedKeys.isEmpty {
                let sortedKeys = releasedKeys.sorted { ($0.page, $0.usage) < ($1.page, $1.usage) }
                for key in sortedKeys {
                    output.append(.key(page: key.page, usage: key.usage, down: false))
                }
                if keyboardOnly {
                    keys.subtract(releasedKeys)
                } else {
                    keys.removeAll(keepingCapacity: true)
                }
            }
        }
        return output
    }
}
