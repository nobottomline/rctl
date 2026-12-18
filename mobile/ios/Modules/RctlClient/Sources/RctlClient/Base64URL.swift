import Foundation

enum Base64URL {
    private static let encodeTable: StaticString = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"

    private static let decodeTable: [UInt8] = {
        var table = [UInt8](repeating: 0xFF, count: 128)
        for i in 0..<26 {
            table[Int(0x41 + i)] = UInt8(i)      // A-Z
            table[Int(0x61 + i)] = UInt8(26 + i) // a-z
        }
        for i in 0..<10 {
            table[Int(0x30 + i)] = UInt8(52 + i) // 0-9
        }
        table[Int(0x2D)] = 62 // '-'
        table[Int(0x2B)] = 62 // '+'
        table[Int(0x5F)] = 63 // '_'
        table[Int(0x2F)] = 63 // '/'
        return table
    }()

    static func encode<Bytes: ContiguousBytes>(_ bytes: Bytes) -> String {
        bytes.withUnsafeBytes { raw in
            encodeBuffer(raw)
        }
    }

    static func encodeBuffer(_ raw: UnsafeRawBufferPointer) -> String {
        let count = raw.count
        guard count > 0, let src = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
            return ""
        }
        let fullTriples = count / 3
        let rem = count &- fullTriples &* 3
        let outLen = fullTriples &* 4 &+ (rem == 0 ? 0 : (rem &+ 1))

        @inline(__always)
        func write(to dst: UnsafeMutablePointer<UInt8>) {
            let table = encodeTable.utf8Start
            var si = 0
            var di = 0
            let limit = fullTriples &* 3
            while si < limit {
                let b0 = Int(src[si])
                let b1 = Int(src[si &+ 1])
                let b2 = Int(src[si &+ 2])
                dst[di]      = table[b0 >> 2]
                dst[di &+ 1] = table[((b0 & 0x03) << 4) | (b1 >> 4)]
                dst[di &+ 2] = table[((b1 & 0x0F) << 2) | (b2 >> 6)]
                dst[di &+ 3] = table[b2 & 0x3F]
                si &+= 3
                di &+= 4
            }
            if rem == 1 {
                let b0 = Int(src[si])
                dst[di]      = table[b0 >> 2]
                dst[di &+ 1] = table[(b0 & 0x03) << 4]
            } else if rem == 2 {
                let b0 = Int(src[si])
                let b1 = Int(src[si &+ 1])
                dst[di]      = table[b0 >> 2]
                dst[di &+ 1] = table[((b0 & 0x03) << 4) | (b1 >> 4)]
                dst[di &+ 2] = table[(b1 & 0x0F) << 2]
            }
        }

        if outLen <= 128 {
            // Stack buffer covers SHA-256 digests (43B), nonces (32B), P-256 DER signatures (~96B),
            // and SPKI public keys (122B) with zero temporary heap allocation.
            var stack: (
                UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
                UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64
            ) = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
            return withUnsafeMutableBytes(of: &stack) { buf in
                let dst = buf.baseAddress!.assumingMemoryBound(to: UInt8.self)
                write(to: dst)
                return String(decoding: UnsafeBufferPointer(start: dst, count: outLen), as: UTF8.self)
            }
        }

        var output = [UInt8](repeating: 0, count: outLen)
        output.withUnsafeMutableBufferPointer { buf in
            write(to: buf.baseAddress!)
        }
        return String(decoding: output, as: UTF8.self)
    }

    static func decode(_ string: String) -> Data? {
        var copy = string
        return copy.withUTF8 { utf8 in
            let total = utf8.count
            if total == 0 { return Data() }

            // Strip up to 2 trailing '=' padding chars (if present, total must be a multiple of 4).
            var effectiveLen = total
            if utf8[total &- 1] == 0x3D {
                guard total & 3 == 0 else { return nil }
                effectiveLen &-= 1
                if effectiveLen > 0, utf8[effectiveLen &- 1] == 0x3D {
                    effectiveLen &-= 1
                }
            }
            let rem = effectiveLen & 3
            guard rem != 1 else { return nil }

            let fullQuads = effectiveLen >> 2
            let outLen = fullQuads &* 3 &+ (rem == 0 ? 0 : (rem &- 1))
            var data = Data(count: outLen)

            let valid: Bool = data.withUnsafeMutableBytes { outRaw in
                guard let dst = outRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    return outLen == 0
                }
                let table = decodeTable
                var si = 0
                var di = 0
                let limit = fullQuads &* 4
                while si < limit {
                    let c0 = utf8[si]
                    let c1 = utf8[si &+ 1]
                    let c2 = utf8[si &+ 2]
                    let c3 = utf8[si &+ 3]
                    if (c0 | c1 | c2 | c3) >= 0x80 { return false }
                    let v0 = table[Int(c0)]
                    let v1 = table[Int(c1)]
                    let v2 = table[Int(c2)]
                    let v3 = table[Int(c3)]
                    if (v0 | v1 | v2 | v3) == 0xFF { return false }
                    dst[di]      = (v0 << 2) | (v1 >> 4)
                    dst[di &+ 1] = (v1 << 4) | (v2 >> 2)
                    dst[di &+ 2] = (v2 << 6) | v3
                    si &+= 4
                    di &+= 3
                }
                if rem == 2 {
                    let c0 = utf8[si]
                    let c1 = utf8[si &+ 1]
                    if (c0 | c1) >= 0x80 { return false }
                    let v0 = table[Int(c0)]
                    let v1 = table[Int(c1)]
                    if (v0 | v1) == 0xFF { return false }
                    dst[di] = (v0 << 2) | (v1 >> 4)
                } else if rem == 3 {
                    let c0 = utf8[si]
                    let c1 = utf8[si &+ 1]
                    let c2 = utf8[si &+ 2]
                    if (c0 | c1 | c2) >= 0x80 { return false }
                    let v0 = table[Int(c0)]
                    let v1 = table[Int(c1)]
                    let v2 = table[Int(c2)]
                    if (v0 | v1 | v2) == 0xFF { return false }
                    dst[di]      = (v0 << 2) | (v1 >> 4)
                    dst[di &+ 1] = (v1 << 4) | (v2 >> 2)
                }
                return true
            }
            return valid ? data : nil
        }
    }
}

extension Data {
    var base64URLEncodedString: String {
        Base64URL.encode(self)
    }

    init?(base64URLString: String) {
        guard let decoded = Base64URL.decode(base64URLString) else { return nil }
        self = decoded
    }
}
