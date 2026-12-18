import UIKit

extension RemoteToolCoordinator {
    func openFiles() {
        let model = RemoteFilesModel(services: services)
        let controller = RemoteFilesViewController(model: model)
        push(controller)
    }
}
