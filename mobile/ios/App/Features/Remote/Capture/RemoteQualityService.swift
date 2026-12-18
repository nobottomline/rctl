import Foundation
import RctlRealtime

protocol RemoteQualityServicing: Sendable {
    func applyQuality(_ config: DeviceQualityConfig) async throws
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
