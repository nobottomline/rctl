import RctlClient
import UIKit

extension RemoteToolCoordinator {
    func openCamera() {
        let sessionHost = host as? RemoteSessionViewController
        let cameraService: (any RemoteCameraServicing)?
#if DEBUG
        if services.isDemo {
            cameraService = services.featureContext.isLocal
                ? (sessionHost?.demoCameraService ?? DemoRemoteCameraService())
                : nil
        } else if let http = services.http {
            cameraService = LiveRemoteCameraService(http: http)
        } else {
            cameraService = nil
        }
#else
        cameraService = services.http.map(LiveRemoteCameraService.init)
#endif

        let photoSaver: any RemotePhotoLibrarySaving
#if DEBUG
        photoSaver = services.isDemo ? DemoRemotePhotoLibrarySaver() : SystemRemotePhotoLibrarySaver.shared
#else
        photoSaver = SystemRemotePhotoLibrarySaver.shared
#endif

        let viewModel = RemoteCameraViewModel(
            services: services,
            cameraService: cameraService,
            leaseController: sessionHost?.cameraLeaseController,
            currentMedia: sessionHost?.currentMediaRole ?? model?.media ?? .screen,
            photoSaver: photoSaver,
            onSelectMedia: { [weak sessionHost] media in
                sessionHost?.selectMediaRole(media)
            }
        )
        let controller = RemoteCameraViewController(viewModel: viewModel)
        presentSheet(controller, detents: [.fitting, .large], onDismiss: { [weak controller] in
            controller?.finishDismissal()
        })
    }
}
