import Foundation
import RctlRealtime

/// Picks each tool's device API for the session, in one place, so tools
/// never look at the access path themselves:
///
/// - direct LAN: the trusted-LAN HTTP API (`LocalDeviceHTTP`);
/// - relay: typed controller operations on the screen peer;
/// - debug demo on a LAN route: in-memory fakes. The relay demo runs the
///   relay implementations against an in-memory operations peer.
///
/// A nil service means the session has no route for the tool. Its
/// capabilities are unavailable in `RemoteFeatureContext`, which explains
/// why; services also re-check availability at the point of use.
@MainActor
struct RemoteToolServiceFactory {
    enum Route {
        case lan(LocalDeviceHTTP)
        case relay(ControllerOperationsClient)
        case demo
        case none
    }

    let services: RemoteDeviceServices
    /// Shared demo instances, so a demo tool keeps its state between opens.
    var demo = DemoServices()

    struct DemoServices {
        var camera: (any RemoteCameraServicing)?
        var clipboard: (any RemoteClipboardServicing)?
        var quality: (any RemoteQualityServicing)?
        /// The relay demo's in-memory device behind `controller-terminal`.
        var terminal: RemoteTerminalChannel?
    }

    var route: Route {
        if let http = services.http { return .lan(http) }
        if let operations = services.operations { return .relay(operations) }
        if services.isDemo { return .demo }
        return .none
    }

    func console() -> any RemoteConsoleServicing {
        switch route {
        case .relay(let operations): RelayRemoteConsoleService(services: services, operations: operations)
        case .demo: DemoRemoteConsoleService()
        case .lan, .none: LiveRemoteConsoleService(services: services)
        }
    }

    func system() -> any RemoteSystemServicing {
        switch route {
        case .relay(let operations): RelayRemoteSystemService(services: services, operations: operations)
        case .demo: DemoRemoteSystemService()
        case .lan, .none: LiveRemoteSystemService(services: services)
        }
    }

    func clipboard() -> (any RemoteClipboardServicing)? {
        switch route {
        case .lan(let http): LiveRemoteClipboardService(http: http)
        case .relay(let operations): RelayRemoteClipboardService(operations: operations)
        case .demo: demo.clipboard ?? DemoRemoteClipboardService()
        case .none: nil
        }
    }

    func quality() -> (any RemoteQualityServicing)? {
        switch route {
        case .lan(let http): LiveRemoteQualityService(http: http)
        case .relay(let operations): RelayRemoteQualityService(operations: operations)
        case .demo: demo.quality ?? DemoRemoteQualityService()
        case .none: nil
        }
    }

    func camera() -> (any RemoteCameraServicing)? {
        switch route {
        case .lan(let http): LiveRemoteCameraService(http: http)
        case .relay(let operations): RelayRemoteCameraService(operations: operations)
        case .demo: demo.camera ?? DemoRemoteCameraService()
        case .none: nil
        }
    }

    /// Orientation lock and the device pasteboard for pasted text.
    func inputDevice() -> (any RemoteInputDeviceAPI)? {
        switch route {
        case .lan(let http): LiveRemoteInputDeviceAPI(http: http)
        case .relay(let operations): RelayRemoteInputDeviceAPI(operations: operations)
        case .demo: DemoRemoteInputDeviceAPI()
        case .none: nil
        }
    }

    func audio() -> (any RemoteAudioAPI)? {
        switch route {
        case .lan(let http): return LiveRemoteAudioAPI(http: http)
        case .relay(let operations): return RelayRemoteAudioAPI(operations: operations)
        case .demo:
#if DEBUG
            return DemoRemoteAudioAPI()
#else
            return nil
#endif
        case .none: return nil
        }
    }

    /// The channel a relay terminal attaches to: the screen peer, or the
    /// relay demo's in-memory device. LAN sessions use `/ws/term` instead.
    func terminalChannel() -> RemoteTerminalChannel? {
        switch route {
        case .relay: services.isDemo ? demo.terminal : services.realtime
        case .lan, .demo, .none: nil
        }
    }

    /// Full-resolution screenshots need the LAN capture endpoint; the
    /// relay's `screen.snapshot` arrives with the transfer channel.
    func screenshot() -> (any RemoteScreenshotServicing)? {
        switch route {
        case .lan(let http): LiveRemoteScreenshotService(http: http)
        case .demo: DemoRemoteScreenshotService()
        case .relay, .none: nil
        }
    }
}
