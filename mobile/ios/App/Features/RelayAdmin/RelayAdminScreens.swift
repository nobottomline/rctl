import UIKit

/// Creates the screen for an administration area. Screen engineers replace
/// the stub classes; this mapping stays the single place that names them.
@MainActor
enum RelayAdminScreens {
    static func make(_ section: RelayAdminSection, environment: AppEnvironment,
                     presentation: AdminSectionViewController.Presentation) -> AdminSectionViewController {
        switch section {
        case .overview: RelayAdminOverviewViewController(environment: environment, presentation: presentation)
        case .devices: RelayAdminDevicesViewController(environment: environment, presentation: presentation)
        case .enrollment: RelayAdminEnrollmentViewController(environment: environment, presentation: presentation)
        case .controllers: RelayAdminControllersViewController(environment: environment, presentation: presentation)
        case .guests: RelayAdminGuestAccessViewController(environment: environment, presentation: presentation)
        case .sessions: RelayAdminSessionsViewController(environment: environment, presentation: presentation)
        case .activity: RelayAdminActivityViewController(environment: environment, presentation: presentation)
        case .updates: RelayAdminUpdatesViewController(environment: environment, presentation: presentation)
        }
    }
}
