import Foundation
import RctlClient
import XCTest
@testable import Rctl

/// `ControllerAppModel.authorizedRequest`, the capabilities read and the
/// `canAdministerRelay` gate, against held stub responses.
@MainActor
final class RelayAdminAuthorizationTests: XCTestCase {
    private static let capabilities = #"{"product":"rctl","component":"relay","relay":{"version":"1.4.0"},"protocol":{"major":1,"minor":6},"features":["controller.relay_admin_v1"]}"#
    private static let capabilitiesWithoutAdmin = #"{"product":"rctl","component":"relay","relay":{"version":"1.4.0"},"protocol":{"major":1,"minor":6},"features":["admin.audit"]}"#
    private static let devices = #"{"devices":[]}"#
    private static let me = #"{"controller":{"id":"ctl_admin","name":"Admin phone","platform":"ios","scopes":["screen.view","relay.admin"],"authorization_revision":2}}"#
    private static let meWithoutAdmin = #"{"controller":{"id":"ctl_admin","name":"Admin phone","platform":"ios","scopes":["screen.view"],"authorization_revision":3}}"#
    private static let status = #"{"version":"1.4.0","devices_total":2}"#

    func testAdministrationNeedsTheScopeAndTheRelayFeature() async throws {
        let fixture = try AdminProfileFixture()
        defer { fixture.close() }
        try await fixture.restore(capabilities: Self.capabilities)
        XCTAssertTrue(fixture.model.canAdministerRelay)

        let other = try AdminProfileFixture(scopes: [.screenView])
        defer { other.close() }
        try await other.restore(me: #"{"controller":{"id":"ctl_admin","name":"Admin phone","platform":"ios","scopes":["screen.view"],"authorization_revision":2}}"#,
                                capabilities: Self.capabilities)
        XCTAssertFalse(other.model.canAdministerRelay, "Without relay.admin the feature alone grants nothing")

        let old = try AdminProfileFixture()
        defer { old.close() }
        try await old.restore(capabilities: Self.capabilitiesWithoutAdmin)
        XCTAssertFalse(old.model.canAdministerRelay, "Without the relay feature the scope alone shows nothing")
    }

    func testCapabilitiesAreClearedWhenTheProfileChanges() async throws {
        let fixture = try AdminProfileFixture()
        defer { fixture.close() }
        try await fixture.restore(capabilities: Self.capabilities)
        XCTAssertNotNil(fixture.model.relayCapabilities)
        fixture.model.resetProfile()
        XCTAssertNil(fixture.model.relayCapabilities)
        XCTAssertFalse(fixture.model.canAdministerRelay)
    }

    func testA401RefreshesOnceAndRetries() async throws {
        let fixture = try AdminProfileFixture()
        defer { fixture.close() }
        try await fixture.restore(capabilities: Self.capabilities)
        let call = Task { try await fixture.model.withRelayAdmin { try await $0.status() } }
        try await fixture.request("/api/controller/admin/status").respond(#"{"error":"token_expired"}"#, status: 401)
        try await fixture.request("/api/controller/token/refresh").respond(fixture.tokens)
        try await fixture.request("/api/controller/admin/status").respond(Self.status)
        let status = try await call.value
        XCTAssertEqual(status.devicesTotal, 2)
        XCTAssertEqual(CoreRequestStub.requests.count("/api/controller/admin/status"), 2)
        XCTAssertEqual(CoreRequestStub.requests.count("/api/controller/token/refresh"), 2, "Restore plus exactly one forced refresh")
    }

    func testASecond401IsNotRetriedAgain() async throws {
        let fixture = try AdminProfileFixture()
        defer { fixture.close() }
        try await fixture.restore(capabilities: Self.capabilities)
        let call = Task { try await fixture.model.withRelayAdmin { try await $0.status() } }
        try await fixture.request("/api/controller/admin/status").respond(#"{"error":"token_expired"}"#, status: 401)
        try await fixture.request("/api/controller/token/refresh").respond(fixture.tokens)
        try await fixture.request("/api/controller/admin/status").respond(#"{"error":"token_expired"}"#, status: 401)
        do {
            _ = try await call.value
            XCTFail("A second 401 must surface")
        } catch {
            XCTAssertEqual(error as? ControllerClientError, .http(status: 401, code: "token_expired"))
        }
        XCTAssertEqual(CoreRequestStub.requests.count("/api/controller/admin/status"), 2)
    }

    func testAResultForAPreviousProfileIsDiscarded() async throws {
        let fixture = try AdminProfileFixture()
        defer { fixture.close() }
        try await fixture.restore(capabilities: Self.capabilities)
        let call = Task { try await fixture.model.withRelayAdmin { try await $0.status() } }
        let pending = try await fixture.request("/api/controller/admin/status")
        fixture.model.resetProfile()
        pending.respond(Self.status)
        do {
            _ = try await call.value
            XCTFail("The answer belongs to a profile that is gone")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertNil(fixture.model.presentedError, "Discarded admin results never raise the global relay error")
    }

    func testInsufficientScopeResynchronizesTheController() async throws {
        let fixture = try AdminProfileFixture()
        defer { fixture.close() }
        try await fixture.restore(capabilities: Self.capabilities)
        XCTAssertTrue(fixture.model.canAdministerRelay)
        let call = Task { try await fixture.model.withRelayAdmin { try await $0.devices() } }
        try await fixture.request("/api/controller/admin/devices").respond(#"{"error":"insufficient_scope"}"#, status: 403)
        try await fixture.request("/api/controller/me").respond(Self.meWithoutAdmin)
        do {
            _ = try await call.value
            XCTFail("insufficient_scope must surface to the caller")
        } catch {
            XCTAssertEqual(error as? ControllerClientError, .http(status: 403, code: "insufficient_scope"))
        }
        XCTAssertEqual(fixture.model.profile?.controller.scopes, [.screenView])
        XCTAssertFalse(fixture.model.canAdministerRelay, "Administration disappears without waiting for a heartbeat")
    }

    func testOtherErrorsDoNotResynchronize() async throws {
        let fixture = try AdminProfileFixture()
        defer { fixture.close() }
        try await fixture.restore(capabilities: Self.capabilities)
        let meBefore = CoreRequestStub.requests.count("/api/controller/me")
        let call = Task { try await fixture.model.withRelayAdmin { try await $0.devices() } }
        try await fixture.request("/api/controller/admin/devices").respond(#"{"error":"rate_limited"}"#, status: 429)
        _ = try? await call.value
        XCTAssertEqual(CoreRequestStub.requests.count("/api/controller/me"), meBefore)
    }
}

/// One saved relay whose controller holds `relay.admin`, in private
/// UserDefaults and Keychain namespaces, served only by `CoreRequestStub`.
@MainActor
private final class AdminProfileFixture {
    let relayID = String(repeating: "a", count: 32)
    let keychain: KeychainControllerStore
    let profiles: ControllerProfileStore
    let model: ControllerAppModel
    private let defaults: UserDefaults
    private let suite: String
    private let session: URLSession

    init(scopes: [ControllerScope] = [.screenView, .relayAdmin]) throws {
        CoreRequestStub.requests.reset()
        suite = "rctl.tests.admin.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        profiles = ControllerProfileStore(defaults: defaults)
        keychain = KeychainControllerStore(namespace: suite, preferSecureEnclave: false)
        let controller = PairedController(id: "ctl_admin", name: "Admin phone", platform: "ios", scopes: scopes, authorizationRevision: 1)
        try profiles.save(ControllerProfile(origin: "https://relay.example", relayID: relayID, controller: controller))
        _ = try keychain.loadOrCreateSigningKey(relayID: relayID)
        try keychain.save(ControllerRefreshCredential(origin: "https://relay.example", relayID: relayID, controller: controller,
                                                      refreshToken: "crt_test.fixture", refreshExpiresAt: Int64(Date().timeIntervalSince1970) + 3600))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CoreRequestStub.self]
        configuration.timeoutIntervalForRequest = 5
        session = URLSession(configuration: configuration)
        model = ControllerAppModel(api: ControllerAPIClient(session: session), keychain: keychain, profiles: profiles)
    }

    var tokens: String {
        let now = Int64(Date().timeIntervalSince1970)
        return #"{"tokens":{"access_token":"cat_test.fixture","access_expires_at":\#(now + 300),"refresh_token":"crt_test.fixture","refresh_expires_at":\#(now + 3600)}}"#
    }

    /// Restores the profile through refresh, /me, devices and capabilities.
    func restore(me: String = #"{"controller":{"id":"ctl_admin","name":"Admin phone","platform":"ios","scopes":["screen.view","relay.admin"],"authorization_revision":2}}"#,
                 capabilities: String) async throws {
        let restore = Task { await model.restore() }
        try await request("/api/controller/token/refresh").respond(tokens)
        try await request("/api/controller/me").respond(me)
        try await request("/api/controller/devices").respond(#"{"devices":[]}"#)
        try await request("/v1/capabilities").respond(capabilities)
        await restore.value
        let deadline = CoreTestDeadline(seconds: 3)
        while model.relayCapabilities == nil, deadline.hasTimeRemaining { try await Task.sleep(seconds: 0.005) }
    }

    func request(_ path: String) async throws -> CoreRequestStub {
        let deadline = CoreTestDeadline(seconds: 3)
        while deadline.hasTimeRemaining {
            if let request = CoreRequestStub.requests.take(path) { return request }
            try await Task.sleep(seconds: 0.005)
        }
        XCTFail("Expected request was not started: \(path)")
        throw URLError(.timedOut)
    }

    func close() {
        session.invalidateAndCancel()
        try? keychain.deleteProfile(relayID: relayID)
        defaults.removePersistentDomain(forName: suite)
    }
}
