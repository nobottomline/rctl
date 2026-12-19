import UIKit

extension RemoteToolCoordinator {
    func openFiles() {
        let model = RemoteFilesModel(services: services, service: serviceFactory.files())
        let controller = RemoteFilesViewController(model: model)
        push(controller)
    }
}
