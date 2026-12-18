import Foundation
import Testing
@testable import RctlClient

@Suite("Controller scope compatibility")
struct ControllerScopeTests {
    @Test("Unknown scopes are ignored and relay.admin is recognized")
    func unknownScopesAreIgnored() throws {
        let controller = try JSONDecoder().decode(PairedController.self, from: Data("""
        {"id":"ctl_example","name":"Owner phone","platform":"ios",
         "scopes":["screen.view","relay.admin","future.scope","camera"],"authorization_revision":3}
        """.utf8))
        #expect(controller.scopes == [.screenView, .relayAdmin, .camera])
        #expect(controller.unrecognizedScopes == ["future.scope"])
        #expect(try controller.validated() == controller)
    }

    @Test("A controller holding only scopes this build does not know stays valid")
    func onlyUnknownScopes() throws {
        let controller = try JSONDecoder().decode(PairedController.self, from: Data("""
        {"id":"ctl_example","name":"Owner phone","platform":"ios","scopes":["future.scope"]}
        """.utf8))
        #expect(controller.scopes.isEmpty)
        #expect(try controller.validated() == controller)
    }

    @Test("Malformed scope lists are still rejected", arguments: [
        #"[]"#, #"["screen.view","screen.view"]"#, #"["future.scope","future.scope"]"#, #"["Bad Scope"]"#, #"[""]"#,
    ])
    func malformedScopes(_ scopes: String) throws {
        let controller = try JSONDecoder().decode(PairedController.self, from: Data("""
        {"id":"ctl_example","name":"Owner phone","platform":"ios","scopes":\(scopes)}
        """.utf8))
        #expect(throws: ControllerClientError.invalidResponse) { try controller.validated() }
    }

    @Test("A persisted credential with an unknown scope still loads and round-trips")
    func persistedCredentialRoundTrips() throws {
        let stored = Data("""
        {"origin":"https://relay.example","relayID":"relay-identity","refreshToken":"crt_example.secret",
         "refreshExpiresAt":1800000000,
         "controller":{"id":"ctl_example","name":"Owner phone","platform":"ios","scopes":["screen.view","future.scope"]}}
        """.utf8)
        let credential = try JSONDecoder().decode(ControllerRefreshCredential.self, from: stored)
        #expect(credential.controller.scopes == [.screenView])
        let reencoded = try JSONDecoder().decode(ControllerRefreshCredential.self, from: JSONEncoder().encode(credential))
        #expect(reencoded == credential)
        #expect(reencoded.controller.unrecognizedScopes == ["future.scope"])
    }

    @Test("Device scopes exclude relay administration")
    func deviceScopes() {
        #expect(!ControllerScope.deviceScopes.contains(.relayAdmin))
        #expect(Set(ControllerScope.deviceScopes).count == ControllerScope.allCases.count - 1)
        #expect(!ControllerScope.relayAdmin.isDeviceScope)
    }
}
