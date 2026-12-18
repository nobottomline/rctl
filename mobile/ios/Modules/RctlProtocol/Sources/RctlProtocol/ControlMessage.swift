import Foundation

public enum ControlMessage: ValidatedWireMessage, Encodable {
    case touch(phase: Int, finger: Int, x: Double, y: Double)
    case key(page: Int, usage: Int, down: Bool)
    case keyTap(page: Int, usage: Int)

    public static let maximumJSONBytes = WireLimits.controlJSONBytes

    private enum CodingKeys: String, CodingKey {
        case type = "t"
        case phase = "p"
        case finger = "i"
        case x
        case y
        case page = "pg"
        case usage = "u"
        case down = "d"
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        switch try values.decode(String.self, forKey: .type) {
        case "t":
            self = .touch(
                phase: try values.decode(Int.self, forKey: .phase),
                finger: try values.decode(Int.self, forKey: .finger),
                x: try values.decode(Double.self, forKey: .x),
                y: try values.decode(Double.self, forKey: .y)
            )
        case "k":
            let down = try values.decode(Int.self, forKey: .down)
            guard (0...2).contains(down) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .down,
                    in: values,
                    debugDescription: "key down must be 0, 1, or 2"
                )
            }
            let page = try values.decode(Int.self, forKey: .page)
            let usage = try values.decode(Int.self, forKey: .usage)
            self = down == 2
                ? .keyTap(page: page, usage: usage)
                : .key(page: page, usage: usage, down: down == 1)
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: values,
                debugDescription: "unknown control message type"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch try validated() {
        case let .touch(phase, finger, x, y):
            try values.encode("t", forKey: .type)
            try values.encode(phase, forKey: .phase)
            try values.encode(finger, forKey: .finger)
            try values.encode(x, forKey: .x)
            try values.encode(y, forKey: .y)
        case let .key(page, usage, down):
            try values.encode("k", forKey: .type)
            try values.encode(page, forKey: .page)
            try values.encode(usage, forKey: .usage)
            try values.encode(down ? 1 : 0, forKey: .down)
        case let .keyTap(page, usage):
            try values.encode("k", forKey: .type)
            try values.encode(page, forKey: .page)
            try values.encode(usage, forKey: .usage)
            try values.encode(2, forKey: .down)
        }
    }

    public func validated() throws -> Self {
        switch self {
        case let .touch(phase, finger, x, y):
            guard (0...2).contains(phase) else {
                throw WireValidationError.invalidField("touch.phase")
            }
            guard (0...10).contains(finger) else {
                throw WireValidationError.invalidField("touch.finger")
            }
            guard x.isFinite, (0...1).contains(x), y.isFinite, (0...1).contains(y) else {
                throw WireValidationError.invalidField("touch.coordinates")
            }
        case let .key(page, usage, _), let .keyTap(page, usage):
            guard (0...65_535).contains(page) else {
                throw WireValidationError.invalidField("key.page")
            }
            guard (0...65_535).contains(usage) else {
                throw WireValidationError.invalidField("key.usage")
            }
        }
        return self
    }

    func encodeFast() throws -> Data {
        _ = try validated()
        var storage: (
            UInt64, UInt64, UInt64, UInt64,
            UInt64, UInt64, UInt64, UInt64,
            UInt64, UInt64, UInt64, UInt64
        ) = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0) // 96 bytes on stack
        return withUnsafeMutableBytes(of: &storage) { raw in
            let out = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            var count = 0
            switch self {
            case let .touch(phase, finger, x, y):
                FastWireJSON.appendBytes(#"{"t":"t","p":"#, to: out, count: &count)
                FastWireJSON.appendUnsignedInt(phase, to: out, count: &count)
                FastWireJSON.appendBytes(#","i":"#, to: out, count: &count)
                FastWireJSON.appendUnsignedInt(finger, to: out, count: &count)
                FastWireJSON.appendBytes(#","x":"#, to: out, count: &count)
                FastWireJSON.appendUnitDouble(x, to: out, capacity: raw.count - 8, count: &count)
                FastWireJSON.appendBytes(#","y":"#, to: out, count: &count)
                FastWireJSON.appendUnitDouble(y, to: out, capacity: raw.count - 1, count: &count)
                out[count] = 0x7D // '}'
                count &+= 1
            case let .key(page, usage, down):
                FastWireJSON.appendBytes(#"{"t":"k","pg":"#, to: out, count: &count)
                FastWireJSON.appendUnsignedInt(page, to: out, count: &count)
                FastWireJSON.appendBytes(#","u":"#, to: out, count: &count)
                FastWireJSON.appendUnsignedInt(usage, to: out, count: &count)
                FastWireJSON.appendBytes(#","d":"#, to: out, count: &count)
                out[count] = down ? 0x31 : 0x30
                count &+= 1
                out[count] = 0x7D // '}'
                count &+= 1
            case let .keyTap(page, usage):
                FastWireJSON.appendBytes(#"{"t":"k","pg":"#, to: out, count: &count)
                FastWireJSON.appendUnsignedInt(page, to: out, count: &count)
                FastWireJSON.appendBytes(#","u":"#, to: out, count: &count)
                FastWireJSON.appendUnsignedInt(usage, to: out, count: &count)
                FastWireJSON.appendBytes(#","d":2}"#, to: out, count: &count)
            }
            return Data(bytes: out, count: count)
        }
    }

    static func decodeFast(from data: Data) throws -> ControlMessage? {
        data.withUnsafeBytes { buf in
            var i = 0
            FastWireJSON.skipWhitespace(buf, &i)
            guard i < buf.count, buf[i] == 0x7B else { return nil } // '{'
            i &+= 1
            FastWireJSON.skipWhitespace(buf, &i)
            if i < buf.count, buf[i] == 0x7D { return nil }

            var kind: UInt8 = 0 // 1 = 't', 2 = 'k'
            var phase: Int?
            var finger: Int?
            var x: Double?
            var y: Double?
            var page: Int?
            var usage: Int?
            var down: Int?

            while true {
                guard let keyRange = FastWireJSON.readPlainStringRange(buf, &i) else { return nil }
                FastWireJSON.skipWhitespace(buf, &i)
                guard i < buf.count, buf[i] == 0x3A else { return nil } // ':'
                i &+= 1
                FastWireJSON.skipWhitespace(buf, &i)

                let keyLen = keyRange.count
                let k0 = keyLen > 0 ? buf[keyRange.lowerBound] : 0
                if keyLen == 1 {
                    switch k0 {
                    case 0x74: // "t"
                        guard kind == 0, let val = FastWireJSON.readPlainStringRange(buf, &i), val.count == 1 else { return nil }
                        let c = buf[val.lowerBound]
                        if c == 0x74 { kind = 1 }
                        else if c == 0x6B { kind = 2 }
                        else { return nil }
                    case 0x70: // "p"
                        guard phase == nil, let v = FastWireJSON.readInt(buf, &i) else { return nil }
                        phase = v
                    case 0x69: // "i"
                        guard finger == nil, let v = FastWireJSON.readInt(buf, &i) else { return nil }
                        finger = v
                    case 0x78: // "x"
                        guard x == nil, let v = FastWireJSON.readUnitDouble(buf, &i) else { return nil }
                        x = v
                    case 0x79: // "y"
                        guard y == nil, let v = FastWireJSON.readUnitDouble(buf, &i) else { return nil }
                        y = v
                    case 0x75: // "u"
                        guard usage == nil, let v = FastWireJSON.readInt(buf, &i) else { return nil }
                        usage = v
                    case 0x64: // "d"
                        guard down == nil, let v = FastWireJSON.readInt(buf, &i) else { return nil }
                        down = v
                    default:
                        guard FastWireJSON.skipSimpleValue(buf, &i) else { return nil }
                    }
                } else if keyLen == 2, k0 == 0x70, buf[keyRange.lowerBound &+ 1] == 0x67 { // "pg"
                    guard page == nil, let v = FastWireJSON.readInt(buf, &i) else { return nil }
                    page = v
                } else {
                    guard FastWireJSON.skipSimpleValue(buf, &i) else { return nil }
                }

                FastWireJSON.skipWhitespace(buf, &i)
                guard i < buf.count else { return nil }
                let sep = buf[i]
                if sep == 0x2C { // ','
                    i &+= 1
                    FastWireJSON.skipWhitespace(buf, &i)
                    continue
                }
                if sep == 0x7D { // '}'
                    i &+= 1
                    break
                }
                return nil
            }

            FastWireJSON.skipWhitespace(buf, &i)
            guard i == buf.count else { return nil }

            switch kind {
            case 1:
                guard let phase, let finger, let x, let y else { return nil }
                return .touch(phase: phase, finger: finger, x: x, y: y)
            case 2:
                guard let page, let usage, let down, (0...2).contains(down) else { return nil }
                return down == 2 ? .keyTap(page: page, usage: usage) : .key(page: page, usage: usage, down: down == 1)
            default:
                return nil
            }
        }
    }
}
