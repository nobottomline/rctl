import Foundation

/// The two pointer lanes of the current peer.
@MainActor
protocol RemotePointerTransport: AnyObject {
    var reliableOpen: Bool { get }
    var motionOpen: Bool { get }
    /// False when the channel is closed or already holds too much data.
    func sendReliable(_ data: Data) -> Bool
    func sendMotion(_ data: Data) -> Bool
}

struct RemotePointerStatus: Equatable, Sendable {
    enum Mode: Equatable, Sendable { case idle, connecting, active, error }
    var mode: Mode = .idle
    /// Device or transport error code (see `RemotePointerReply.message(for:)`).
    var error: String?
    /// Both pointer lanes are open on the current peer.
    var available = false

    var message: String? { error.map(RemotePointerReply.message(for:)) }
}

/// Virtual mouse over the `pointer` (reliable lease and buttons) and
/// `pointer-motion` (lossy relative deltas) channels. A port of the browser
/// client's `GamePointer` (web/src/lib/gamePointer.ts) with the same bounds:
///
/// - ownership is a fresh random 128-bit token per acquisition;
/// - button transitions keep their order in a 16-entry queue with at most two
///   reliable states in flight; overflow stops the session instead of losing
///   a release;
/// - movement between transitions is summed and sent at most every tick on
///   the motion lane, never acknowledged or replayed; deltas older than
///   150 ms are dropped;
/// - a keepalive state renews the 1500 ms device lease after 300 ms idle;
/// - reliable requests time out after 1400 ms and stop the session.
///
/// Time is passed in by the caller and `tick(now:)` drives the clock, so every
/// rule is testable without timers. Replies are delivered with `receive(_:now:)`.
@MainActor
final class RemotePointerClient {
    static let tickInterval: TimeInterval = 0.016
    static let requestTimeout: TimeInterval = 1.4
    static let keepaliveInterval: TimeInterval = 0.3
    static let staleMotion: TimeInterval = 0.15
    static let maximumQueuedStates = 16
    static let maximumInFlightStates = 2
    static let maximumPendingRequests = 4

    private(set) var status = RemotePointerStatus()
    var onStatusChange: ((RemotePointerStatus) -> Void)?

    var isActive: Bool { status.mode == .active }
    /// The caller runs `tick(now:)` at `tickInterval` while this is true.
    var needsTicks: Bool { status.mode == .active || status.mode == .connecting }
    /// True when motion deltas or reliable state transitions are waiting to flush.
    var hasPendingMotionOrQueue: Bool { dx != 0 || dy != 0 || wheel != 0 || !queue.isEmpty }
    /// Buttons currently held on the device side of this session.
    private(set) var buttons = 0

    private weak var transport: (any RemotePointerTransport)?
    private let makeOwner: () -> String

    private enum Purpose: Equatable {
        case acquire
        case state(sequence: UInt32)
    }

    private struct Pending {
        let purpose: Purpose
        let deadline: TimeInterval
        let generation: UInt64
    }

    private struct QueuedState {
        var dx: Double
        var dy: Double
        var wheel: Double
        let buttons: Int
        let time: TimeInterval
    }

    private var owner = ""
    private var generation: UInt64 = 0
    private var nextID: UInt32 = 0
    private var sequence: UInt32 = 0
    private var motionSequence: UInt32 = 0
    private var requests: [UInt32: Pending] = [:]
    private var queue: [QueuedState] = []
    private var inFlight = 0
    private var lastSent: TimeInterval = 0
    private var dx = 0.0
    private var dy = 0.0
    private var wheel = 0.0
    private var motionAt: TimeInterval?

    init(transport: any RemotePointerTransport, makeOwner: @escaping () -> String = RemotePointerClient.randomOwner) {
        self.transport = transport
        self.makeOwner = makeOwner
        status.available = transport.reliableOpen && transport.motionOpen
    }

    /// 32 lowercase hex characters from the system CSPRNG.
    nonisolated static func randomOwner() -> String {
        let hex: [UInt8] = [0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x61, 0x62, 0x63, 0x64, 0x65, 0x66]
        var generator = SystemRandomNumberGenerator()
        var bytes: [UInt8] = []
        bytes.reserveCapacity(32)
        for _ in 0..<2 {
            var word = generator.next()
            for _ in 0..<8 {
                let b = Int(word & 0xFF)
                bytes.append(hex[b >> 4])
                bytes.append(hex[b & 0x0F])
                word >>= 8
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    // MARK: Lifecycle

    func start(now: TimeInterval) {
        guard status.mode != .active, status.mode != .connecting else { return }
        generation &+= 1
        sequence = 0
        motionSequence = 0
        guard let transport, transport.reliableOpen, transport.motionOpen else {
            // Both lanes must exist before anything is acquired.
            stop(error: "unavailable", now: now)
            return
        }
        owner = makeOwner()
        update(.connecting)
        if !request(.acquire(owner: owner), purpose: .acquire, now: now) {
            stop(error: "too_slow", now: now)
        }
    }

    /// Ends the session and asks the device to release the virtual mouse.
    /// Safe to call repeatedly; only an owned session sends a release.
    func stop(error: String? = nil, now: TimeInterval) {
        let previousOwner = owner
        owner = ""
        generation &+= 1
        queue.removeAll()
        requests.removeAll()
        dx = 0; dy = 0; wheel = 0
        motionAt = nil
        buttons = 0
        inFlight = 0
        update(error == nil ? .idle : .error, error: error)
        if !previousOwner.isEmpty, let transport, transport.reliableOpen {
            // Best effort and unacknowledged: the device lease also expires.
            nextID = nextID == UInt32.max ? 1 : nextID + 1
            _ = transport.sendReliable(RemotePointerRequest.release(owner: previousOwner).encoded(id: nextID))
        }
    }

    /// Channel open/close. A lane closing under an active session ends it.
    func refreshAvailability(now: TimeInterval) {
        let available = (transport?.reliableOpen ?? false) && (transport?.motionOpen ?? false)
        if !available, needsTicks {
            status.available = false
            stop(error: "connection_lost", now: now)
            return
        }
        guard available != status.available else { return }
        status.available = available
        if available, status.mode == .error, status.error == "connection_lost" || status.error == "unavailable" {
            status.mode = .idle
            status.error = nil
        }
        onStatusChange?(status)
    }

    // MARK: Input

    func move(dx: Double, dy: Double, wheel: Double = 0, now: TimeInterval) {
        guard isActive, dx.isFinite, dy.isFinite, wheel.isFinite else { return }
        if motionAt == nil { motionAt = now }
        self.dx += dx
        self.dy += dy
        self.wheel += wheel
        if abs(self.dx) > RemotePointerRequest.maximumDelta || abs(self.dy) > RemotePointerRequest.maximumDelta ||
            abs(self.wheel) > RemotePointerRequest.maximumWheel {
            stop(error: "buffer", now: now)
        }
    }

    func button(_ button: RemotePointerButton, down: Bool, now: TimeInterval) {
        guard isActive else { return }
        let next = down ? buttons | button.rawValue : buttons & ~button.rawValue
        guard next != buttons else { return }
        flushMotion(now: now)
        guard isActive else { return }
        buttons = next
        enqueue(now: now)
        flush(now: now)
    }

    /// Releases every held button but keeps the session.
    func releaseButtons(now: TimeInterval) {
        guard isActive, buttons != 0 else { return }
        flushMotion(now: now)
        buttons = 0
        enqueue(now: now)
        flush(now: now)
    }

    // MARK: Clock and replies

    /// Next delay until `tick(now:)` has work, or `nil` when idle/stopped.
    /// Returns `tickInterval` when motion or state transitions are queued, and
    /// otherwise sleeps until the next keepalive or request timeout deadline so
    /// an open idle trackpad does not wake the CPU at 62.5 Hz.
    func nextTickDelay(now: TimeInterval) -> TimeInterval? {
        guard needsTicks else { return nil }
        if hasPendingMotionOrQueue { return Self.tickInterval }
        var earliest = TimeInterval.greatestFiniteMagnitude
        if isActive {
            earliest = min(earliest, lastSent + Self.keepaliveInterval)
        }
        for pending in requests.values {
            earliest = min(earliest, pending.deadline)
        }
        guard earliest < .greatestFiniteMagnitude else { return Self.keepaliveInterval }
        return max(0.001, earliest - now)
    }

    func tick(now: TimeInterval) {
        if !requests.isEmpty {
            for (id, pending) in requests where now >= pending.deadline {
                requests.removeValue(forKey: id)
                complete(pending, failure: "timeout", now: now)
                guard needsTicks else { return }
            }
        }
        guard isActive else { return }
        flushMotion(now: now)
        guard isActive, inFlight < Self.maximumInFlightStates else { return }
        if queue.isEmpty, now - lastSent >= Self.keepaliveInterval { enqueue(now: now) }
        flush(now: now)
    }

    func receive(_ data: Data, now: TimeInterval) {
        guard let reply = RemotePointerReply.parse(data), let pending = requests.removeValue(forKey: reply.id) else { return }
        switch reply {
        case let .failure(_, code):
            complete(pending, failure: code, now: now)
        case let .success(_, active, replySequence):
            // A state reply must confirm exactly the state it answers.
            if !active { complete(pending, failure: "invalid_pointer_response", now: now); return }
            if case let .state(sent) = pending.purpose, replySequence != Int(sent) {
                complete(pending, failure: "invalid_pointer_response", now: now)
                return
            }
            complete(pending, failure: nil, now: now)
        }
    }

    // MARK: Internals

    private func complete(_ pending: Pending, failure: String?, now: TimeInterval) {
        guard pending.generation == generation else { return }
        switch pending.purpose {
        case .acquire:
            guard status.mode == .connecting else { return }
            if let failure { stop(error: failure, now: now); return }
            lastSent = now
            update(.active)
        case .state:
            if let failure { stop(error: failure, now: now); return }
            inFlight = max(0, inFlight - 1)
            flush(now: now)
        }
    }

    private func enqueue(now: TimeInterval) {
        guard isActive else { return }
        guard queue.count < Self.maximumQueuedStates else {
            stop(error: "too_slow", now: now)
            return
        }
        queue.append(QueuedState(dx: 0, dy: 0, wheel: 0, buttons: buttons, time: now))
    }

    private func flushMotion(now: TimeInterval) {
        guard isActive, dx != 0 || dy != 0 || wheel != 0 else { return }
        defer { dx = 0; dy = 0; wheel = 0; motionAt = nil }
        // A lost delta is preferable to a delayed jump. Motion never waits for
        // an acknowledgement and cannot change held buttons or renew the lease.
        guard let transport, transport.motionOpen, now - (motionAt ?? now) <= Self.staleMotion else { return }
        guard motionSequence < UInt32.max else {
            stop(error: "too_slow", now: now)
            return
        }
        motionSequence += 1
        let message = RemotePointerRequest.move(owner: owner, sequence: motionSequence, dx: dx, dy: dy, wheel: wheel)
        _ = transport.sendMotion(message.encoded(id: motionSequence))
    }

    private func flush(now: TimeInterval) {
        while isActive, inFlight < Self.maximumInFlightStates, !queue.isEmpty {
            var state = queue.removeFirst()
            // Jitter may outlive a motion sample: drop its deltas but keep the
            // held-button snapshot so a queued release is never lost.
            if now - state.time > Self.staleMotion { state.dx = 0; state.dy = 0; state.wheel = 0 }
            guard sequence < UInt32.max else { stop(error: "too_slow", now: now); return }
            sequence += 1
            lastSent = now
            inFlight += 1
            let message = RemotePointerRequest.state(owner: owner, sequence: sequence, buttons: state.buttons,
                                                     dx: state.dx, dy: state.dy, wheel: state.wheel)
            if !request(message, purpose: .state(sequence: sequence), now: now) {
                stop(error: "too_slow", now: now)
                return
            }
        }
    }

    private func request(_ message: RemotePointerRequest, purpose: Purpose, now: TimeInterval) -> Bool {
        guard let transport, transport.reliableOpen, requests.count < Self.maximumPendingRequests else { return false }
        nextID = nextID == UInt32.max ? 1 : nextID + 1
        let id = nextID
        guard transport.sendReliable(message.encoded(id: id)) else { return false }
        requests[id] = Pending(purpose: purpose, deadline: now + Self.requestTimeout, generation: generation)
        return true
    }

    private func update(_ mode: RemotePointerStatus.Mode, error: String? = nil) {
        let available = (transport?.reliableOpen ?? false) && (transport?.motionOpen ?? false)
        let next = RemotePointerStatus(mode: mode, error: error, available: available)
        guard next != status else { return }
        status = next
        onStatusChange?(next)
    }
}
