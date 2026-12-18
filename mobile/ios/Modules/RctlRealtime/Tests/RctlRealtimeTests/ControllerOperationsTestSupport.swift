@preconcurrency import Foundation
@testable import RctlRealtime
import RctlProtocol

/// An in-memory `controller-operations` peer. Records every request and
/// answers through `respond`, synchronously or later from the test.
final class FakeOperationsPeer: ControllerOperationsTransport, @unchecked Sendable {
    struct Request {
        let id: UInt64
        let op: String
        let args: [String: Any]
        let raw: Data
    }

    private let lock = NSLock()
    private var recorded: [Request] = []
    var sendResult: ControllerOperationsSendResult = .sent
    /// Answers a request as it is sent; nil leaves it pending.
    var responder: (@Sendable (Request) -> String?)?
    weak var client: ControllerOperationsClient?

    var requests: [Request] {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }

    func sendControllerOperation(_ request: Data) -> ControllerOperationsSendResult {
        lock.lock()
        let result = sendResult
        guard result == .sent,
              let object = try? JSONSerialization.jsonObject(with: request) as? [String: Any],
              let id = (object["id"] as? NSNumber)?.uint64Value,
              let op = object["op"] as? String,
              let args = object["args"] as? [String: Any] else {
            lock.unlock()
            return result
        }
        let entry = Request(id: id, op: op, args: args, raw: request)
        recorded.append(entry)
        let responder = responder
        lock.unlock()
        if let reply = responder?(entry) { client?.receive(Data(reply.utf8)) }
        return .sent
    }

    func reply(_ json: String) {
        client?.receive(Data(json.utf8))
    }

    func reply(to request: Request, result: String) {
        reply(#"{"id":\#(request.id),"result":\#(result)}"#)
    }

    func reply(to request: Request, error: String) {
        reply(#"{"id":\#(request.id),"error":"\#(error)"}"#)
    }

    /// Waits until `count` requests were sent.
    func waitForRequests(_ count: Int, timeout: TimeInterval = 2) async throws -> [Request] {
        let deadline = Date().addingTimeInterval(timeout)
        while requests.count < count {
            guard Date() < deadline else { throw WaitTimeout() }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        return requests
    }

    struct WaitTimeout: Error {}
}

/// A clock tests advance by hand.
final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval = 1_000

    var now: TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock(); value += seconds; lock.unlock()
    }
}

func makeOperationsClient(limits: ControllerOperationsClient.Limits = .init(),
                          clock: ManualClock? = nil,
                          responder: (@Sendable (FakeOperationsPeer.Request) -> String?)? = nil)
    -> (ControllerOperationsClient, FakeOperationsPeer) {
    let peer = FakeOperationsPeer()
    peer.responder = responder
    let client: ControllerOperationsClient
    if let clock {
        client = ControllerOperationsClient(transport: peer, limits: limits, now: { clock.now })
    } else {
        client = ControllerOperationsClient(transport: peer, limits: limits)
    }
    peer.client = client
    return (client, peer)
}

enum ProtocolFixtures {
    static func root() throws -> URL {
        var root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: root.appendingPathComponent("protocol/controller-operations.json").path) {
            let parent = root.deletingLastPathComponent()
            guard parent != root else { throw CocoaError(.fileNoSuchFile) }
            root = parent
        }
        return root.appendingPathComponent("protocol", isDirectory: true)
    }

    static func data(_ relative: String) throws -> Data {
        try Data(contentsOf: root().appendingPathComponent(relative))
    }

    static func string(_ relative: String) throws -> String {
        String(decoding: try data(relative), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Converts fixture JSON (`Any`) into request arguments.
func operationValue(_ any: Any) -> ControllerOperationValue {
    switch any {
    case let number as NSNumber:
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return .bool(number.boolValue) }
        if CFNumberIsFloatType(number) { return .number(number.doubleValue) }
        return .integer(number.int64Value)
    case let string as String: return .string(string)
    case let array as [Any]: return .array(array.map(operationValue))
    case let object as [String: Any]: return .object(object.mapValues(operationValue))
    default: return .null
    }
}
