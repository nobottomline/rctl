import Foundation
import RctlRealtime

/// The current peer's `pointer` / `pointer-motion` lanes.
@MainActor
final class RemoteSessionPointerTransport: RemotePointerTransport {
    private let session: RctlRealtimeSession

    init(session: RctlRealtimeSession) {
        self.session = session
    }

    var reliableOpen: Bool { session.isChannelOpen("pointer") }
    var motionOpen: Bool { session.isChannelOpen("pointer-motion") }
    func sendReliable(_ data: Data) -> Bool { session.sendPointer(data, motion: false) }
    func sendMotion(_ data: Data) -> Bool { session.sendPointer(data, motion: true) }
}

/// Receives pointer replies on a WebRTC thread and hands them to the main
/// actor. Replies are bounded by the requests in flight (at most four), so
/// each hop is one small block on the main queue.
final class RemotePointerReplyRelay: RctlPointerReplyReceiver {
    private let handler: @Sendable (Data) -> Void

    init(handler: @escaping @Sendable (Data) -> Void) {
        self.handler = handler
    }

    func receivePointerReply(_ reply: Data) {
        handler(reply)
    }
}

/// Debug demo: acknowledges every reliable request like a device would, on
/// the next main-queue turn, so the trackpad can be exercised without one.
@MainActor
final class DemoPointerTransport: RemotePointerTransport {
    var onReply: ((Data) -> Void)?
    let reliableOpen = true
    let motionOpen = true

    func sendReliable(_ data: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = (object["id"] as? NSNumber)?.intValue,
              let action = object["action"] as? String else { return false }
        let sequence = (object["sequence"] as? NSNumber)?.intValue ?? 0
        let reply = "{\"id\":\(id),\"ok\":true,\"pointer_version\":1,\"active\":\(action != "release"),\"lease_ms\":1500,\"sequence\":\(sequence)}"
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.onReply?(Data(reply.utf8)) }
        }
        return true
    }

    func sendMotion(_ data: Data) -> Bool { true }
}
