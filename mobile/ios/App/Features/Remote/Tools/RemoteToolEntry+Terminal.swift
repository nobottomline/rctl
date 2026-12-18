import UIKit

extension RemoteToolCoordinator {
    /// The device's root shell, a workspace pushed over the session. LAN
    /// only: the coordinator refuses it with the reason on relay sessions.
    func openTerminal() {
        push(TerminalViewController.make(services: services))
    }
}
