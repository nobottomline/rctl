import Foundation

/// One recorded input: a touch in normalized device coordinates or a
/// keyboard-page key (`down` 1 press, 0 release, 2 tap), as sent on the
/// control channel.
enum RemoteMacroInput: Equatable, Sendable {
    case touch(phase: Int, finger: Int, x: Double, y: Double)
    case key(usage: Int, down: Int)

    var isValid: Bool {
        switch self {
        case let .touch(phase, finger, x, y):
            (0...2).contains(phase) && (0...10).contains(finger) && x.isFinite && y.isFinite &&
                (0...1).contains(x) && (0...1).contains(y)
        case let .key(usage, down):
            (0...0xffff).contains(usage) && (0...2).contains(down)
        }
    }

    /// Identity of something that can stay pressed (a finger or a key).
    fileprivate var holdKey: Int {
        switch self {
        case let .touch(_, finger, _, _): finger
        case let .key(usage, _): 0x10000 + usage
        }
    }

    fileprivate var releases: Bool {
        switch self {
        case let .touch(phase, _, _, _): phase == 2
        case let .key(_, down): down == 0 || down == 2
        }
    }

    fileprivate var release: RemoteMacroInput {
        switch self {
        case let .touch(_, finger, x, y): .touch(phase: 2, finger: finger, x: x, y: y)
        case let .key(usage, _): .key(usage: usage, down: 0)
        }
    }
}

struct RemoteMacroEvent: Equatable, Sendable {
    /// Seconds since the recording started.
    let time: TimeInterval
    let input: RemoteMacroInput
}

/// A recorded macro. Kept small on purpose: touches, keys and timing only.
struct RemoteMacro: Equatable, Sendable, Identifiable {
    static let maximumEvents = 4_000
    static let maximumDuration: TimeInterval = 300
    static let maximumNameLength = 40

    let id: UUID
    var name: String
    let events: [RemoteMacroEvent]

    var duration: TimeInterval { events.last?.time ?? 0 }

    init(id: UUID = UUID(), name: String, events: [RemoteMacroEvent]) {
        self.id = id
        self.name = String(name.prefix(Self.maximumNameLength))
        self.events = events
    }

    /// Times are non-decreasing, inputs valid and within the bounds.
    var isValid: Bool {
        guard !events.isEmpty, events.count <= Self.maximumEvents else { return false }
        var last: TimeInterval = 0
        for event in events {
            guard event.time.isFinite, event.time >= last, event.time <= Self.maximumDuration, event.input.isValid else { return false }
            last = event.time
        }
        return true
    }
}

/// Captures input as it is sent from the stage. Pause freezes the timeline so
/// the gap does not appear in playback. Recording stops by itself at the
/// event or duration bound.
struct RemoteMacroRecorder: Equatable, Sendable {
    enum Outcome: Equatable, Sendable {
        case recorded
        case ignored
        /// A bound was reached; the recording should stop.
        case full
    }

    private(set) var events: [RemoteMacroEvent] = []
    private(set) var isRecording = false
    private(set) var isPaused = false
    private var origin: TimeInterval = 0
    private var pausedAt: TimeInterval = 0

    mutating func start(now: TimeInterval) {
        events.removeAll(keepingCapacity: true)
        isRecording = true
        isPaused = false
        origin = now
    }

    mutating func pause(now: TimeInterval) {
        guard isRecording, !isPaused else { return }
        isPaused = true
        pausedAt = now
    }

    mutating func resume(now: TimeInterval) {
        guard isRecording, isPaused else { return }
        origin += max(0, now - pausedAt)
        isPaused = false
    }

    func elapsed(now: TimeInterval) -> TimeInterval {
        guard isRecording else { return events.last?.time ?? 0 }
        return max(0, (isPaused ? pausedAt : now) - origin)
    }

    mutating func record(_ input: RemoteMacroInput, now: TimeInterval) -> Outcome {
        guard isRecording, !isPaused, input.isValid else { return .ignored }
        let time = max(events.last?.time ?? 0, now - origin)
        guard events.count < RemoteMacro.maximumEvents, time <= RemoteMacro.maximumDuration else { return .full }
        events.append(RemoteMacroEvent(time: time, input: input))
        return events.count >= RemoteMacro.maximumEvents ? .full : .recorded
    }

    /// Ends the recording. Inputs still held at the end get a release at the
    /// final time, so a macro never leaves a finger or modifier down.
    mutating func stop() -> [RemoteMacroEvent] {
        isRecording = false
        isPaused = false
        var held: [Int: RemoteMacroInput] = [:]
        var order: [Int] = []
        for event in events {
            let key = event.input.holdKey
            if event.input.releases {
                held.removeValue(forKey: key)
            } else {
                if held[key] == nil { order.append(key) }
                held[key] = event.input
            }
        }
        let end = events.last?.time ?? 0
        var result = events
        for key in order { if let input = held[key] { result.append(RemoteMacroEvent(time: end, input: input.release)) } }
        events.removeAll()
        return result
    }
}

/// Playback timeline, a port of the browser client's `MacroPlayback`: the
/// original timing, pause only at a neutral input boundary (never leaving a
/// synthetic finger or modifier held for an unbounded time), stop releases
/// everything at once. Optional looping restarts after a short gap. Pure: the
/// caller asks what is due with `advance(now:)` and when to wake next.
struct RemoteMacroTimeline: Equatable, Sendable {
    enum State: Equatable, Sendable {
        case playing
        /// Pause requested; continues until nothing is held.
        case pausing
        case paused
        case finished
    }

    static let loopGap: TimeInterval = 0.4
    static let maximumLoops = 500
    /// While pausing, check again at least this often.
    static let pausingPoll: TimeInterval = 0.025

    let events: [RemoteMacroEvent]
    let loops: Bool
    private(set) var state: State = .playing
    private(set) var completedLoops = 0
    private var index = 0
    private var origin: TimeInterval
    private var pausedAt: TimeInterval = 0
    private var held: [Int: RemoteMacroInput] = [:]
    private var heldOrder: [Int] = []

    init(events: [RemoteMacroEvent], loops: Bool = false, now: TimeInterval) {
        self.events = events
        self.loops = loops
        origin = now
        if events.isEmpty { state = .finished }
    }

    var duration: TimeInterval { events.last?.time ?? 0 }
    var isHolding: Bool { !held.isEmpty }

    /// Position within the current pass, 0…1.
    func progress(now: TimeInterval) -> Double {
        guard duration > 0 else { return state == .finished ? 1 : 0 }
        if state == .finished { return 1 }
        let at = state == .paused ? pausedAt : now
        return min(max((at - origin) / duration, 0), 1)
    }

    /// When `advance` next has work, or nil when finished or paused.
    func nextDeadline(now: TimeInterval) -> TimeInterval? {
        switch state {
        case .finished, .paused: return nil
        case .pausing: return min(now + Self.pausingPoll, index < events.count ? origin + events[index].time : now)
        case .playing: return index < events.count ? origin + events[index].time : now
        }
    }

    mutating func pause(now: TimeInterval) {
        guard state == .playing else { return }
        state = held.isEmpty ? .paused : .pausing
        if state == .paused { pausedAt = now }
    }

    mutating func resume(now: TimeInterval) {
        switch state {
        case .paused:
            origin += max(0, now - pausedAt)
            state = .playing
        case .pausing:
            state = .playing
        default:
            break
        }
    }

    /// Inputs due at `now`, in order. At the end of a pass, anything still
    /// held is released, then playback loops or finishes.
    mutating func advance(now: TimeInterval) -> [RemoteMacroInput] {
        guard state == .playing || state == .pausing else { return [] }
        var due: [RemoteMacroInput] = []
        while index < events.count {
            if state == .pausing, held.isEmpty {
                state = .paused
                pausedAt = now
                return due
            }
            let event = events[index]
            guard origin + event.time <= now else { break }
            index += 1
            track(event.input)
            due.append(event.input)
        }
        if state == .pausing, held.isEmpty, index < events.count {
            state = .paused
            pausedAt = now
            return due
        }
        guard index >= events.count else { return due }
        due += releaseHeld()
        completedLoops += 1
        if loops, completedLoops < Self.maximumLoops, state == .playing {
            index = 0
            origin = now + Self.loopGap
        } else {
            state = .finished
        }
        return due
    }

    /// Stops playback and returns releases for everything still held.
    mutating func stop() -> [RemoteMacroInput] {
        state = .finished
        index = events.count
        return releaseHeld()
    }

    private mutating func track(_ input: RemoteMacroInput) {
        let key = input.holdKey
        if input.releases {
            if held.removeValue(forKey: key) != nil { heldOrder.removeAll { $0 == key } }
        } else {
            if held[key] == nil { heldOrder.append(key) }
            held[key] = input
        }
    }

    private mutating func releaseHeld() -> [RemoteMacroInput] {
        let released = heldOrder.compactMap { held[$0]?.release }
        held.removeAll()
        heldOrder.removeAll()
        return released
    }
}

// MARK: - Storage

/// A few named macros persisted in `UserDefaults`: touches, keys and timing
/// only, compact, bounded in count and size. Corrupt or oversized data is
/// dropped, never trusted.
struct RemoteMacroStore {
    static let maximumSaved = 8
    static let maximumBytes = 192 * 1024
    static let defaultsKey = "rctl.remote.macros.v1"

    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func load() -> [RemoteMacro] {
        guard let data = defaults.data(forKey: Self.defaultsKey), data.count <= Self.maximumBytes,
              let stored = try? JSONDecoder().decode([StoredMacro].self, from: data) else { return [] }
        return stored.prefix(Self.maximumSaved).compactMap { $0.macro }.filter(\.isValid)
    }

    enum SaveError: Error, Equatable { case tooMany, tooLarge, invalid }

    /// Adds or replaces (by id) one macro.
    func save(_ macro: RemoteMacro, into current: [RemoteMacro]) throws -> [RemoteMacro] {
        guard macro.isValid else { throw SaveError.invalid }
        var next = current
        if let index = next.firstIndex(where: { $0.id == macro.id }) {
            next[index] = macro
        } else {
            guard next.count < Self.maximumSaved else { throw SaveError.tooMany }
            next.append(macro)
        }
        try write(next)
        return next
    }

    func delete(_ id: UUID, from current: [RemoteMacro]) -> [RemoteMacro] {
        let next = current.filter { $0.id != id }
        try? write(next)
        return next
    }

    private func write(_ macros: [RemoteMacro]) throws {
        let data = try JSONEncoder().encode(macros.map(StoredMacro.init))
        guard data.count <= Self.maximumBytes else { throw SaveError.tooLarge }
        defaults.set(data, forKey: Self.defaultsKey)
    }

    /// Wire form: events as compact arrays, `[t, 0, phase, finger, x, y]` for
    /// touches and `[t, 1, usage, down]` for keys, with times in milliseconds.
    private struct StoredMacro: Codable {
        let id: UUID
        let name: String
        let events: [[Double]]

        init(_ macro: RemoteMacro) {
            id = macro.id
            name = macro.name
            events = macro.events.map { event in
                let t = (event.time * 1000).rounded()
                switch event.input {
                case let .touch(phase, finger, x, y):
                    return [t, 0, Double(phase), Double(finger), (x * 10_000).rounded() / 10_000, (y * 10_000).rounded() / 10_000]
                case let .key(usage, down):
                    return [t, 1, Double(usage), Double(down)]
                }
            }
        }

        var macro: RemoteMacro? {
            guard events.count <= RemoteMacro.maximumEvents else { return nil }
            var result: [RemoteMacroEvent] = []
            result.reserveCapacity(events.count)
            for raw in events {
                guard raw.count >= 2, raw.allSatisfy(\.isFinite) else { return nil }
                let time = raw[0] / 1000
                func integer(_ value: Double) -> Int? {
                    value == value.rounded() && abs(value) <= 0xffff ? Int(value) : nil
                }
                switch raw[1] {
                case 0:
                    guard raw.count == 6, let phase = integer(raw[2]), let finger = integer(raw[3]) else { return nil }
                    result.append(RemoteMacroEvent(time: time, input: .touch(phase: phase, finger: finger, x: raw[4], y: raw[5])))
                case 1:
                    guard raw.count == 4, let usage = integer(raw[2]), let down = integer(raw[3]) else { return nil }
                    result.append(RemoteMacroEvent(time: time, input: .key(usage: usage, down: down)))
                default:
                    return nil
                }
            }
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return RemoteMacro(id: id, name: trimmed.isEmpty ? "Macro" : trimmed, events: result)
        }
    }
}
