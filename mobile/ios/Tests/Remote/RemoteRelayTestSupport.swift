import Foundation
import RctlProtocol
import RctlRealtime
@testable import Rctl

/// An in-memory device behind `controller-operations` for relay service
/// tests. Records requests; `responder` answers each one with the JSON of
/// its `result` (or `error:<code>`), or nil to leave it pending.
final class RemoteFakeOperationsPeer: ControllerOperationsTransport, @unchecked Sendable {
    struct Request {
        let id: UInt64
        let op: String
        let args: [String: Any]
    }

    private let lock = NSLock()
    private var recorded: [Request] = []
    var responder: (@Sendable (Request) -> String?)?
    weak var client: ControllerOperationsClient?

    static func makeClient(_ responder: (@Sendable (Request) -> String?)? = nil)
        -> (client: ControllerOperationsClient, peer: RemoteFakeOperationsPeer) {
        let peer = RemoteFakeOperationsPeer()
        peer.responder = responder
        let client = ControllerOperationsClient(transport: peer)
        peer.client = client
        return (client, peer)
    }

    var requests: [Request] {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }

    var operations: [String] { requests.map(\.op) }

    func sendControllerOperation(_ request: Data) -> ControllerOperationsSendResult {
        guard let object = try? JSONSerialization.jsonObject(with: request) as? [String: Any],
              let id = (object["id"] as? NSNumber)?.uint64Value,
              let op = object["op"] as? String,
              let args = object["args"] as? [String: Any] else { return .closed }
        let entry = Request(id: id, op: op, args: args)
        lock.lock()
        recorded.append(entry)
        let responder = responder
        lock.unlock()
        if let answer = responder?(entry) {
            let reply = answer.hasPrefix("error:")
                ? #"{"id":\#(id),"error":"\#(answer.dropFirst(6))"}"#
                : #"{"id":\#(id),"result":\#(answer)}"#
            client?.receive(Data(reply.utf8))
        }
        return .sent
    }

    @discardableResult
    func waitForRequests(_ count: Int, timeout: TimeInterval = 2) async throws -> [Request] {
        let deadline = Date().addingTimeInterval(timeout)
        while requests.count < count {
            guard Date() < deadline else { throw CocoaError(.userCancelled) }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        return requests
    }
}

enum RemoteRelayTestContext {
    /// Every scope the operations table uses.
    static let allScopes: Set<String> = Set(ControllerOperationsContract.operations.compactMap(\.scope))
        .union(ControllerOperationsContract.kindScopes.values.flatMap(\.values))

    static let features: Set<String> = [
        "screen.webrtc", "camera.live", "audio.playback", "audio.room_mic", "audio.virtual_mic",
        ControllerOperationsContract.operationsFeature,
    ]

    /// `operationsChannelOpen: false` models an older device whose camera
    /// peer carries no operations channel.
    /// `controllerIdentity: true` models a relay and device that both
    /// advertise controller identity (recordings shared across peers).
    static func relay(scopes: Set<String> = allScopes,
                      showsCamera: Bool = false,
                      operationsChannelOpen: Bool = true,
                      controllerIdentity: Bool = false) -> RemoteFeatureContext {
        var channels: [String: RctlRealtimeChannelState] = [
            "control": .open, "audio": .open, "room-mic": .open, "mic-in": .open, "state": .open,
        ]
        if operationsChannelOpen { channels[ControllerOperationsContract.operationsChannel] = .open }
        let identity: Set<String> = controllerIdentity ? [RemoteFeatureContext.controllerIdentityFeature] : []
        return RemoteFeatureContext(
            isLocal: false, scopes: scopes, deviceFeatures: features.union(identity),
            channels: channels, connected: true, showsCamera: showsCamera, relayFeatures: identity
        )
    }

    @MainActor
    static func services(_ client: ControllerOperationsClient,
                         context: RemoteFeatureContext = relay()) -> RemoteDeviceServices {
        RemoteDeviceServices(http: nil, operations: client, realtime: RctlRealtimeSession { _ in },
                             deviceName: "Lab iPad", featureContext: context)
    }
}
