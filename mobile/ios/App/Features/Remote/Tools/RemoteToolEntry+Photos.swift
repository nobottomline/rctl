import UIKit

extension RemoteToolCoordinator {
    func openPhotos() {
        let model = RemotePhotosModel(services: services, service: serviceFactory.photos())
        let controller = RemotePhotosViewController(model: model)
        push(controller)
    }
}
