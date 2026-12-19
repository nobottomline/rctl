import UIKit

extension RemoteToolCoordinator {
    /// The device's root shell, a workspace pushed over the session: the
    /// LAN WebSocket, or the relay's terminal channel when the device, the
    /// controller's grant and the open channel allow it. Otherwise the
    /// coordinator refuses it with the reason.
    func openTerminal() {
        push(TerminalViewController.make(services: services, authentication: authentication,
                                         relayChannel: serviceFactory.terminalChannel()))
    }
}
