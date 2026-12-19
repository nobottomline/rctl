import UIKit

/// Opens remote tools from Session Controls. One coordinator per session
/// screen; it holds the session's services and presents tools over the
/// session screen.
///
/// Presentation rule: full workspaces (Files, Photos, Terminal, Console,
/// System) push onto the app's single navigation stack, so Back and the edge
/// swipe work as everywhere else and the realtime session keeps running
/// underneath (Listen and Talk continue while a panel is open). Quick tools
/// (Audio, Camera, Clipboard, Quality, Trackpad, Macros) are sheets over the
/// stage. Each tool's entry point lives in `RemoteToolEntry+<Tool>.swift`.
@MainActor
final class RemoteToolCoordinator {
    let services: RemoteDeviceServices
    /// Face ID, Touch ID or the passcode before a tool asks the device for a
    /// confirmation token (the relay terminal).
    let authentication: DeviceOwnerAuthenticating
    private(set) weak var model: RemoteSessionModel?
    private(set) weak var host: UIViewController?
    /// Screenshot share files of this session, cleaned up once when it ends.
    lazy var screenshotShareFiles: TemporaryShareFiles = makeScreenshotShareFiles()

    init(services: RemoteDeviceServices, model: RemoteSessionModel?, host: UIViewController,
         authentication: DeviceOwnerAuthenticating = LocalDeviceOwnerAuthentication()) {
        self.services = services
        self.authentication = authentication
        self.model = model
        self.host = host
    }

    func open(_ tool: RemoteTool) {
        guard host != nil, !services.isInvalidated else { return }
        if case let .unavailable(block) = services.availability(of: tool) {
            explainUnavailable(tool, block)
            return
        }
        switch tool {
        case .audio: openAudio()
        case .camera: openCamera()
        case .files: openFiles()
        case .photos: openPhotos()
        case .terminal: openTerminal()
        case .console: openConsole()
        case .system: openSystem()
        case .clipboard: openClipboard()
        case .screenshot: takeScreenshot()
        case .quality: openQuality()
        case .pointer: openPointer()
        case .macros: openMacros()
        }
    }

    // MARK: Presentation helpers for tool entry points

    func push(_ controller: UIViewController) {
        guard let navigation = host?.navigationController else { return }
        navigation.pushViewController(controller, animated: !RCMotion.reduceMotion)
    }

    func presentSheet(_ controller: UIViewController, detents: [RCSheetDetent] = [.fitting, .large],
                      onDismiss: (@MainActor () -> Void)? = nil) {
        guard let host else { return }
        RCSheet.present(controller, from: host, detents: detents, onDismiss: onDismiss)
    }

    /// The session's device APIs for tools, picked by access path.
    var serviceFactory: RemoteToolServiceFactory {
        var factory = RemoteToolServiceFactory(services: services)
        factory.ownerAuthentication = authentication
#if DEBUG
        if services.isDemo, let sessionHost = host as? RemoteSessionViewController {
            factory.demo = .init(camera: sessionHost.demoCameraService, clipboard: sessionHost.demoClipboardService,
                                 quality: sessionHost.demoQualityService, terminal: sessionHost.demoRelayTerminal)
        }
#endif
        return factory
    }

    func explainUnavailable(_ tool: RemoteTool, _ block: RemoteFeatureBlock) {
        RCHaptics.play(.warning)
        RCToast.show(tool.title, message: block.message, tone: .warning, icon: tool.icon, duration: 3.5)
    }

    /// Temporary entry for a tool whose surface is not built yet.
    func showPending(_ tool: RemoteTool) {
        RCToast.show("\(tool.title) is not available in this build yet.", tone: .info, icon: tool.icon, duration: 2.5)
    }
}
