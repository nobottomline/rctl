import Foundation

public struct WireICEServer: Codable, Equatable, Sendable {
    public let urls: [String]
    public let username: String?
    public let credential: String?

    public init(urls: [String], username: String? = nil, credential: String? = nil) {
        self.urls = urls
        self.username = username
        self.credential = credential
    }

    private enum CodingKeys: String, CodingKey {
        case urls
        case username
        case credential
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        if let value = try? values.decode(String.self, forKey: .urls) {
            urls = [value]
        } else {
            urls = try values.decode([String].self, forKey: .urls)
        }
        username = try values.decodeIfPresent(String.self, forKey: .username)
        credential = try values.decodeIfPresent(String.self, forKey: .credential)
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        if urls.count == 1 {
            try values.encode(urls[0], forKey: .urls)
        } else {
            try values.encode(urls, forKey: .urls)
        }
        try values.encodeIfPresent(username, forKey: .username)
        try values.encodeIfPresent(credential, forKey: .credential)
    }

    fileprivate func validated() throws -> Self {
        guard (1...8).contains(urls.count),
              urls.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 2_048 }) else {
            throw WireValidationError.invalidField("ice.urls")
        }
        guard username.map({ $0.utf8.count <= 256 }) ?? true else {
            throw WireValidationError.invalidField("ice.username")
        }
        guard credential.map({ $0.utf8.count <= 1_024 }) ?? true else {
            throw WireValidationError.invalidField("ice.credential")
        }
        return self
    }
}

public enum SignalingMessage: ValidatedWireMessage, Encodable {
    case ready([WireICEServer])
    case offer(sdp: String)
    case answer(sdp: String)
    case candidate(candidate: String, mid: String)

    public static let maximumJSONBytes = WireLimits.signalingJSONBytes

    private enum CodingKeys: String, CodingKey {
        case kind
        case payload
    }

    private struct SessionDescription: Codable {
        let sdp: String
    }

    private struct Candidate: Codable {
        let candidate: String
        let mid: String
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        switch try values.decode(String.self, forKey: .kind) {
        case "ready":
            // Older relays without STUN/TURN omitted `payload` on `ready`; treat
            // absent/null as an empty ICE list while still rejecting non-arrays.
            self = .ready(try values.decodeIfPresent([WireICEServer].self, forKey: .payload) ?? [])
        case "offer":
            self = .offer(sdp: try values.decode(SessionDescription.self, forKey: .payload).sdp)
        case "answer":
            self = .answer(sdp: try values.decode(SessionDescription.self, forKey: .payload).sdp)
        case "candidate":
            let payload = try values.decode(Candidate.self, forKey: .payload)
            self = .candidate(candidate: payload.candidate, mid: payload.mid)
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind,
                in: values,
                debugDescription: "unknown signaling message kind"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch try validated() {
        case let .ready(servers):
            try values.encode("ready", forKey: .kind)
            try values.encode(servers, forKey: .payload)
        case let .offer(sdp):
            try values.encode("offer", forKey: .kind)
            try values.encode(SessionDescription(sdp: sdp), forKey: .payload)
        case let .answer(sdp):
            try values.encode("answer", forKey: .kind)
            try values.encode(SessionDescription(sdp: sdp), forKey: .payload)
        case let .candidate(candidate, mid):
            try values.encode("candidate", forKey: .kind)
            try values.encode(Candidate(candidate: candidate, mid: mid), forKey: .payload)
        }
    }

    public func validated() throws -> Self {
        switch self {
        case let .ready(servers):
            guard servers.count <= 16 else {
                throw WireValidationError.invalidField("ready.iceServers")
            }
            for server in servers {
                _ = try server.validated()
            }
        case let .offer(sdp), let .answer(sdp):
            guard !sdp.isEmpty, sdp.utf8.count <= WireLimits.signalingJSONBytes else {
                throw WireValidationError.invalidField("sessionDescription.sdp")
            }
        case let .candidate(candidate, mid):
            guard !candidate.isEmpty, candidate.utf8.count <= 4_096 else {
                throw WireValidationError.invalidField("candidate.candidate")
            }
            guard mid.utf8.count <= 256 else {
                throw WireValidationError.invalidField("candidate.mid")
            }
        }
        return self
    }

    func encodeFast() throws -> Data? {
        _ = try validated()
        switch self {
        case .ready:
            return nil
        case let .offer(sdp):
            var data = Data()
            data.reserveCapacity(sdp.utf8.count + 48)
            FastWireJSON.appendStatic(#"{"kind":"offer","payload":{"sdp":"#, to: &data)
            FastWireJSON.appendJSONEscaped(sdp, to: &data)
            FastWireJSON.appendStatic("}}", to: &data)
            return data
        case let .answer(sdp):
            var data = Data()
            data.reserveCapacity(sdp.utf8.count + 48)
            FastWireJSON.appendStatic(#"{"kind":"answer","payload":{"sdp":"#, to: &data)
            FastWireJSON.appendJSONEscaped(sdp, to: &data)
            FastWireJSON.appendStatic("}}", to: &data)
            return data
        case let .candidate(candidate, mid):
            var data = Data()
            data.reserveCapacity(candidate.utf8.count + mid.utf8.count + 64)
            FastWireJSON.appendStatic(#"{"kind":"candidate","payload":{"candidate":"#, to: &data)
            FastWireJSON.appendJSONEscaped(candidate, to: &data)
            FastWireJSON.appendStatic(#","mid":"#, to: &data)
            FastWireJSON.appendJSONEscaped(mid, to: &data)
            FastWireJSON.appendStatic("}}", to: &data)
            return data
        }
    }

    static func decodeFast(from data: Data) throws -> SignalingMessage? {
        data.withUnsafeBytes { buf in
            var i = 0
            FastWireJSON.skipWhitespace(buf, &i)
            guard i < buf.count, buf[i] == 0x7B else { return nil }
            i &+= 1
            FastWireJSON.skipWhitespace(buf, &i)
            if i < buf.count, buf[i] == 0x7D { return nil }

            enum Kind { case candidate, offer, answer }
            var kind: Kind?
            var candidateRange: Range<Int>?
            var midRange: Range<Int>?
            var sdpRange: Range<Int>?
            var sawPayload = false

            @inline(__always)
            func matches(_ range: Range<Int>, _ literal: StaticString) -> Bool {
                guard range.count == literal.utf8CodeUnitCount else { return false }
                let start = literal.utf8Start
                var k = 0
                while k < range.count {
                    if buf[range.lowerBound &+ k] != start[k] { return false }
                    k &+= 1
                }
                return true
            }

            while true {
                guard let keyRange = FastWireJSON.readPlainStringRange(buf, &i) else { return nil }
                FastWireJSON.skipWhitespace(buf, &i)
                guard i < buf.count, buf[i] == 0x3A else { return nil }
                i &+= 1
                FastWireJSON.skipWhitespace(buf, &i)

                if matches(keyRange, "kind") {
                    guard kind == nil, let val = FastWireJSON.readPlainStringRange(buf, &i) else { return nil }
                    if matches(val, "candidate") { kind = .candidate }
                    else if matches(val, "offer") { kind = .offer }
                    else if matches(val, "answer") { kind = .answer }
                    else { return nil }
                } else if matches(keyRange, "payload") {
                    guard !sawPayload, i < buf.count, buf[i] == 0x7B else { return nil }
                    sawPayload = true
                    i &+= 1
                    FastWireJSON.skipWhitespace(buf, &i)
                    if i < buf.count, buf[i] == 0x7D { return nil }
                    while true {
                        guard let subKey = FastWireJSON.readPlainStringRange(buf, &i) else { return nil }
                        FastWireJSON.skipWhitespace(buf, &i)
                        guard i < buf.count, buf[i] == 0x3A else { return nil }
                        i &+= 1
                        FastWireJSON.skipWhitespace(buf, &i)

                        if matches(subKey, "candidate") {
                            guard candidateRange == nil, let v = FastWireJSON.readPlainStringRange(buf, &i) else { return nil }
                            candidateRange = v
                        } else if matches(subKey, "mid") {
                            guard midRange == nil, let v = FastWireJSON.readPlainStringRange(buf, &i) else { return nil }
                            midRange = v
                        } else if matches(subKey, "sdp") {
                            guard sdpRange == nil, let v = FastWireJSON.readPlainStringRange(buf, &i) else { return nil }
                            sdpRange = v
                        } else {
                            guard FastWireJSON.skipSimpleValue(buf, &i) else { return nil }
                        }

                        FastWireJSON.skipWhitespace(buf, &i)
                        guard i < buf.count else { return nil }
                        if buf[i] == 0x2C {
                            i &+= 1
                            FastWireJSON.skipWhitespace(buf, &i)
                            continue
                        }
                        if buf[i] == 0x7D {
                            i &+= 1
                            break
                        }
                        return nil
                    }
                } else {
                    guard FastWireJSON.skipSimpleValue(buf, &i) else { return nil }
                }

                FastWireJSON.skipWhitespace(buf, &i)
                guard i < buf.count else { return nil }
                if buf[i] == 0x2C {
                    i &+= 1
                    FastWireJSON.skipWhitespace(buf, &i)
                    continue
                }
                if buf[i] == 0x7D {
                    i &+= 1
                    break
                }
                return nil
            }

            FastWireJSON.skipWhitespace(buf, &i)
            guard i == buf.count, sawPayload, let kind else { return nil }

            func makeString(_ range: Range<Int>) -> String {
                let slice = UnsafeBufferPointer(
                    start: buf.baseAddress!.advanced(by: range.lowerBound).assumingMemoryBound(to: UInt8.self),
                    count: range.count
                )
                return String(decoding: slice, as: UTF8.self)
            }

            switch kind {
            case .candidate:
                guard let candidateRange, let midRange else { return nil }
                return .candidate(candidate: makeString(candidateRange), mid: makeString(midRange))
            case .offer:
                guard let sdpRange else { return nil }
                return .offer(sdp: makeString(sdpRange))
            case .answer:
                guard let sdpRange else { return nil }
                return .answer(sdp: makeString(sdpRange))
            }
        }
    }
}
