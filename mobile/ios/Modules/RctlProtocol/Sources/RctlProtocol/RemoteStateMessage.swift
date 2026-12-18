import Foundation

public struct RemoteStateMessage: ValidatedWireMessage, Encodable {
    public static let maximumJSONBytes = WireLimits.controlJSONBytes

    public let version: Int
    public let orientation: Int

    private enum CodingKeys: String, CodingKey {
        case version = "v"
        case orientation
    }

    public init(version: Int = 1, orientation: Int) {
        self.version = version
        self.orientation = orientation
    }

    public func validated() throws -> Self {
        guard version == 1 else {
            throw WireValidationError.invalidField("state.version")
        }
        guard (1...4).contains(orientation) else {
            throw WireValidationError.invalidField("state.orientation")
        }
        return self
    }

    private static let encodedOrientations: [Data] = [
        Data(#"{"v":1,"orientation":1}"#.utf8),
        Data(#"{"v":1,"orientation":2}"#.utf8),
        Data(#"{"v":1,"orientation":3}"#.utf8),
        Data(#"{"v":1,"orientation":4}"#.utf8),
    ]

    func encodeFast() throws -> Data {
        _ = try validated()
        return Self.encodedOrientations[orientation &- 1]
    }

    static func decodeFast(from data: Data) throws -> RemoteStateMessage? {
        data.withUnsafeBytes { buf in
            var i = 0
            FastWireJSON.skipWhitespace(buf, &i)
            guard i < buf.count, buf[i] == 0x7B else { return nil }
            i &+= 1
            FastWireJSON.skipWhitespace(buf, &i)
            if i < buf.count, buf[i] == 0x7D { return nil }

            var version: Int?
            var orientation: Int?

            while true {
                guard let keyRange = FastWireJSON.readPlainStringRange(buf, &i) else { return nil }
                FastWireJSON.skipWhitespace(buf, &i)
                guard i < buf.count, buf[i] == 0x3A else { return nil }
                i &+= 1
                FastWireJSON.skipWhitespace(buf, &i)

                let len = keyRange.count
                if len == 1, buf[keyRange.lowerBound] == 0x76 { // "v"
                    guard version == nil, let v = FastWireJSON.readInt(buf, &i) else { return nil }
                    version = v
                } else if len == 11,
                          buf[keyRange.lowerBound] == 0x6F, // 'o'
                          buf[keyRange.lowerBound &+ 1] == 0x72, // 'r'
                          buf[keyRange.lowerBound &+ 2] == 0x69, // 'i'
                          buf[keyRange.lowerBound &+ 3] == 0x65, // 'e'
                          buf[keyRange.lowerBound &+ 4] == 0x6E, // 'n'
                          buf[keyRange.lowerBound &+ 5] == 0x74, // 't'
                          buf[keyRange.lowerBound &+ 6] == 0x61, // 'a'
                          buf[keyRange.lowerBound &+ 7] == 0x74, // 't'
                          buf[keyRange.lowerBound &+ 8] == 0x69, // 'i'
                          buf[keyRange.lowerBound &+ 9] == 0x6F, // 'o'
                          buf[keyRange.lowerBound &+ 10] == 0x6E // 'n'
                {
                    guard orientation == nil, let v = FastWireJSON.readInt(buf, &i) else { return nil }
                    orientation = v
                } else {
                    guard FastWireJSON.skipSimpleValue(buf, &i) else { return nil }
                }

                FastWireJSON.skipWhitespace(buf, &i)
                guard i < buf.count else { return nil }
                let sep = buf[i]
                if sep == 0x2C {
                    i &+= 1
                    FastWireJSON.skipWhitespace(buf, &i)
                    continue
                }
                if sep == 0x7D {
                    i &+= 1
                    break
                }
                return nil
            }

            FastWireJSON.skipWhitespace(buf, &i)
            guard i == buf.count, let version, let orientation else { return nil }
            return RemoteStateMessage(version: version, orientation: orientation)
        }
    }
}
