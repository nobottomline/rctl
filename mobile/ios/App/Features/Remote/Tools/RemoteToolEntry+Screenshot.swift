import UIKit

extension RemoteToolCoordinator {
    func takeScreenshot() {
        let sessionHost = host as? RemoteSessionViewController
        let screenshotService: (any RemoteScreenshotServicing)?
#if DEBUG
        if services.isDemo {
            screenshotService = services.featureContext.isLocal ? DemoRemoteScreenshotService() : nil
        } else if let http = services.http {
            screenshotService = LiveRemoteScreenshotService(http: http)
        } else {
            screenshotService = nil
        }
#else
        screenshotService = services.http.map(LiveRemoteScreenshotService.init)
#endif

        let capturer = RemoteScreenshotCapturer(
            services: services,
            screenshotService: screenshotService,
            deviceOrientation: { [weak sessionHost, weak model] in
                sessionHost?.currentDeviceOrientation ?? model?.deviceOrientation ?? 1
            },
            captureDecodedFrame: { [weak sessionHost] in
                await sessionHost?.captureViewportFrame()
            }
        )

        let photoSaver: any RemotePhotoLibrarySaving
#if DEBUG
        photoSaver = services.isDemo ? DemoRemotePhotoLibrarySaver() : SystemRemotePhotoLibrarySaver.shared
#else
        photoSaver = SystemRemotePhotoLibrarySaver.shared
#endif

        let shareFiles = TemporaryShareFiles(
            root: FileManager.default.temporaryDirectory.appendingPathComponent("rctl-screenshot-share", isDirectory: true)
        )
        services.onInvalidate { [weak shareFiles] in
            shareFiles?.removeAll()
        }

        let preview = CapturedImagePreviewViewController(
            initialState: .loading(title: "Screenshot", message: "Capturing screen…"),
            photoSaver: photoSaver,
            shareFiles: shareFiles
        )

        var activeTask: Task<Void, Never>?
        let runCapture: @MainActor () -> Void = { [weak preview] in
            guard let preview else { return }
            activeTask?.cancel()
            preview.update(state: .loading(title: "Screenshot", message: "Capturing screen…"))
            activeTask = Task { @MainActor [weak preview] in
                guard let preview else { return }
                do {
                    let outcome = try await capturer.capture()
                    guard !Task.isCancelled else { return }
                    switch outcome {
                    case let .fullResolution(payload, image):
                        RCHaptics.play(.success)
                        preview.update(state: .ready(payload, image))
                    case let .streamFrame(payload, image, _):
                        RCHaptics.play(.success)
                        preview.update(state: .ready(payload, image))
                    }
                } catch is CancellationError {
                    return
                } catch {
                    RCHaptics.play(.error)
                    preview.update(state: .failed(title: "Screenshot", message: error.localizedDescription))
                }
            }
        }

        preview.onRetry = runCapture
        preview.onDismissCleanup = {
            activeTask?.cancel()
            activeTask = nil
            shareFiles.removeAll()
        }

        presentSheet(preview, detents: [.fitting, .large], onDismiss: { [weak preview] in
            preview?.finishDismissal()
        })
        runCapture()
    }
}
