import Foundation
import RctlProtocol

public enum LocalDiscoveryError: Error, Equatable, Sendable {
    case malformedRecord, unsupportedVersion, unsupportedNetwork, unavailable, timedOut, busy
}

public struct LocalDiscoveryRecord: Equatable, Sendable {
    public let major: Int
    public let minor: Int
    public var compatible: Bool { major == WireProtocolVersion.current.major }
    public static let maximumBytes = WireLimits.discoveryTXTBytes

    public init(data: Data) throws {
        guard !data.isEmpty, data.count <= Self.maximumBytes else { throw LocalDiscoveryError.malformedRecord }
        let parsed: (Int, Int) = try data.withUnsafeBytes { buf in
            let len = buf.count
            var index = 0
            var sawTxtVers = false
            var pvStart = -1
            var pvLen = 0

            // Track seen key byte ranges for case-insensitive duplicate detection.
            // Inline fixed storage for up to 16 entries (zero heap allocations for
            // all typical TXT records); spills to Set<String> for >16 entries so
            // adversarial 400-byte records remain O(N).
            var inlineRanges: (
                (Int, Int), (Int, Int), (Int, Int), (Int, Int),
                (Int, Int), (Int, Int), (Int, Int), (Int, Int),
                (Int, Int), (Int, Int), (Int, Int), (Int, Int),
                (Int, Int), (Int, Int), (Int, Int), (Int, Int)
            ) = (
                (0, 0), (0, 0), (0, 0), (0, 0),
                (0, 0), (0, 0), (0, 0), (0, 0),
                (0, 0), (0, 0), (0, 0), (0, 0),
                (0, 0), (0, 0), (0, 0), (0, 0)
            )
            var inlineCount = 0
            var overflowKeys: Set<String>?

            @inline(__always)
            func lowerASCII(_ b: UInt8) -> UInt8 {
                (b >= 0x41 && b <= 0x5A) ? (b &+ 0x20) : b
            }

            @inline(__always)
            func keysEqualIgnoreCase(_ s1: Int, _ s2: Int, _ count: Int) -> Bool {
                for k in 0..<count {
                    if lowerASCII(buf[s1 &+ k]) != lowerASCII(buf[s2 &+ k]) { return false }
                }
                return true
            }

            @inline(__always)
            func keyMatchesLowerLiteral(_ start: Int, _ count: Int, _ literal: StaticString) -> Bool {
                guard count == literal.utf8CodeUnitCount else { return false }
                let lit = literal.utf8Start
                for k in 0..<count {
                    if lowerASCII(buf[start &+ k]) != lit[k] { return false }
                }
                return true
            }

            func makeLowerKey(_ start: Int, _ count: Int) -> String {
                var bytes = [UInt8](repeating: 0, count: count)
                for k in 0..<count {
                    bytes[k] = lowerASCII(buf[start &+ k])
                }
                return String(decoding: bytes, as: UTF8.self)
            }

            while index < len {
                let count = Int(buf[index])
                index &+= 1
                guard count > 0, count <= len &- index else { throw LocalDiscoveryError.malformedRecord }
                let entryStart = index
                let entryEnd = index &+ count
                index = entryEnd

                // Find '=' (0x3D) while validating key bytes in one pass.
                var sep = entryStart
                while sep < entryEnd {
                    let b = buf[sep]
                    if b == 0x3D { break }
                    guard b >= 0x20, b <= 0x7E else { throw LocalDiscoveryError.malformedRecord }
                    sep &+= 1
                }
                let keyLen = sep &- entryStart
                guard keyLen > 0 else { throw LocalDiscoveryError.malformedRecord }

                // Duplicate key check (RFC 6763 case-insensitive ASCII).
                if overflowKeys != nil {
                    guard overflowKeys!.insert(makeLowerKey(entryStart, keyLen)).inserted else {
                        throw LocalDiscoveryError.malformedRecord
                    }
                } else {
                    let duplicate: Bool = withUnsafeMutablePointer(to: &inlineRanges) { ptr in
                        let base = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: (Int, Int).self)
                        for prev in 0..<inlineCount {
                            let (pStart, pLen) = base[prev]
                            if pLen == keyLen && keysEqualIgnoreCase(pStart, entryStart, keyLen) {
                                return true
                            }
                        }
                        if inlineCount < 16 {
                            base[inlineCount] = (entryStart, keyLen)
                            inlineCount &+= 1
                        } else {
                            var set = Set<String>(minimumCapacity: 32)
                            for prev in 0..<16 {
                                let (pStart, pLen) = base[prev]
                                set.insert(makeLowerKey(pStart, pLen))
                            }
                            if !set.insert(makeLowerKey(entryStart, keyLen)).inserted {
                                return true
                            }
                            overflowKeys = set
                        }
                        return false
                    }
                    if duplicate { throw LocalDiscoveryError.malformedRecord }
                }

                let valStart = sep < entryEnd ? (sep &+ 1) : entryEnd
                let valLen = entryEnd &- valStart

                if keyLen == 7, keyMatchesLowerLiteral(entryStart, 7, "txtvers") {
                    guard valLen == 1, buf[valStart] == 0x31 else { throw LocalDiscoveryError.malformedRecord }
                    sawTxtVers = true
                } else if keyLen == 2, keyMatchesLowerLiteral(entryStart, 2, "pv") {
                    pvStart = valStart
                    pvLen = valLen
                }
            }

            guard sawTxtVers, pvStart >= 0, pvLen >= 3 else { throw LocalDiscoveryError.malformedRecord }

            // Parse strict canonical `<major>.<minor>` (no leading zeros, 1...65535 and 0...65535).
            let pvEnd = pvStart &+ pvLen
            var p = pvStart

            func parseCanonicalUInt16(stopAtDot: Bool) -> Int? {
                guard p < pvEnd else { return nil }
                let d0 = buf[p]
                guard d0 >= 0x30, d0 <= 0x39 else { return nil }
                p &+= 1
                var value = Int(d0 &- 0x30)
                if d0 == 0x30 {
                    // Reject leading zeros such as "01".
                    if stopAtDot {
                        guard p < pvEnd, buf[p] == 0x2E else { return nil }
                    } else {
                        guard p == pvEnd else { return nil }
                    }
                    return 0
                }
                while p < pvEnd {
                    let b = buf[p]
                    if b == 0x2E {
                        return stopAtDot ? value : nil
                    }
                    guard b >= 0x30, b <= 0x39 else { return nil }
                    value = value &* 10 &+ Int(b &- 0x30)
                    if value > 65535 { return nil }
                    p &+= 1
                }
                return stopAtDot ? nil : value
            }

            guard let major = parseCanonicalUInt16(stopAtDot: true),
                  p < pvEnd, buf[p] == 0x2E else {
                throw LocalDiscoveryError.malformedRecord
            }
            p &+= 1
            guard let minor = parseCanonicalUInt16(stopAtDot: false),
                  p == pvEnd,
                  (1...65535).contains(major), (0...65535).contains(minor) else {
                throw LocalDiscoveryError.malformedRecord
            }
            return (major, minor)
        }
        self.major = parsed.0
        self.minor = parsed.1
    }
}

public struct LocalServiceIdentity: Hashable, Sendable {
    public let name: String
    public let type: String
    public let domain: String

    public init(name: String, type: String, domain: String) throws {
        var type = type.lowercased()
        if type.hasSuffix(".") { type.removeLast() }
        guard type == "_rctl._tcp", domain.lowercased() == "local.",
              !name.isEmpty, name.utf8.count <= 63,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw LocalDiscoveryError.malformedRecord
        }
        self.name = name; self.type = "_rctl._tcp"; self.domain = "local."
    }
}

public struct ResolvedLocalDevice: Equatable, Sendable {
    public let address: LocalDeviceAddress
    public let record: LocalDiscoveryRecord
    public let interfaceIndex: UInt32
}
