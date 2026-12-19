import UIKit

extension RemoteToolCoordinator {
    func openMacros() {
        guard let input = (host as? RemoteInputHost)?.inputController else {
            explainUnavailable(.macros, .notConnected)
            return
        }
        let controller = RemoteMacrosViewController(input: input)
        presentSheet(controller, detents: [.fitting, .large])
    }

    /// Device orientation lock (LAN). Opened from Session Controls.
    func openOrientation() {
        guard let input = (host as? RemoteInputHost)?.inputController else { return }
        if case let .unavailable(block) = input.orientationAvailability {
            RCHaptics.play(.warning)
            RCToast.show("Orientation", message: block.message, tone: .warning, icon: .rotateCw, duration: 3.5)
            return
        }
        guard let api = input.deviceAPI else { return }
        presentSheet(RemoteOrientationViewController(api: api), detents: [.fitting])
    }
}
