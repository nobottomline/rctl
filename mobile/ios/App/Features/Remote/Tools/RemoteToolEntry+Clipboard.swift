import UIKit

extension RemoteToolCoordinator {
    func openClipboard() {
        let sessionHost = host as? RemoteSessionViewController
        let clipboardService: (any RemoteClipboardServicing)?
#if DEBUG
        if services.isDemo {
            clipboardService = services.featureContext.isLocal
                ? (sessionHost?.demoClipboardService ?? DemoRemoteClipboardService())
                : nil
        } else if let http = services.http {
            clipboardService = LiveRemoteClipboardService(http: http)
        } else {
            clipboardService = nil
        }
#else
        clipboardService = services.http.map(LiveRemoteClipboardService.init)
#endif

        let viewModel = RemoteClipboardViewModel(
            services: services,
            clipboardService: clipboardService
        )
        let controller = RemoteClipboardViewController(viewModel: viewModel)
        presentSheet(controller, detents: [.fitting, .large], onDismiss: { [weak controller] in
            controller?.finishDismissal()
        })
    }
}
