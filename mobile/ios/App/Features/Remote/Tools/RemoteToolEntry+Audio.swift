import UIKit

extension RemoteToolCoordinator {
    /// Audio is a quick tool: a sheet over the stage. Its controller belongs
    /// to the session, so Listen and Talk keep running after the sheet
    /// closes and the stage indicator shows them.
    func openAudio() {
        let controller = RemoteAudioController.controller(for: services)
        (host as? RemoteAudioStageHosting)?.attachAudioIndicator(controller)
        let sheet = RemoteAudioViewController(controller: controller, shareFiles: RemoteAudioShareFiles.shared)
        presentSheet(sheet, detents: [.fitting, .large], onDismiss: { [weak sheet] in
            sheet?.cancelExport()
        })
    }
}

/// Recording exports live in their own owner-only temporary directory and
/// are deleted when the share sheet ends. Leftovers of an earlier run are
/// swept once, when the first export directory is needed.
@MainActor
enum RemoteAudioShareFiles {
    static let shared: TemporaryShareFiles = {
        let files = TemporaryShareFiles(
            root: FileManager.default.temporaryDirectory.appendingPathComponent("rctl-audio-share", isDirectory: true)
        )
        files.sweep()
        return files
    }()
}
