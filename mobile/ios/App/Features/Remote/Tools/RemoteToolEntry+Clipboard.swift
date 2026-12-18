import UIKit

extension RemoteToolCoordinator {
    func openClipboard() {
        let clipboardService = serviceFactory.clipboard()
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
