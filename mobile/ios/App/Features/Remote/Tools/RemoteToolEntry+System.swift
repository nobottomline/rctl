import UIKit

extension RemoteToolCoordinator {
    func openSystem() {
        let model = RemoteSystemModel(services: services)
        push(RemoteSystemViewController(model: model))
    }
}
