import Foundation
import RctlClient

/// Relay status: version, uptime, device and session counts, update targets.
@MainActor
final class RelayAdminOverviewStore: RelayAdminStore<RelayAdminStatus> {
    init(service: RelayAdminService) {
        super.init(section: .overview, service: service)
    }

    override func load(using service: RelayAdminService) async throws -> RelayAdminStatus {
        try await service.status()
    }

    override var pollingInterval: TimeInterval { 15 }
}
