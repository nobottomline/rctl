import Combine
import RctlRealtime
import UIKit

extension RemoteToolCoordinator {
    func openQuality() {
        let sessionHost = host as? RemoteSessionViewController
        let qualityService: (any RemoteQualityServicing)?
#if DEBUG
        if services.isDemo {
            qualityService = services.featureContext.isLocal
                ? (sessionHost?.demoQualityService ?? DemoRemoteQualityService())
                : nil
        } else if let http = services.http {
            qualityService = LiveRemoteQualityService(http: http)
        } else {
            qualityService = nil
        }
#else
        qualityService = services.http.map(LiveRemoteQualityService.init)
#endif

        let initialDiagnostics = sessionHost?.latestDiagnostics ?? model?.diagnostics ?? RctlRealtimeDiagnostics()
        let updates: AnyPublisher<RctlRealtimeDiagnostics, Never>? = model.map { model in
            model.diagnosticsDidChange
                .map { [weak model] in model?.diagnostics ?? RctlRealtimeDiagnostics() }
                .eraseToAnyPublisher()
        }

        let viewModel = RemoteQualityViewModel(
            services: services,
            qualityService: qualityService,
            initialPreset: sessionHost?.lastAppliedQualityPreset,
            initialDiagnostics: initialDiagnostics,
            diagnosticsUpdates: updates,
            onAppliedPreset: { [weak sessionHost] preset in
                sessionHost?.lastAppliedQualityPreset = preset
            }
        )
        let controller = RemoteQualityViewController(viewModel: viewModel)
        presentSheet(controller, detents: [.fitting, .large], onDismiss: { [weak controller] in
            controller?.finishDismissal()
        })
    }
}
