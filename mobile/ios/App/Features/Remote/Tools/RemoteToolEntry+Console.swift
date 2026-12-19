import UIKit

extension RemoteToolCoordinator {
    func openConsole() {
        let model = RemoteConsoleModel(services: services)
        push(RemoteConsoleViewController(model: model))
    }
}
