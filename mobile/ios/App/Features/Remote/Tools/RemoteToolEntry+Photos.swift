import UIKit

extension RemoteToolCoordinator {
    func openPhotos() {
        let model = RemotePhotosModel(services: services)
        let controller = RemotePhotosViewController(model: model)
        push(controller)
    }
}
