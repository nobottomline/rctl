import Foundation

/// Titles and glyphs for administration areas, shared by the hub, the
/// sidebar and each section's own header.
extension RelayAdminSection {
    var title: String {
        switch self {
        case .overview: "Overview"
        case .devices: "Devices"
        case .enrollment: "Enrollment"
        case .controllers: "Controllers"
        case .guests: "Guest access"
        case .sessions: "Sessions"
        case .activity: "Activity"
        case .updates: "Updates"
        }
    }

    var glyph: RCIconGlyph {
        switch self {
        case .overview: .gauge
        case .devices: .tabletSmartphone
        case .enrollment: .keyRound
        case .controllers: .smartphone
        case .guests: .users
        case .sessions: .monitor
        case .activity: .history
        case .updates: .download
        }
    }

    /// Stable identifier for UI tests (`admin-section-devices`).
    var accessibilityIdentifier: String { "admin-section-\(rawValue)" }

    /// Order in the hub and sidebar.
    static let hubOrder: [RelayAdminSection] = [.overview, .devices, .enrollment, .controllers, .guests, .sessions, .activity, .updates]
}
