import Foundation
import RctlProtocol

/// One `controller-transfer` v2 frame
/// (protocol/datachannel/controller-transfer-v2.md): a 16-byte big-endian
/// header and at most `file_chunk_bytes` of payload.
///
/// ```text
/// 0  version 2 · 1 flags (eof 1, error 2, ack 4) · 2 transfer_num u32
/// 6  offset u64 · 14 reserved u16 (zero) · 16 payload
/// ```
public struct ControllerTransferFrame: Equatable, Sendable {
    public struct Flags: OptionSet, Equatable, Sendable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }

        public static let eof = Flags(rawValue: 1)
        public static let error = Flags(rawValue: 2)
        public static let ack = Flags(rawValue: 4)
    }

    public static let version: UInt8 = 2
    public static let headerBytes = WireLimits.controllerTransferHeaderBytes
    /// Receivers accept payloads up to this size.
    public static let maximumPayloadBytes = WireLimits.fileChunkBytes
    /// Error codes travel as UTF-8 payloads of at most this many bytes.
    public static let maximumErrorBytes = 64
    /// Payload size this client sends, like the device: a smaller frame does
    /// not hold back the realtime channels sharing the SCTP association.
    public static let sendPayloadBytes = 16 * 1_024

    public var flags: Flags
    public var number: UInt32
    public var offset: UInt64
    public var payload: Data

    public init(flags: Flags = [], number: UInt32, offset: UInt64, payload: Data = Data()) {
        self.flags = flags
        self.number = number
        self.offset = offset
        self.payload = payload
    }

    public var isEOF: Bool { flags.contains(.eof) }
    public var isError: Bool { flags.contains(.error) }
    public var isAck: Bool { flags.contains(.ack) }

    /// The code an error frame carries, when it is a known contract code.
    public var errorCode: ControllerOperationErrorCode? {
        guard isError else { return nil }
        return ControllerOperationErrorCode(rawValue: String(decoding: payload, as: UTF8.self))
    }

    public static func data(number: UInt32, offset: UInt64, payload: Data, eof: Bool) -> ControllerTransferFrame {
        ControllerTransferFrame(flags: eof ? .eof : [], number: number, offset: offset, payload: payload)
    }

    public static func error(_ code: ControllerOperationErrorCode, number: UInt32, offset: UInt64) -> ControllerTransferFrame {
        ControllerTransferFrame(flags: .error, number: number, offset: offset, payload: Data(code.rawValue.utf8))
    }

    public func encoded() -> Data {
        var data = Data(capacity: Self.headerBytes + payload.count)
        data.append(Self.version)
        data.append(flags.rawValue)
        withUnsafeBytes(of: number.bigEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: offset.bigEndian) { data.append(contentsOf: $0) }
        data.append(contentsOf: [0, 0])
        data.append(payload)
        return data
    }

    /// Reads the header and applies the shape rules of the contract, before
    /// any transfer state: version, reserved bits and bytes, flag
    /// combinations, payload size, an empty ack and a known error code.
    static func parse(_ message: Data) -> Result<ControllerTransferFrame, ControllerTransferRejection> {
        guard message.count >= headerBytes else { return .failure(.init(.invalidFrame, number: nil)) }
        let bytes = [UInt8](message.prefix(headerBytes))
        let flags = Flags(rawValue: bytes[1])
        var number: UInt32 = 0
        for byte in bytes[2..<6] { number = number << 8 | UInt32(byte) }
        var offset: UInt64 = 0
        for byte in bytes[6..<14] { offset = offset << 8 | UInt64(byte) }
        let reject = { (code: ControllerOperationErrorCode) in
            Result<ControllerTransferFrame, ControllerTransferRejection>.failure(.init(code, number: number))
        }
        guard bytes[0] == version, flags.rawValue & ~UInt8(7) == 0, bytes[14] == 0, bytes[15] == 0 else {
            return reject(.invalidFrame)
        }
        let payloadCount = message.count - headerBytes
        let error = flags.contains(.error), eof = flags.contains(.eof), ack = flags.contains(.ack)
        if (error && (eof || ack)) || (ack && eof) || payloadCount > maximumPayloadBytes { return reject(.invalidFrame) }
        if ack && payloadCount > 0 { return reject(.invalidFrame) }
        let payload = message.subdata(in: message.startIndex + headerBytes..<message.endIndex)
        if error {
            guard payloadCount <= maximumErrorBytes,
                  let code = String(data: payload, encoding: .utf8),
                  ControllerOperationErrorCode(rawValue: code) != nil else { return reject(.invalidFrame) }
        }
        return .success(ControllerTransferFrame(flags: flags, number: number, offset: offset, payload: payload))
    }
}

/// Why a frame was refused, with the transfer it named when its header
/// could be read.
public struct ControllerTransferRejection: Error, Equatable, Sendable {
    public let code: ControllerOperationErrorCode
    public let number: UInt32?

    public init(_ code: ControllerOperationErrorCode, number: UInt32?) {
        self.code = code
        self.number = number
    }
}

/// The framing rules for one association, from either side: a frame is valid
/// only when it is well formed, names a live transfer and continues it from
/// the right sender at the right offset. It mirrors `protocol/check.mjs` and
/// the device's `rctl::transfer::Receiver`, so the client refuses exactly
/// what the device would. A refused frame changes no state.
struct ControllerTransferReceiver {
    enum Side: Equatable { case device, controller }
    enum Kind: Equatable { case read, write }

    struct State: Equatable {
        let kind: Kind
        let size: UInt64
        var next: UInt64
        var acked: UInt64 = 0
        var written: UInt64
        var ended = false
        /// An upload's eof frame was accepted; nothing may follow it.
        var eof = false
    }

    private(set) var states: [UInt32: State] = [:]

    mutating func expect(_ number: UInt32, kind: Kind, size: UInt64, offset: UInt64 = 0) {
        states[number] = State(kind: kind, size: size, next: offset, acked: kind == .write ? offset : 0, written: offset)
    }

    /// Marks a transfer as ended; later frames for it are `unknown_transfer`.
    mutating func end(_ number: UInt32) {
        states[number]?.ended = true
    }

    mutating func forget(_ number: UInt32) {
        states.removeValue(forKey: number)
    }

    mutating func reset() {
        states.removeAll()
    }

    func state(of number: UInt32) -> State? { states[number] }

    /// Puts back a state saved before `accept`, for a frame that could not be sent.
    mutating func restore(_ number: UInt32, to state: State?) {
        states[number] = state
    }

    mutating func accept(_ message: Data, from side: Side) -> Result<ControllerTransferFrame, ControllerTransferRejection> {
        switch ControllerTransferFrame.parse(message) {
        case let .failure(rejection): return .failure(rejection)
        case let .success(frame): return accept(frame, from: side).map { frame }
        }
    }

    mutating func accept(_ frame: ControllerTransferFrame, from side: Side) -> Result<Void, ControllerTransferRejection> {
        let number = frame.number
        let reject = { (code: ControllerOperationErrorCode) in
            Result<Void, ControllerTransferRejection>.failure(.init(code, number: number))
        }
        guard number != 0, var state = states[number], !state.ended else { return reject(.unknownTransfer) }
        if frame.isError {
            state.ended = true
            states[number] = state
            return .success(())
        }
        if frame.isAck {
            guard side == .device, state.kind == .write else { return reject(.invalidFrame) }
            guard frame.offset >= state.acked, frame.offset <= state.written else { return reject(.offsetMismatch) }
            state.acked = frame.offset
            states[number] = state
            return .success(())
        }
        let sender: Side = state.kind == .read ? .device : .controller
        guard side == sender else { return reject(.invalidFrame) }
        // An upload's eof frame is its last; any later data frame is beyond its size.
        if state.eof { return reject(.sizeMismatch) }
        guard frame.offset == state.next else { return reject(.offsetMismatch) }
        let length = UInt64(frame.payload.count)
        guard length <= state.size, state.next <= state.size - length else { return reject(.sizeMismatch) }
        state.next += length
        state.written = state.next
        if frame.isEOF {
            guard state.next == state.size else { return reject(.sizeMismatch) }
            if state.kind == .read { state.ended = true } else { state.eof = true }
        }
        states[number] = state
        return .success(())
    }
}
