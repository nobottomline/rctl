import Foundation

public protocol ValidatedWireMessage: Decodable, Equatable, Sendable {
    static var maximumJSONBytes: Int { get }
    func validated() throws -> Self
}

public enum WireJSON {
    private static let sharedDecoder = JSONDecoder()
    private static let sharedEncoder = JSONEncoder()

    public static func decode<Message: ValidatedWireMessage>(
        _ type: Message.Type,
        from data: Data
    ) throws -> Message {
        guard data.count <= Message.maximumJSONBytes else {
            throw WireValidationError.messageTooLarge(
                actual: data.count,
                maximum: Message.maximumJSONBytes
            )
        }
        if type == ControlMessage.self {
            if let fast = try ControlMessage.decodeFast(from: data) {
                return (try fast.validated()) as! Message
            }
        } else if type == RemoteStateMessage.self {
            if let fast = try RemoteStateMessage.decodeFast(from: data) {
                return (try fast.validated()) as! Message
            }
        } else if type == SignalingMessage.self {
            if let fast = try SignalingMessage.decodeFast(from: data) {
                return (try fast.validated()) as! Message
            }
        }
        return try sharedDecoder.decode(type, from: data).validated()
    }

    public static func decode<Message: ValidatedWireMessage>(
        _ type: Message.Type,
        from data: Data,
        using decoder: JSONDecoder
    ) throws -> Message {
        guard data.count <= Message.maximumJSONBytes else {
            throw WireValidationError.messageTooLarge(
                actual: data.count,
                maximum: Message.maximumJSONBytes
            )
        }
        return try decoder.decode(type, from: data).validated()
    }

    public static func encode<Message: ValidatedWireMessage & Encodable>(
        _ message: Message
    ) throws -> Data {
        if let control = message as? ControlMessage {
            let data = try control.encodeFast()
            guard data.count <= Message.maximumJSONBytes else {
                throw WireValidationError.messageTooLarge(
                    actual: data.count,
                    maximum: Message.maximumJSONBytes
                )
            }
            return data
        }
        if let state = message as? RemoteStateMessage {
            let data = try state.encodeFast()
            guard data.count <= Message.maximumJSONBytes else {
                throw WireValidationError.messageTooLarge(
                    actual: data.count,
                    maximum: Message.maximumJSONBytes
                )
            }
            return data
        }
        if let signaling = message as? SignalingMessage, let data = try signaling.encodeFast() {
            guard data.count <= Message.maximumJSONBytes else {
                throw WireValidationError.messageTooLarge(
                    actual: data.count,
                    maximum: Message.maximumJSONBytes
                )
            }
            return data
        }
        let data = try sharedEncoder.encode(message.validated())
        guard data.count <= Message.maximumJSONBytes else {
            throw WireValidationError.messageTooLarge(
                actual: data.count,
                maximum: Message.maximumJSONBytes
            )
        }
        return data
    }

    public static func encode<Message: ValidatedWireMessage & Encodable>(
        _ message: Message,
        using encoder: JSONEncoder
    ) throws -> Data {
        let data = try encoder.encode(message.validated())
        guard data.count <= Message.maximumJSONBytes else {
            throw WireValidationError.messageTooLarge(
                actual: data.count,
                maximum: Message.maximumJSONBytes
            )
        }
        return data
    }
}

// MARK: - Fast UTF-8 JSON primitives

enum FastWireJSON {
    @inline(__always)
    static func skipWhitespace(_ buf: UnsafeRawBufferPointer, _ i: inout Int) {
        while i < buf.count {
            let b = buf[i]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                i &+= 1
            } else {
                break
            }
        }
    }

    /// Reads an unescaped pure-ASCII JSON string slice (bounds inside `buf`).
    /// Returns `nil` if an escape sequence, control byte, or non-ASCII byte
    /// appears so callers fall back to `JSONDecoder` for full UTF-8 validation.
    @inline(__always)
    static func readPlainStringRange(_ buf: UnsafeRawBufferPointer, _ i: inout Int) -> Range<Int>? {
        guard i < buf.count, buf[i] == 0x22 else { return nil }
        i &+= 1
        let start = i
        while i < buf.count {
            let b = buf[i]
            if b == 0x22 {
                let end = i
                i &+= 1
                return start..<end
            }
            if b == 0x5C || b < 0x20 || b >= 0x80 {
                return nil
            }
            i &+= 1
        }
        return nil
    }

    @inline(__always)
    static func readInt(_ buf: UnsafeRawBufferPointer, _ i: inout Int) -> Int? {
        guard i < buf.count else { return nil }
        var negative = false
        if buf[i] == 0x2D { // '-'
            negative = true
            i &+= 1
            guard i < buf.count else { return nil }
        }
        let first = buf[i]
        guard first >= 0x30, first <= 0x39 else { return nil }
        if first == 0x30 {
            i &+= 1
            // Reject leading zeros (e.g., 01) or floats/exponents so JSONDecoder handles them.
            if i < buf.count {
                let next = buf[i]
                if (next >= 0x30 && next <= 0x39) || next == 0x2E || next == 0x65 || next == 0x45 {
                    return nil
                }
            }
            return 0
        }
        var value = Int(first &- 0x30)
        i &+= 1
        var digits = 1
        while i < buf.count {
            let b = buf[i]
            if b >= 0x30 && b <= 0x39 {
                digits &+= 1
                if digits > 18 { return nil }
                value = value &* 10 &+ Int(b &- 0x30)
                i &+= 1
            } else if b == 0x2E || b == 0x65 || b == 0x45 {
                return nil
            } else {
                break
            }
        }
        return negative ? -value : value
    }

    private static let pow10: [Double] = [
        1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7,
        1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15,
    ]

    /// Parses simple non-negative decimal numbers (e.g. `0`, `1`, `0.125`, `0.4321`)
    /// with exact IEEE 754 rounding. Returns `nil` for negative numbers, exponents,
    /// or >15 significant digits so the caller falls back to `JSONDecoder`.
    @inline(__always)
    static func readUnitDouble(_ buf: UnsafeRawBufferPointer, _ i: inout Int) -> Double? {
        guard i < buf.count else { return nil }
        let first = buf[i]
        guard first >= 0x30, first <= 0x39 else { return nil }
        var intPart: UInt64 = UInt64(first &- 0x30)
        i &+= 1
        if first == 0x30 {
            if i < buf.count, buf[i] >= 0x30, buf[i] <= 0x39 { return nil } // leading zero
        } else {
            var intDigits = 1
            while i < buf.count {
                let b = buf[i]
                if b >= 0x30 && b <= 0x39 {
                    intDigits &+= 1
                    if intDigits > 15 { return nil }
                    intPart = intPart &* 10 &+ UInt64(b &- 0x30)
                    i &+= 1
                } else {
                    break
                }
            }
        }
        if i < buf.count, buf[i] == 0x2E { // '.'
            i &+= 1
            guard i < buf.count, buf[i] >= 0x30, buf[i] <= 0x39 else { return nil }
            var mantissa = intPart
            var fracDigits = 0
            var totalDigits = intPart == 0 ? 0 : 1 // conservative for intPart <= 9
            if intPart >= 10 { return nil }
            while i < buf.count {
                let b = buf[i]
                if b >= 0x30 && b <= 0x39 {
                    fracDigits &+= 1
                    totalDigits &+= 1
                    if fracDigits > 15 || totalDigits > 15 { return nil }
                    mantissa = mantissa &* 10 &+ UInt64(b &- 0x30)
                    i &+= 1
                } else {
                    break
                }
            }
            if i < buf.count, (buf[i] == 0x65 || buf[i] == 0x45) { return nil }
            return Double(mantissa) / pow10[fracDigits]
        }
        if i < buf.count, (buf[i] == 0x65 || buf[i] == 0x45) { return nil }
        return Double(intPart)
    }

    /// Skips a simple primitive value (plain string, number, bool, null) for unknown future fields.
    /// Returns `false` on nested objects/arrays or escaped strings so callers fall back to `JSONDecoder`.
    @inline(__always)
    static func skipSimpleValue(_ buf: UnsafeRawBufferPointer, _ i: inout Int) -> Bool {
        guard i < buf.count else { return false }
        let b = buf[i]
        if b == 0x22 {
            return readPlainStringRange(buf, &i) != nil
        }
        if b == 0x74 { // true
            guard i &+ 4 <= buf.count,
                  buf[i &+ 1] == 0x72, buf[i &+ 2] == 0x75, buf[i &+ 3] == 0x65 else { return false }
            i &+= 4
            return true
        }
        if b == 0x66 { // false
            guard i &+ 5 <= buf.count,
                  buf[i &+ 1] == 0x61, buf[i &+ 2] == 0x6C, buf[i &+ 3] == 0x73, buf[i &+ 4] == 0x65 else { return false }
            i &+= 5
            return true
        }
        if b == 0x6E { // null
            guard i &+ 4 <= buf.count,
                  buf[i &+ 1] == 0x75, buf[i &+ 2] == 0x6C, buf[i &+ 3] == 0x6C else { return false }
            i &+= 4
            return true
        }
        if b == 0x2D || (b >= 0x30 && b <= 0x39) {
            // Validate strict RFC 8259 integer/decimal syntax before skipping.
            if b == 0x2D {
                i &+= 1
                guard i < buf.count else { return false }
            }
            let d0 = buf[i]
            guard d0 >= 0x30, d0 <= 0x39 else { return false }
            i &+= 1
            var digits = 1
            if d0 == 0x30 {
                if i < buf.count, buf[i] >= 0x30, buf[i] <= 0x39 { return false }
            } else {
                while i < buf.count, buf[i] >= 0x30, buf[i] <= 0x39 {
                    digits &+= 1
                    if digits > 18 { return false }
                    i &+= 1
                }
            }
            if i < buf.count, buf[i] == 0x2E {
                i &+= 1
                guard i < buf.count, buf[i] >= 0x30, buf[i] <= 0x39 else { return false }
                while i < buf.count, buf[i] >= 0x30, buf[i] <= 0x39 {
                    digits &+= 1
                    if digits > 18 { return false }
                    i &+= 1
                }
            }
            if i < buf.count, (buf[i] == 0x65 || buf[i] == 0x45) {
                return false
            }
            return true
        }
        return false
    }

    @inline(__always)
    static func appendUnsignedInt(_ value: Int, to out: UnsafeMutablePointer<UInt8>, count: inout Int) {
        if value < 10 {
            out[count] = UInt8(0x30 &+ value)
            count &+= 1
            return
        }
        var digits: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 0, 0, 0, 0, 0)
        var n = value
        var len = 0
        withUnsafeMutableBytes(of: &digits) { raw in
            let ptr = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            while n > 0 {
                let q = n / 10
                ptr[len] = UInt8(0x30 &+ (n &- q &* 10))
                len &+= 1
                n = q
            }
            var k = len &- 1
            while k >= 0 {
                out[count] = ptr[k]
                count &+= 1
                k &-= 1
            }
        }
    }

    @inline(__always)
    static func appendBytes(_ bytes: StaticString, to out: UnsafeMutablePointer<UInt8>, count: inout Int) {
        let len = bytes.utf8CodeUnitCount
        out.advanced(by: count).update(from: bytes.utf8Start, count: len)
        count &+= len
    }

    @inline(__always)
    static func appendStatic(_ literal: StaticString, to data: inout Data) {
        data.append(literal.utf8Start, count: literal.utf8CodeUnitCount)
    }

    @inline(__always)
    static func appendUnitDouble(_ value: Double, to out: UnsafeMutablePointer<UInt8>, capacity: Int, count: inout Int) {
        // Intentionally canonicalizes both +0.0 and -0.0 to "0" for normalized [0, 1] coordinates.
        if value == 0 {
            precondition(count < capacity)
            out[count] = 0x30 // '0'
            count &+= 1
            return
        }
        if value == 1 {
            precondition(count < capacity)
            out[count] = 0x31 // '1'
            count &+= 1
            return
        }
        var text = String(value)
        text.withUTF8 { utf8 in
            precondition(count &+ utf8.count <= capacity)
            if let base = utf8.baseAddress {
                out.advanced(by: count).update(from: base, count: utf8.count)
                count &+= utf8.count
            }
        }
    }

    static func appendJSONEscaped(_ value: String, to data: inout Data) {
        data.append(0x22) // '"'
        var copy = value
        copy.withUTF8 { utf8 in
            var chunkStart = 0
            var idx = 0
            let len = utf8.count
            while idx < len {
                let b = utf8[idx]
                if b == 0x22 || b == 0x5C || b < 0x20 {
                    if idx > chunkStart {
                        data.append(utf8.baseAddress!.advanced(by: chunkStart), count: idx - chunkStart)
                    }
                    switch b {
                    case 0x22: data.append(0x5C); data.append(0x22) // \"
                    case 0x5C: data.append(0x5C); data.append(0x5C) // \\
                    case 0x08: data.append(0x5C); data.append(0x62) // \b
                    case 0x0C: data.append(0x5C); data.append(0x66) // \f
                    case 0x0A: data.append(0x5C); data.append(0x6E) // \n
                    case 0x0D: data.append(0x5C); data.append(0x72) // \r
                    case 0x09: data.append(0x5C); data.append(0x74) // \t
                    default:
                        let hex: StaticString = "0123456789abcdef"
                        data.append(0x5C)
                        data.append(0x75)
                        data.append(0x30)
                        data.append(0x30)
                        data.append(hex.utf8Start[Int(b >> 4)])
                        data.append(hex.utf8Start[Int(b & 0x0F)])
                    }
                    chunkStart = idx &+ 1
                }
                idx &+= 1
            }
            if chunkStart < len {
                data.append(utf8.baseAddress!.advanced(by: chunkStart), count: len - chunkStart)
            }
        }
        data.append(0x22) // '"'
    }
}

public enum WireValidationError: Error, Equatable, Sendable {
    case messageTooLarge(actual: Int, maximum: Int)
    case invalidField(String)
}

extension Capabilities: ValidatedWireMessage {
    public static let maximumJSONBytes = WireLimits.capabilitiesJSONBytes
}
