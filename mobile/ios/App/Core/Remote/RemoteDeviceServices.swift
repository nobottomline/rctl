import Combine
import Foundation
import RctlRealtime

/// Session-scoped device access shared by the remote tools. Owned by
/// `RemoteSessionModel`; tool models borrow it and never outlive the session.
///
/// - `http` exists only for direct LAN sessions. Relay controllers have no
///   generic device tunnel (docs/CONTROLLER-AUTH.md), so relay features that
///   need it are unavailable rather than routed elsewhere.
/// - `operations` exists only for relay sessions: typed, scope-checked
///   requests on the current peer's `controller-operations` channel (screen
///   or camera, protocol/controller-operations-v1.md). Never set for LAN.
/// - `transfers` exists only for relay sessions: file bytes on the screen
///   peer's `controller-transfer` channel, opened through `operations`.
/// - `realtime` is the screen peer. Media lanes (audio, Talk, pointer) attach
///   to it and stop with it.
///
/// `invalidate()` runs when the session screen closes: in-flight transfers,
/// sockets, timers and pending operations of every tool end with it.
/// `RemoteToolServiceFactory` picks each tool's implementation from these.
@MainActor
final class RemoteDeviceServices {
    let http: LocalDeviceHTTP?
    let operations: ControllerOperationsClient?
    let transfers: ControllerTransferClient?
    let realtime: RctlRealtimeSession
    let deviceName: String
    /// Debug demo (`--rctl-remote-demo`): no device, no network. Tools use
    /// their in-memory demo API instead of `http`.
    let isDemo: Bool
    private(set) var isInvalidated = false

    /// Current gating inputs. Tools observe it to enable or disable controls.
    /// `@Published` emits before it stores the new value, so availability
    /// reads `current`, which is stored first: a subscriber that asks
    /// `availability(of:)` from its sink sees the new state, not the last one.
    @Published private(set) var featureContext: RemoteFeatureContext
    private var current: RemoteFeatureContext

    private var cleanups: [() -> Void] = []

    init(http: LocalDeviceHTTP?, operations: ControllerOperationsClient? = nil,
         transfers: ControllerTransferClient? = nil, realtime: RctlRealtimeSession,
         deviceName: String, featureContext: RemoteFeatureContext, isDemo: Bool = false) {
        self.http = http
        // A LAN session never talks to the relay controller channels.
        self.operations = http == nil ? operations : nil
        self.transfers = http == nil && operations != nil ? transfers : nil
        self.isDemo = isDemo
        self.realtime = realtime
        self.deviceName = deviceName
        self.featureContext = featureContext
        current = featureContext
    }

    func availability(of capability: RemoteCapability) -> RemoteFeatureAvailability {
        isInvalidated ? .unavailable(.notConnected) : current.availability(of: capability)
    }

    func availability(of tool: RemoteTool) -> RemoteFeatureAvailability {
        isInvalidated ? .unavailable(.notConnected) : current.availability(of: tool)
    }

    /// The LAN client when `capability` is available, otherwise nil. Tools
    /// call this at the point of use instead of caching the client.
    func http(for capability: RemoteCapability) -> LocalDeviceHTTP? {
        guard availability(of: capability).isAvailable else { return nil }
        return http
    }

    /// The relay operations client when `capability` is available, otherwise nil.
    func operations(for capability: RemoteCapability) -> ControllerOperationsClient? {
        guard availability(of: capability).isAvailable else { return nil }
        return operations
    }

    func updateFeatureContext(_ next: RemoteFeatureContext) {
        guard !isInvalidated, next != current else { return }
        current = next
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
        transfers?.cancelAll()
        operations?.transportDidClose()
    }
}
