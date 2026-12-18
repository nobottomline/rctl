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
        var text = "{\"id\":\(id),\"action\":\"\(action)\""
        switch self {
        case let .acquire(owner), let .release(owner):
            text += ",\"owner\":\"\(owner)\""
        case let .state(owner, sequence, buttons, dx, dy, wheel):
            text += ",\"owner\":\"\(owner)\",\"sequence\":\(sequence),\"buttons\":\(min(max(buttons, 0), 31))"
            text += Self.deltas(dx: dx, dy: dy, wheel: wheel)
        case let .move(owner, sequence, dx, dy, wheel):
            text += ",\"owner\":\"\(owner)\",\"sequence\":\(sequence)"
            text += Self.deltas(dx: dx, dy: dy, wheel: wheel)
        }
        return Data((text + "}").utf8)
    }

    private static func deltas(dx: Double, dy: Double, wheel: Double) -> String {
        ",\"dx\":\(number(dx, limit: maximumDelta)),\"dy\":\(number(dy, limit: maximumDelta)),\"wheel\":\(number(wheel, limit: maximumWheel))"
    }

    /// Clamped to the schema range, at most three decimals, no exponent.
    static func number(_ value: Double, limit: Double) -> String {
        guard value.isFinite else { return "0" }
        let clamped = min(max(value, -limit), limit)
        let thousandths = (clamped * 1000).rounded()
        if thousandths == 0 { return "0" }
        let whole = Int(thousandths) / 1000
        let fraction = abs(Int(thousandths)) % 1000
        let sign = thousandths < 0 && whole == 0 ? "-" : ""
        guard fraction != 0 else { return "\(sign)\(whole)" }
        var digits = String(format: "%03d", fraction)
        while digits.hasSuffix("0") { digits.removeLast() }
        return "\(sign)\(whole).\(digits)"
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
