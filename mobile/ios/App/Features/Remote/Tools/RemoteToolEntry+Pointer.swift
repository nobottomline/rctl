import UIKit

extension RemoteToolCoordinator {
    /// Trackpad is a stage mode, not a panel: it turns on over the video and
    /// the activity pill turns it off. It needs Control, like any input.
    func openPointer() {
        guard let input = (host as? RemoteInputHost)?.inputController else {
            explainUnavailable(.pointer, .notConnected)
            return
        }
        input.toggleTrackpad()
    }
}
