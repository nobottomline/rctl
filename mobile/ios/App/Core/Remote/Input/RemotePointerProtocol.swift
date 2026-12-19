import Foundation

/// HID mouse buttons as the pointer channel's `buttons` mask expects them
/// (protocol/datachannel/pointer-v1.md): bit 0 left, bit 1 right, bit 2 middle.
enum RemotePointerButton: Int, CaseIterable, Sendable {
    case left = 1
    case right = 2
    case middle = 4
}

/// Requests on the optional `pointer` / `pointer-motion` DataChannels.
/// Deltas are relative mouse movement, never screen coordinates.
enum RemotePointerRequest: Equatable, Sendable {
    case acquire(owner: String)
    case state(owner: String, sequence: UInt32, buttons: Int, dx: Double, dy: Double, wheel: Double)
    case move(owner: String, sequence: UInt32, dx: Double, dy: Double, wheel: Double)
    case release(owner: String)

    static let maximumDelta: Double = 2048
    static let maximumWheel: Double = 120
    static let maximumBytes = 1024

    var action: String {
        switch self {
        case .acquire: "acquire"
        case .state: "state"
        case .move: "move"
        case .release: "release"
        }
    }

    /// Compact UTF-8 JSON with a fixed key order and bounded number text, so
    /// requests are deterministic and always below the 1024-byte limit.
    func encoded(id: UInt32) -> Data {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(128)
        bytes.append(contentsOf: "{\"id\":".utf8)
        Self.appendUInt32(id, to: &bytes)
        switch self {
        case let .acquire(owner):
            bytes.append(contentsOf: ",\"action\":\"acquire\",\"owner\":\"".utf8)
            bytes.append(contentsOf: owner.utf8)
            bytes.append(0x22)
        case let .release(owner):
            bytes.append(contentsOf: ",\"action\":\"release\",\"owner\":\"".utf8)
            bytes.append(contentsOf: owner.utf8)
            bytes.append(0x22)
        case let .state(owner, sequence, buttons, dx, dy, wheel):
            bytes.append(contentsOf: ",\"action\":\"state\",\"owner\":\"".utf8)
            bytes.append(contentsOf: owner.utf8)
            bytes.append(contentsOf: "\",\"sequence\":".utf8)
            Self.appendUInt32(sequence, to: &bytes)
            bytes.append(contentsOf: ",\"buttons\":".utf8)
            Self.appendUnsignedInt(min(max(buttons, 0), 31), to: &bytes)
            Self.appendDeltas(dx: dx, dy: dy, wheel: wheel, to: &bytes)
        case let .move(owner, sequence, dx, dy, wheel):
            bytes.append(contentsOf: ",\"action\":\"move\",\"owner\":\"".utf8)
            bytes.append(contentsOf: owner.utf8)
            bytes.append(contentsOf: "\",\"sequence\":".utf8)
            Self.appendUInt32(sequence, to: &bytes)
            Self.appendDeltas(dx: dx, dy: dy, wheel: wheel, to: &bytes)
        }
        bytes.append(0x7D) // '}'
        return Data(bytes)
    }

    private static func appendDeltas(dx: Double, dy: Double, wheel: Double, to bytes: inout [UInt8]) {
        bytes.append(contentsOf: ",\"dx\":".utf8)
        appendNumber(dx, limit: maximumDelta, to: &bytes)
        bytes.append(contentsOf: ",\"dy\":".utf8)
        appendNumber(dy, limit: maximumDelta, to: &bytes)
        bytes.append(contentsOf: ",\"wheel\":".utf8)
        appendNumber(wheel, limit: maximumWheel, to: &bytes)
    }

    private static func appendUInt32(_ value: UInt32, to bytes: inout [UInt8]) {
        appendUnsignedInt(Int(value), to: &bytes)
    }

    private static func appendUnsignedInt(_ value: Int, to bytes: inout [UInt8]) {
        if value < 10 {
            bytes.append(0x30 &+ UInt8(value))
            return
        }
        var digits: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        var count = 0
        var n = value
        withUnsafeMutableBytes(of: &digits) { raw in
            let ptr = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            while n > 0 {
                ptr[count] = 0x30 &+ UInt8(n % 10)
                n /= 10
                count &+= 1
            }
            var i = count &- 1
            while i >= 0 {
                bytes.append(ptr[i])
                i &-= 1
            }
        }
    }

    private static func appendNumber(_ value: Double, limit: Double, to bytes: inout [UInt8]) {
        guard value.isFinite else {
            bytes.append(0x30)
            return
        }
        let clamped = min(max(value, -limit), limit)
        let scaled = Int((clamped * 1000).rounded())
        if scaled == 0 {
            bytes.append(0x30)
            return
        }
        let mag: Int
        if scaled < 0 {
            bytes.append(0x2D) // '-'
            mag = -scaled
        } else {
            mag = scaled
        }
        appendUnsignedInt(mag / 1000, to: &bytes)
        let fraction = mag % 1000
        guard fraction != 0 else { return }
        bytes.append(0x2E) // '.'
        let d0 = fraction / 100
        let rem = fraction % 100
        let d1 = rem / 10
        let d2 = rem % 10
        bytes.append(0x30 &+ UInt8(d0))
        if d1 != 0 || d2 != 0 {
            bytes.append(0x30 &+ UInt8(d1))
            if d2 != 0 {
                bytes.append(0x30 &+ UInt8(d2))
            }
        }
    }

    /// Clamped to the schema range, at most three decimals, no exponent.
    static func number(_ value: Double, limit: Double) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(12)
        appendNumber(value, limit: limit, to: &bytes)
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// A reply on the reliable `pointer` channel.
enum RemotePointerReply: Equatable, Sendable {
    case success(id: UInt32, active: Bool, sequence: Int)
    case failure(id: UInt32, code: String)

    static let maximumBytes = 2048

    var id: UInt32 {
        switch self {
        case let .success(id, _, _), let .failure(id, _): id
        }
    }

    /// Nil for anything that is not a well-formed reply. A malformed message
    /// never acknowledges an input.
    static func parse(_ data: Data) -> RemotePointerReply? {
        guard !data.isEmpty, data.count <= maximumBytes,
              let object = try? JSONSerialization.jsonObject(with: data),
              let value = object as? [String: Any],
              let id = integer(value["id"]), id >= 0, id <= Int(UInt32.max) else { return nil }
        if let error = value["error"] as? String {
            let code = String(error.prefix(64))
            return .failure(id: UInt32(id), code: code)
        }
        guard boolean(value["ok"]) == true,
              integer(value["pointer_version"]) == 1,
              integer(value["lease_ms"]) == 1500,
              let active = boolean(value["active"]),
              let sequence = integer(value["sequence"]), sequence >= 0 else {
            return .failure(id: UInt32(id), code: "invalid_pointer_response")
        }
        return .success(id: UInt32(id), active: active, sequence: sequence)
    }

    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, !isBoolean(number) else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double == double.rounded(), abs(double) <= 9_007_199_254_740_991 else { return nil }
        return Int(double)
    }

    private static func boolean(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, isBoolean(number) else { return nil }
        return number.boolValue
    }

    private static func isBoolean(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }
}

extension RemotePointerReply {
    /// Plain words for a device error code.
    static func message(for code: String) -> String {
        switch code {
        case "pointer_busy": "The mouse is in use by another controller."
        case "pointer_not_owned": "The device ended the mouse session."
        case "hardware_pointer_unavailable": "The device cannot create a virtual mouse."
        case "pointer_dispatch_failed": "The device could not deliver mouse input."
        case "pointer_overloaded", "pointer_request_expired", "pointer_device_timeout", "timeout":
            "The device did not answer in time."
        case "connection_lost": "The mouse connection closed."
        case "too_slow": "The mouse connection is too slow."
        case "unavailable": "Mouse channels are not available on this connection."
        case "buffer": "Mouse input exceeded the safe buffer."
        default: "The device refused mouse input."
        }
    }
}
