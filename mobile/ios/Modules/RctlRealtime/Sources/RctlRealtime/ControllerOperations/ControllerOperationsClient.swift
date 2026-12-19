import Foundation
import RctlProtocol

/// What happened to one request handed to the transport.
public enum ControllerOperationsSendResult: Equatable, Sendable {
    case sent
    /// The channel is not open; nothing was sent.
    case closed
    /// The channel's send buffer is full; nothing was sent.
    case congested
}

/// The `controller-operations` DataChannel, or an in-memory peer in tests and
/// the debug demo. `send` is called from any thread and must not block.
public protocol ControllerOperationsTransport: AnyObject, Sendable {
    func sendControllerOperation(_ request: Data) -> ControllerOperationsSendResult
}

/// A successful reply. The `result` object is decoded on demand so each
/// typed operation validates its own shape.
public struct ControllerOperationResult: Sendable {
    public let id: UInt64
    let reply: Data

    /// Decodes `result`. Unknown fields are ignored; a wrong type or a
    /// missing required field is `ControllerOperationError.invalidReply`.
    public func decode<T: Decodable>(_ type: T.Type = T.self) throws -> T {
        do {
            return try JSONDecoder().decode(ResultBox<T>.self, from: reply).result
        } catch {
            throw ControllerOperationError.invalidReply
        }
    }

    private struct ResultBox<Value: Decodable>: Decodable {
        let result: Value
    }
}

/// Receives the result of a request whose caller stopped waiting (it timed
/// out or was cancelled) when the device answers after all: the device
/// executed it, so the caller may need to undo its effect (cancel a transfer
/// the reply opened). Called on the transport's thread; must return quickly.
public typealias ControllerOperationLateResult = @Sendable (ControllerOperationResult) -> Void

/// A single-use confirmation token for one destructive operation and its
/// exact arguments (`confirmation.issue`).
public struct ControllerOperationConfirmation: Equatable, Sendable {
    public let token: String
    public let expiresIn: Int
}

/// JSON RPC over the `controller-operations` channel
/// (protocol/controller-operations-v1.md).
///
/// - Ids are positive JS-safe integers, never reused by one client, so a late
///   reply can only complete the request it belongs to.
/// - Limits come from the generated contract: request and reply size, six
///   requests outstanding and 120 per second. Requests beyond them fail
///   locally with the code the device would send, without being queued.
/// - A request that timed out or was cancelled still counts as outstanding
///   until its late reply arrives or a grace period passes, because the
///   device keeps executing it.
/// - Closing the channel or replacing the peer fails every pending request.
///
/// Thread-safe. Replies are delivered on the transport's thread.
public final class ControllerOperationsClient: @unchecked Sendable {
    public struct Limits: Sendable {
        public var requestBytes = WireLimits.controllerRequestBytes
        public var replyBytes = WireLimits.controllerReplyBytes
        public var inFlight = WireLimits.controllerInFlight
        public var requestsPerSecond = WireLimits.controllerRequestsPerSecond
        /// Default time a request waits for its reply.
        public var timeout: TimeInterval = 10
        /// How long a timed-out or cancelled request keeps its in-flight slot.
        public var abandonedGrace: TimeInterval = 15
        /// Pauses before retrying a read the device answered with `busy`.
        public var busyRetryDelays: [TimeInterval] = [0.25, 0.6]

        public init() {}
    }

    static let maximumID: UInt64 = 9_007_199_254_740_991
    private static let maximumOperationBytes = 64

    private let transport: any ControllerOperationsTransport
    public let limits: Limits
    private let now: @Sendable () -> TimeInterval
    private let timers = DispatchQueue(label: "com.greatlove.rctl.controller-operations.timers")

    private let lock = NSLock()
    private var nextID: UInt64 = 1
    private var pending: [UInt64: Pending] = [:]
    /// Allocated but not yet registered; true when cancelled in that window.
    private var starting: [UInt64: Bool] = [:]
    /// Abandoned requests and the time their slot is released.
    private var abandoned: [UInt64: TimeInterval] = [:]
    /// Late-result handlers of abandoned requests, oldest first. Kept past
    /// the slot's grace period (a reply can come later still) until the
    /// reply, the channel's end, or eviction beyond `maximumLateHandlers`.
    private var lateHandlers: [UInt64: ControllerOperationLateResult] = [:]
    private var lateOrder: [UInt64] = []
    private var sendTimes: [TimeInterval] = []

    static let maximumLateHandlers = 64

    private struct Pending {
        let continuation: CheckedContinuation<ControllerOperationResult, Error>
        let timeout: DispatchWorkItem
        let lateResult: ControllerOperationLateResult?
    }

    public init(transport: any ControllerOperationsTransport, limits: Limits = Limits(),
                now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.transport = transport
        self.limits = limits
        self.now = now
    }

    /// Requests waiting for a reply plus abandoned ones still holding a slot.
    public var outstandingCount: Int {
        lock.lock(); defer { lock.unlock() }
        purgeAbandonedLocked(now())
        return pending.count + abandoned.count
    }

    // MARK: Requests

    /// Sends `operation` and waits for its reply. Cancelling the calling task
    /// fails the call with `CancellationError` at once.
    ///
    /// - Parameter retryingBusy: retry a `busy` answer after a short pause.
    ///   Use it only for reads; an action is never repeated implicitly.
    /// - Parameter lateResult: receives the result if the device answers
    ///   after this call already failed with `timedOut` or was cancelled.
    public func perform(_ operation: String, _ arguments: ControllerOperationArguments = [:],
                        timeout: TimeInterval? = nil, retryingBusy: Bool = false,
                        lateResult: ControllerOperationLateResult? = nil) async throws -> ControllerOperationResult {
        var attempt = 0
        while true {
            do {
                return try await performOnce(operation, arguments, timeout: timeout ?? limits.timeout, lateResult: lateResult)
            } catch ControllerOperationError.refused(.busy) where retryingBusy && attempt < limits.busyRetryDelays.count {
                let delay = limits.busyRetryDelays[attempt]
                attempt += 1
                try await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
            }
        }
    }

    /// `perform` followed by decoding `result` as `T`.
    public func perform<T: Decodable>(_ operation: String, _ arguments: ControllerOperationArguments = [:],
                                      as type: T.Type, timeout: TimeInterval? = nil,
                                      retryingBusy: Bool = false,
                                      lateResult: ControllerOperationLateResult? = nil) async throws -> T {
        try await perform(operation, arguments, timeout: timeout, retryingBusy: retryingBusy, lateResult: lateResult).decode(type)
    }

    private func performOnce(_ operation: String, _ arguments: ControllerOperationArguments,
                             timeout: TimeInterval,
                             lateResult: ControllerOperationLateResult?) async throws -> ControllerOperationResult {
        try Task.checkCancellation()
        guard operation.utf8.count <= Self.maximumOperationBytes,
              ControllerOperationsContract.operation(named: operation) != nil else {
            throw ControllerOperationError.refused(.unknownOperation)
        }
        guard ControllerOperationsContract.reservedArguments.isDisjoint(with: arguments.keys) else {
            throw ControllerOperationError.refused(.invalidArgument)
        }
        let (id, body) = try makeRequest(operation, arguments)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ControllerOperationResult, Error>) in
                start(id: id, body: body, timeout: timeout, lateResult: lateResult, continuation: continuation)
            }
        } onCancel: {
            cancel(id)
        }
    }

    private struct Request: Encodable {
        let id: UInt64
        let op: String
        let args: ControllerOperationArguments
    }

    private func makeRequest(_ operation: String, _ arguments: ControllerOperationArguments) throws -> (UInt64, Data) {
        lock.lock()
        let id = nextID
        nextID = nextID >= Self.maximumID ? 1 : nextID + 1
        starting[id] = false
        lock.unlock()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do {
            let body = try encoder.encode(Request(id: id, op: operation, args: arguments))
            guard body.count <= limits.requestBytes else { throw ControllerOperationError.refused(.requestTooLarge) }
            return (id, body)
        } catch {
            lock.lock()
            starting.removeValue(forKey: id)
            lock.unlock()
            if let error = error as? ControllerOperationError { throw error }
            throw ControllerOperationError.refused(.invalidArgument)
        }
    }

    private func start(id: UInt64, body: Data, timeout: TimeInterval, lateResult: ControllerOperationLateResult?,
                       continuation: CheckedContinuation<ControllerOperationResult, Error>) {
        lock.lock()
        let cancelled = starting.removeValue(forKey: id) ?? true
        let time = now()
        purgeAbandonedLocked(time)
        let refusal: Error? = if cancelled { CancellationError() }
            else if !rateAllowsLocked(time) { ControllerOperationError.refused(.rateLimited) }
            else if pending.count + abandoned.count >= limits.inFlight { ControllerOperationError.refused(.busy) }
            else { nil }
        if let refusal {
            lock.unlock()
            continuation.resume(throwing: refusal)
            return
        }
        let expiry = DispatchWorkItem { [weak self] in self?.expire(id) }
        pending[id] = Pending(continuation: continuation, timeout: expiry, lateResult: lateResult)
        recordSendLocked(time)
        lock.unlock()

        let sent = transport.sendControllerOperation(body)
        guard sent == .sent else {
            lock.lock()
            let entry = pending.removeValue(forKey: id)
            lock.unlock()
            entry?.timeout.cancel()
            entry?.continuation.resume(throwing: sent == .closed ? ControllerOperationError.channelClosed
                                                                  : ControllerOperationError.congested)
            return
        }
        timers.asyncAfter(deadline: .now() + max(0, timeout), execute: expiry)
    }

    private func cancel(_ id: UInt64) {
        lock.lock()
        if let entry = pending.removeValue(forKey: id) {
            abandonLocked(id, entry)
            lock.unlock()
            entry.timeout.cancel()
            entry.continuation.resume(throwing: CancellationError())
            return
        }
        if starting[id] != nil { starting[id] = true }
        lock.unlock()
    }

    private func expire(_ id: UInt64) {
        lock.lock()
        guard let entry = pending.removeValue(forKey: id) else {
            lock.unlock()
            return
        }
        abandonLocked(id, entry)
        lock.unlock()
        entry.continuation.resume(throwing: ControllerOperationError.timedOut)
    }

    /// The caller stopped waiting; the device still runs the request.
    private func abandonLocked(_ id: UInt64, _ entry: Pending) {
        abandoned[id] = now() + limits.abandonedGrace
        guard let handler = entry.lateResult else { return }
        lateHandlers[id] = handler
        lateOrder.append(id)
        while lateOrder.count > Self.maximumLateHandlers {
            lateHandlers.removeValue(forKey: lateOrder.removeFirst())
        }
    }

    // MARK: Replies and channel state

    /// One text message from the channel.
    ///
    /// A reply that is too large or not valid JSON still frees its request at
    /// once (failing it with `invalidReply`) when its id can be read cheaply
    /// from the start of the message, instead of holding the slot until it
    /// times out.
    public func receive(_ message: Data) {
        guard !message.isEmpty else { return }
        var malformed = message.count > limits.replyBytes
        var correlated: UInt64?
        if !malformed {
            if let probe = try? JSONDecoder().decode(ReplyID.self, from: message) {
                correlated = probe.id
            } else {
                malformed = true
            }
        }
        if malformed { correlated = Self.leadingID(in: message) }
        guard let id = correlated, (1...Self.maximumID).contains(id) else {
            // Uncorrelated errors report a client defect; nothing to complete.
            return
        }
        lock.lock()
        let late = lateHandlers.removeValue(forKey: id)
        if late != nil { lateOrder.removeAll { $0 == id } }
        if abandoned.removeValue(forKey: id) != nil || late != nil {
            lock.unlock()
            // Only a well-formed result reaches the handler: it describes an
            // effect that happened.
            if let late, !malformed, case .result? = try? JSONDecoder().decode(ReplyOutcome.self, from: message) {
                late(ControllerOperationResult(id: id, reply: message))
            }
            return
        }
        guard let entry = pending.removeValue(forKey: id) else {
            lock.unlock()
            return
        }
        lock.unlock()
        entry.timeout.cancel()
        if malformed {
            entry.continuation.resume(throwing: ControllerOperationError.invalidReply)
            return
        }
        switch try? JSONDecoder().decode(ReplyOutcome.self, from: message) {
        case .result?:
            entry.continuation.resume(returning: ControllerOperationResult(id: id, reply: message))
        case let .error(code)?:
            if let known = ControllerOperationErrorCode(rawValue: code) {
                entry.continuation.resume(throwing: ControllerOperationError.refused(known))
            } else {
                entry.continuation.resume(throwing: ControllerOperationError.unrecognized(String(code.prefix(64))))
            }
        case nil:
            entry.continuation.resume(throwing: ControllerOperationError.invalidReply)
        }
    }

    /// The id of a reply that starts `{"id":<digits>` (whitespace allowed
    /// between tokens), read from at most the first 64 bytes. Anything else
    /// is uncorrelated.
    static func leadingID(in message: Data) -> UInt64? {
        let prefix = message.prefix(64)
        var index = prefix.startIndex
        func skipSpace() {
            while index < prefix.endIndex, [0x20, 0x09, 0x0A, 0x0D].contains(prefix[index]) { index += 1 }
        }
        func expect(_ bytes: [UInt8]) -> Bool {
            for byte in bytes {
                guard index < prefix.endIndex, prefix[index] == byte else { return false }
                index += 1
            }
            return true
        }
        skipSpace()
        guard expect([0x7B]) else { return nil } // {
        skipSpace()
        guard expect(Array(#""id""#.utf8)) else { return nil }
        skipSpace()
        guard expect([0x3A]) else { return nil } // :
        skipSpace()
        var value: UInt64 = 0
        var digits = 0
        while index < prefix.endIndex, (0x30...0x39).contains(prefix[index]) {
            guard digits < 16 else { return nil }
            value = value * 10 + UInt64(prefix[index] - 0x30)
            digits += 1
            index += 1
        }
        guard digits > 0 else { return nil }
        // The number must end here, not be cut off by the 64-byte window.
        skipSpace()
        guard index < prefix.endIndex, prefix[index] == 0x2C || prefix[index] == 0x7D else { return nil }
        return value
    }

    /// The channel closed or the peer was replaced: every pending request
    /// fails, and abandoned slots are released with the device session.
    public func transportDidClose() {
        lock.lock()
        let entries = pending
        pending.removeAll()
        abandoned.removeAll()
        // The device session that would answer them is gone with its effects.
        lateHandlers.removeAll()
        lateOrder.removeAll()
        lock.unlock()
        for entry in entries.values {
            entry.timeout.cancel()
            entry.continuation.resume(throwing: ControllerOperationError.channelClosed)
        }
    }

    // MARK: Confirmation

    /// Asks the device for a token bound to `operation` and exactly these
    /// arguments. Only operations the table marks as confirmed qualify; the
    /// device decides whether a conditional one ("overwrite": replacing a file,
    /// or writing outside the user area) needs it for these arguments.
    public func issueConfirmation(for operation: String,
                                  arguments: ControllerOperationArguments) async throws -> ControllerOperationConfirmation {
        guard let target = ControllerOperationsContract.operation(named: operation),
              Self.needsConfirmation(target, arguments) else {
            throw ControllerOperationError.refused(.invalidConfirmation)
        }
        guard arguments["token"] == nil else { throw ControllerOperationError.refused(.invalidArgument) }
        struct Wire: Decodable {
            let token: String
            let expires_in: Int
        }
        let wire = try await perform("confirmation.issue",
                                     ["operation": .string(operation), "args": .object(arguments)], as: Wire.self)
        guard !wire.token.isEmpty, wire.token.utf8.count <= 64, (1...3_600).contains(wire.expires_in) else {
            throw ControllerOperationError.invalidReply
        }
        return ControllerOperationConfirmation(token: wire.token, expiresIn: wire.expires_in)
    }

    /// Issues a confirmation token and performs `operation` with it. Call it
    /// only after the person confirmed the exact target.
    public func performConfirmed(_ operation: String, _ arguments: ControllerOperationArguments,
                                 timeout: TimeInterval? = nil) async throws -> ControllerOperationResult {
        let confirmation = try await issueConfirmation(for: operation, arguments: arguments)
        var confirmed = arguments
        confirmed["token"] = .string(confirmation.token)
        return try await perform(operation, confirmed, timeout: timeout)
    }

    static func needsConfirmation(_ operation: ControllerOperation, _ arguments: ControllerOperationArguments) -> Bool {
        switch operation.confirmation {
        // A conditional confirmation may apply even without `overwrite`, for
        // a target outside /var/mobile (including through a symlink), which
        // only the device can resolve.
        case "always", "overwrite": true
        default: false
        }
    }

    // MARK: Limits

    private func purgeAbandonedLocked(_ time: TimeInterval) {
        guard !abandoned.isEmpty else { return }
        abandoned = abandoned.filter { $0.value > time }
    }

    private func rateAllowsLocked(_ time: TimeInterval) -> Bool {
        sendTimes.removeAll { $0 <= time - 1 }
        return sendTimes.count < limits.requestsPerSecond
    }

    private func recordSendLocked(_ time: TimeInterval) {
        sendTimes.append(time)
    }
}

/// The reply's `id`, decoded first so a malformed reply can still fail the
/// request it belongs to. A non-integer id is not an id.
private struct ReplyID: Decodable {
    let id: UInt64?
}

/// A reply carries exactly one of `result` (an object) or `error` (a string).
private enum ReplyOutcome: Decodable {
    case result
    case error(String)

    private enum Keys: String, CodingKey { case result, error }

    private struct AnyKey: CodingKey {
        let stringValue: String
        let intValue: Int? = nil
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        let error = try container.decodeIfPresent(String.self, forKey: .error)
        let hasResult = container.contains(.result)
        if hasResult {
            _ = try container.nestedContainer(keyedBy: AnyKey.self, forKey: .result)
        }
        switch (hasResult, error) {
        case (true, nil): self = .result
        case let (false, code?) where !code.isEmpty: self = .error(code)
        default:
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Expected result or error."))
        }
    }
}
