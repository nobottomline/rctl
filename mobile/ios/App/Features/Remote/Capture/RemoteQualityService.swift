import Foundation
import RctlRealtime

protocol RemoteQualityServicing: Sendable {
    func applyQuality(_ config: DeviceQualityConfig) async throws
    /// The encoder's current profile, when the path can read it (relay).
    /// The LAN `/config` endpoint only writes, so it answers nil.
    func currentQuality() async throws -> RemoteQualityReading?
}

struct RemoteQualityReading: Equatable, Sendable {
    var config: DeviceQualityConfig
    /// A local `/stream` viewer sets the quality; changes are refused.
    var localViewerActive: Bool
}

extension RemoteQualityServicing {
    func currentQuality() async throws -> RemoteQualityReading? { nil }
}

final class LiveRemoteQualityService: RemoteQualityServicing {
    private let http: LocalDeviceHTTP

    init(http: LocalDeviceHTTP) {
        self.http = http
    }

    func applyQuality(_ config: DeviceQualityConfig) async throws {
        try await http.applyQuality(config)
    }
}

actor DemoRemoteQualityService: RemoteQualityServicing {
    private(set) var lastApplied: DeviceQualityConfig?

    func applyQuality(_ config: DeviceQualityConfig) async throws {
        lastApplied = config
    }
}
