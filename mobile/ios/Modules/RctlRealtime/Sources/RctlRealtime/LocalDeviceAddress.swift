import Darwin
import Foundation

public struct LocalDeviceAddress: Codable, Equatable, Hashable, Sendable {
    public let host: String
    public let port: Int

    public init(_ input: String) throws {
        if let fast = Self.parseFastPrivateIPv4(input) {
            self.host = fast.host
            self.port = fast.port
            return
        }
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 256, !text.contains("%"),
              !text.hasSuffix(":"), !text.hasSuffix(":/"),
              let components = URLComponents(string: text.contains("://") ? text : "http://" + text),
              components.scheme == "http", components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.path.isEmpty || components.path == "/",
              let rawHost = components.host else { throw LocalConnectionError.invalidAddress }
        let host = rawHost.hasPrefix("[") && rawHost.hasSuffix("]")
            ? String(rawHost.dropFirst().dropLast()) : rawHost
        let port = components.port ?? 8080
        guard (1...65535).contains(port) else { throw LocalConnectionError.invalidAddress }
        var ipv4 = in_addr()
        var ipv6 = in6_addr()
        let canonicalHost: String
        if inet_pton(AF_INET, host, &ipv4) == 1 {
            let valid = withUnsafeBytes(of: ipv4) { bytes -> Bool in
                Self.isRFC1918(bytes[0], bytes[1])
            }
            guard valid else { throw LocalConnectionError.invalidAddress }
            canonicalHost = try Self.formatAddress(family: AF_INET, addr: &ipv4)
            guard canonicalHost == host else { throw LocalConnectionError.invalidAddress }
        } else if inet_pton(AF_INET6, host, &ipv6) == 1 {
            let valid = withUnsafeBytes(of: ipv6) { bytes -> Bool in
                bytes[0] & 0xfe == 0xfc
            }
            guard valid else { throw LocalConnectionError.invalidAddress }
            canonicalHost = try Self.formatAddress(family: AF_INET6, addr: &ipv6)
        } else {
            throw LocalConnectionError.invalidAddress
        }
        self.host = canonicalHost
        self.port = port
    }

    /// Constructs directly from a DNS-resolved AF_INET `in_addr` and port without
    /// a `URLComponents` / `inet_pton` round-trip.
    init?(ipv4: in_addr, port: UInt16) {
        guard port != 0 else { return nil }
        var addr = ipv4
        let isPrivate = withUnsafeBytes(of: addr) { bytes in
            Self.isRFC1918(bytes[0], bytes[1])
        }
        guard isPrivate, let formatted = try? Self.formatAddress(family: AF_INET, addr: &addr) else {
            return nil
        }
        self.host = formatted
        self.port = Int(port)
    }

    @inline(__always)
    private static func isRFC1918(_ b0: UInt8, _ b1: UInt8) -> Bool {
        b0 == 10 || (b0 == 172 && (16...31).contains(b1)) || (b0 == 192 && b1 == 168)
    }

    private static func formatAddress<T>(family: Int32, addr: inout T) throws -> String {
        // INET6_ADDRSTRLEN is 46; 64-byte stack buffer avoids heap allocation.
        var stack: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0, 0, 0, 0, 0)
        return try withUnsafeBytes(of: &addr) { addrBytes in
            try withUnsafeMutableBytes(of: &stack) { outBytes in
                let cBuf = outBytes.baseAddress!.assumingMemoryBound(to: CChar.self)
                guard inet_ntop(family, addrBytes.baseAddress, cBuf, socklen_t(outBytes.count)) != nil else {
                    throw LocalConnectionError.invalidAddress
                }
                return String(cString: cBuf)
            }
        }
    }

    /// Fast strict parser for `[http://]<canonical-rfc1918-ipv4>[:<port>][/]`.
    /// Returns `nil` for IPv6, non-ASCII, or any non-canonical form so the caller
    /// handles IPv6 ULA and all error rejections identically via `URLComponents`.
    private static func parseFastPrivateIPv4(_ input: String) -> (host: String, port: Int)? {
        var copy = input
        return copy.withUTF8 { utf8 in
            let total = utf8.count
            guard total > 0, total <= 256 else { return nil }

            var start = 0
            var end = total
            while start < end {
                let b = utf8[start]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { start &+= 1 }
                else if b >= 0x80 { return nil }
                else { break }
            }
            while end > start {
                let b = utf8[end &- 1]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { end &-= 1 }
                else if b >= 0x80 { return nil }
                else { break }
            }
            guard start < end else { return nil }

            // Optional "http://" prefix (exact lowercase; uppercase falls back).
            if end &- start >= 7,
               utf8[start] == 0x68, utf8[start &+ 1] == 0x74, utf8[start &+ 2] == 0x74,
               utf8[start &+ 3] == 0x70, utf8[start &+ 4] == 0x3A, utf8[start &+ 5] == 0x2F,
               utf8[start &+ 6] == 0x2F {
                start &+= 7
            }

            // Optional trailing '/'
            if end > start, utf8[end &- 1] == 0x2F {
                end &-= 1
            }
            guard start < end else { return nil }

            // Fast bracketed IPv6 ULA path: `[<ipv6>][:<port>]`
            if utf8[start] == 0x5B { // '['
                var close = start &+ 1
                while close < end && utf8[close] != 0x5D {
                    let b = utf8[close]
                    // Reject '%' (zone IDs), whitespace, or control chars immediately.
                    guard b != 0x25, b > 0x20, b < 0x7F else { return nil }
                    close &+= 1
                }
                guard close < end, utf8[close] == 0x5D else { return nil }
                let hostStart = start &+ 1
                let hostLen = close &- hostStart
                guard hostLen >= 2, hostLen < Int(INET6_ADDRSTRLEN) else { return nil }

                var port = 8080
                var p = close &+ 1
                if p < end {
                    guard utf8[p] == 0x3A else { return nil } // ':'
                    p &+= 1
                    guard p < end else { return nil }
                    let d0 = utf8[p]
                    guard d0 >= 0x31, d0 <= 0x39 else { return nil }
                    var parsedPort = Int(d0 &- 0x30)
                    p &+= 1
                    while p < end {
                        let b = utf8[p]
                        guard b >= 0x30, b <= 0x39 else { return nil }
                        parsedPort = parsedPort &* 10 &+ Int(b &- 0x30)
                        if parsedPort > 65535 { return nil }
                        p &+= 1
                    }
                    port = parsedPort
                }

                // Stack-copy null-terminated host string for inet_pton(AF_INET6).
                var hostStack: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0, 0, 0, 0, 0)
                var ipv6 = in6_addr()
                let parsedOK = withUnsafeMutableBytes(of: &hostStack) { rawBuf -> Bool in
                    let dst = rawBuf.baseAddress!.assumingMemoryBound(to: UInt8.self)
                    dst.update(from: utf8.baseAddress!.advanced(by: hostStart), count: hostLen)
                    dst[hostLen] = 0
                    return inet_pton(AF_INET6, UnsafeRawPointer(dst).assumingMemoryBound(to: CChar.self), &ipv6) == 1
                }
                guard parsedOK else { return nil }
                let isULA = withUnsafeBytes(of: ipv6) { bytes in
                    bytes[0] & 0xfe == 0xfc
                }
                guard isULA, let canonical = try? formatAddress(family: AF_INET6, addr: &ipv6) else { return nil }
                return (canonical, port)
            }

            let hostStart = start
            var p = start
            var octets: (UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 0)

            @inline(__always)
            func parseOctet(expectDot: Bool) -> UInt8? {
                guard p < end else { return nil }
                let d0 = utf8[p]
                guard d0 >= 0x30, d0 <= 0x39 else { return nil }
                p &+= 1
                var value = Int(d0 &- 0x30)
                if d0 == 0x30 {
                    // Reject leading zeros (e.g. 002)
                    if p < end, utf8[p] >= 0x30, utf8[p] <= 0x39 { return nil }
                } else {
                    while p < end {
                        let b = utf8[p]
                        if b >= 0x30 && b <= 0x39 {
                            value = value &* 10 &+ Int(b &- 0x30)
                            if value > 255 { return nil }
                            p &+= 1
                        } else {
                            break
                        }
                    }
                }
                if expectDot {
                    guard p < end, utf8[p] == 0x2E else { return nil }
                    p &+= 1
                }
                return UInt8(value)
            }

            guard let o0 = parseOctet(expectDot: true),
                  let o1 = parseOctet(expectDot: true),
                  let o2 = parseOctet(expectDot: true),
                  let o3 = parseOctet(expectDot: false) else {
                return nil
            }
            octets = (o0, o1, o2, o3)
            _ = octets
            guard isRFC1918(o0, o1) else { return nil }
            let hostEnd = p

            var port = 8080
            if p < end {
                guard utf8[p] == 0x3A else { return nil } // ':'
                p &+= 1
                guard p < end else { return nil }
                let d0 = utf8[p]
                guard d0 >= 0x31, d0 <= 0x39 else { return nil } // 1...9 (reject 0 or leading zero)
                var parsedPort = Int(d0 &- 0x30)
                p &+= 1
                while p < end {
                    let b = utf8[p]
                    guard b >= 0x30, b <= 0x39 else { return nil }
                    parsedPort = parsedPort &* 10 &+ Int(b &- 0x30)
                    if parsedPort > 65535 { return nil }
                    p &+= 1
                }
                port = parsedPort
            }

            let host: String
            if hostStart == 0 && hostEnd == total {
                host = input
            } else {
                let slice = UnsafeBufferPointer(start: utf8.baseAddress!.advanced(by: hostStart), count: hostEnd &- hostStart)
                host = String(decoding: slice, as: UTF8.self)
            }
            return (host, port)
        }
    }

    public var displayAddress: String { "\(host.contains(":") ? "[\(host)]" : host):\(port)" }

    public var capabilitiesURL: URL { URL(string: "http://\(displayAddress)/v1/capabilities")! }

    public func signalingRequest(camera: Bool = false) -> URLRequest {
        var request = URLRequest(url: URL(string: "ws://\(displayAddress)/ws/signal\(camera ? "?media=camera" : "")")!)
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 15
        return request
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        try self.init(container.decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(displayAddress)
    }
}

public enum LocalConnectionError: LocalizedError, Equatable, Sendable {
    case invalidAddress
    case redirect
    case responseTooLarge
    case invalidResponse
    case http(Int)
    case incompatibleProtocol
    case unsupportedMedia

    public var errorDescription: String? {
        switch self {
        case .invalidAddress:
            "Enter a private IPv4 address or a bracketed IPv6 ULA address, with an optional port. Hostnames and link-local IPv6 are not supported yet."
        case .redirect: "The local device redirected the connection. Check its address."
        case .responseTooLarge: "The local device returned an oversized response."
        case .invalidResponse: "This address did not return valid rctl device capabilities."
        case .http(let status): "The local device returned HTTP \(status)."
        case .incompatibleProtocol: "Update the controller or rctl device: their protocol versions are incompatible."
        case .unsupportedMedia: "This rctl device does not support the selected video source."
        }
    }
}
