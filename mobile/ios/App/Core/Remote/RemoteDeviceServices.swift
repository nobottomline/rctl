import Combine
import Foundation
import RctlRealtime

/// Session-scoped device access shared by the remote tools. Owned by
/// `RemoteSessionModel`; tool models borrow it and never outlive the session.
///
/// - `http` exists only for direct LAN sessions. Relay controllers have no
///   generic device tunnel (docs/CONTROLLER-AUTH.md), so relay features that
///   need it are unavailable rather than routed elsewhere.
/// - `realtime` is the screen peer. Media lanes (audio, Talk, pointer) attach
///   to it and stop with it.
///
/// `invalidate()` runs when the session screen closes: in-flight transfers,
/// sockets and timers of every tool end with it.
@MainActor
final class RemoteDeviceServices {
    let http: LocalDeviceHTTP?
    let realtime: RctlRealtimeSession
    let deviceName: String
    /// Debug demo (`--rctl-remote-demo`): no device, no network. Tools use
    /// their in-memory demo API instead of `http`.
    let isDemo: Bool
    private(set) var isInvalidated = false

    /// Current gating inputs. Tools observe it to enable or disable controls.
    @Published private(set) var featureContext: RemoteFeatureContext

    private var cleanups: [() -> Void] = []

    init(http: LocalDeviceHTTP?, realtime: RctlRealtimeSession, deviceName: String,
         featureContext: RemoteFeatureContext, isDemo: Bool = false) {
        self.http = http
        self.isDemo = isDemo
        self.realtime = realtime
        self.deviceName = deviceName
        self.featureContext = featureContext
    }

    func availability(of capability: RemoteCapability) -> RemoteFeatureAvailability {
        isInvalidated ? .unavailable(.notConnected) : featureContext.availability(of: capability)
    }

    func availability(of tool: RemoteTool) -> RemoteFeatureAvailability {
        isInvalidated ? .unavailable(.notConnected) : featureContext.availability(of: tool)
    }

    /// The LAN client when `capability` is available, otherwise nil. Tools
    /// call this at the point of use instead of caching the client.
    func http(for capability: RemoteCapability) -> LocalDeviceHTTP? {
        guard availability(of: capability).isAvailable else { return nil }
        return http
    }

    func updateFeatureContext(_ next: RemoteFeatureContext) {
        guard !isInvalidated, next != featureContext else { return }
        featureContext = next
    }

    /// Registers work that must stop when the session ends (a tool's socket,
    /// audio engine, or polling timer). Runs immediately if already ended.
    func onInvalidate(_ cleanup: @escaping () -> Void) {
        if isInvalidated { cleanup(); return }
        cleanups.append(cleanup)
    }

    func invalidate() {
        guard !isInvalidated else { return }
        isInvalidated = true
        let pending = cleanups
        cleanups.removeAll()
        pending.reversed().forEach { $0() }
        http?.invalidate()
    }
}
