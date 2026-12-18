import Foundation
import RctlProtocol

/// What a relay advertises at its public, unauthenticated `/v1/capabilities`.
/// Features gate optional native UI; they are never authorization.
public struct RelayCapabilities: Equatable, Sendable {
    /// Native relay administration (protocol/controller-admin-v1.md).
    public static let relayAdministrationFeature = "controller.relay_admin_v1"

    public let relayVersion: String
    public let protocolVersion: WireProtocolVersion
    public let features: Set<String>

    public init(relayVersion: String, protocolVersion: WireProtocolVersion, features: Set<String>) {
        self.relayVersion = relayVersion
        self.protocolVersion = protocolVersion
        self.features = features
    }

    public var supportsRelayAdministration: Bool {
        features.contains(Self.relayAdministrationFeature)
    }
}

extension ControllerAPIClient {
    /// Reads the relay's public capabilities: no credentials, no cookies, no
    /// redirects, the same HTTPS rule as signed requests, bounded like every
    /// capabilities document.
    public func relayCapabilities(origin: String, allowInsecureLoopback: Bool = false) async throws -> RelayCapabilities {
        let url = try Self.relayURL(origin: origin, path: "/v1/capabilities", allowInsecureLoopback: allowInsecureLoopback)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        let capabilities: Capabilities
        do {
            capabilities = try await send(request, as: Capabilities.self, limit: WireLimits.capabilitiesJSONBytes).validated()
        } catch is CapabilitiesValidationError {
            throw ControllerClientError.invalidResponse
        }
        guard capabilities.component == "relay", let relay = capabilities.relay else {
            throw ControllerClientError.invalidResponse
        }
        return RelayCapabilities(relayVersion: relay.version, protocolVersion: capabilities.protocolVersion,
                                 features: capabilities.features)
    }
}
