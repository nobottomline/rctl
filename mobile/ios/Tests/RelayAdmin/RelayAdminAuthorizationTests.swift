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

    /// The relay revokes every access token when it issues a new one, so two
    /// requests rejected one after the other share one refresh: the second
    /// retries with the token the first obtained instead of revoking it.
    func testStaggered401sShareOneRefresh() async throws {
        let fixture = try AdminProfileFixture()
        defer { fixture.close() }
        try await fixture.restore(capabilities: Self.capabilities)
        let first = Task { try await fixture.model.withRelayAdmin { try await $0.status() } }
        let second = Task { try await fixture.model.withRelayAdmin { try await $0.devices() } }
        let firstAttempt = try await fixture.request("/api/controller/admin/status")
        let secondAttempt = try await fixture.request("/api/controller/admin/devices")
        XCTAssertEqual(secondAttempt.bearer, "cat_test.fixture")

        firstAttempt.respond(#"{"error":"token_expired"}"#, status: 401)
        try await fixture.request("/api/controller/token/refresh").respond(fixture.tokens(access: "cat_test.renewed"))
        let firstRetry = try await fixture.request("/api/controller/admin/status")
        XCTAssertEqual(firstRetry.bearer, "cat_test.renewed")

        secondAttempt.respond(#"{"error":"token_expired"}"#, status: 401)
        let secondRetry = try await fixture.request("/api/controller/admin/devices")
        XCTAssertEqual(secondRetry.bearer, "cat_test.renewed", "The later 401 reuses the new token")
        firstRetry.respond(Self.status)
        secondRetry.respond(Self.devices)
        _ = try await first.value
        _ = try await second.value
        XCTAssertEqual(CoreRequestStub.requests.count("/api/controller/token/refresh"), 2, "Restore plus exactly one refresh")
    }

    /// A 401 for the token that is still current does refresh.
    func testA401ForTheCurrentTokenRefreshes() async throws {
        let fixture = try AdminProfileFixture()
        defer { fixture.close() }
        try await fixture.restore(capabilities: Self.capabilities)
        let call = Task { try await fixture.model.withRelayAdmin { try await $0.status() } }
        try await fixture.request("/api/controller/admin/status").respond(#"{"error":"token_expired"}"#, status: 401)
        try await fixture.request("/api/controller/token/refresh").respond(fixture.tokens(access: "cat_test.renewed"))
        let retry = try await fixture.request("/api/controller/admin/status")
        XCTAssertEqual(retry.bearer, "cat_test.renewed")
        retry.respond(Self.status)
        _ = try await call.value
    }

    /// Any error from the previous relay, not only HTTP ones, is discarded
    /// after a relay switch.
    func testATransportErrorAfterARelaySwitchIsDiscarded() async throws {
        let fixture = try AdminProfileFixture()
        defer { fixture.close() }
        try await fixture.restore(capabilities: Self.capabilities)
        let call = Task { try await fixture.model.withRelayAdmin { try await $0.status() } }
        let pending = try await fixture.request("/api/controller/admin/status")
        fixture.model.resetProfile()
        pending.fail(URLError(.networkConnectionLost))
        do {
            _ = try await call.value
            XCTFail("The failure belongs to a relay that is no longer selected")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    /// An action confirmed for one relay never reaches another.
    func testAnActionBoundToAnotherRelayIsNotSent() async throws {
        let fixture = try AdminProfileFixture()
        defer { fixture.close() }
        try await fixture.restore(capabilities: Self.capabilities)
        let other = RelayAdminContext(relayID: "relay-other", origin: "https://relay.example", controllerID: "ctl_admin", controllerName: "Admin phone")
        let before = CoreRequestStub.requests.count("/api/controller/admin/devices/dev-1/approve")
        do {
            try await fixture.model.withRelayAdmin(expectedRelay: other) { try await $0.approveDevice(id: "dev-1") }
            XCTFail("Bound to another relay")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }

        let service = LiveRelayAdminService(appModel: fixture.model)
        do {
            try await RelayAdminActionScope.confirmedRelay.withValue(other) { try await service.approveDevice(id: "dev-1") }
            XCTFail("The live service follows the confirmed relay")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(CoreRequestStub.requests.count("/api/controller/admin/devices/dev-1/approve"), before, "Nothing was sent")

        let current = try XCTUnwrap(fixture.model.profile.map(RelayAdminContext.init(profile:)))
        let call = Task {
            try await RelayAdminActionScope.confirmedRelay.withValue(current) { try await service.approveDevice(id: "dev-1") }
        }
        try await fixture.request("/api/controller/admin/devices/dev-1/approve").respond(#"{"ok":true}"#)
        try await call.value
    }

    /// A rejected pairing code leaves the selected relay, and its
    /// administration row, as they were.
    func testAFailedPairingKeepsTheCurrentRelaysCapabilities() async throws {
        let fixture = try AdminProfileFixture()
        defer { fixture.close() }
        try await fixture.restore(capabilities: Self.capabilities)
        XCTAssertTrue(fixture.model.canAdministerRelay)
        let paired = await fixture.model.pair(using: "not a pairing code")
        XCTAssertFalse(paired)
        XCTAssertNotNil(fixture.model.relayCapabilities)
        XCTAssertTrue(fixture.model.canAdministerRelay, "The admin row of the current relay stays")
    }

    /// The new relay's capabilities are read right after its profile is
    /// saved, even when the first device read fails.
    func testPairingReadsCapabilitiesEvenIfTheFirstDeviceReadFails() async throws {
        let fixture = try AdminProfileFixture()
        defer { fixture.close() }
        try await fixture.restore(capabilities: Self.capabilities)
        let pair = Task { await fixture.model.pair(using: fixture.pairing(relayID: fixture.secondRelayID)) }
        try await fixture.request("/api/controller/pairings/pair_second/claim").respond(fixture.claim(relayID: fixture.secondRelayID), status: 201)
        let capabilities = try await fixture.request("/v1/capabilities")
        XCTAssertNil(fixture.model.relayCapabilities, "The previous relay's capabilities are gone with its selection")
        try await fixture.request("/api/controller/me").respond(#"{"error":"unavailable"}"#, status: 503)
        let paired = await pair.value
        XCTAssertTrue(paired, "The profile was saved")
        capabilities.respond(Self.capabilities)
        try await awaitCondition("capabilities of the new relay") { fixture.model.relayCapabilities != nil }
        XCTAssertEqual(fixture.model.profile?.relayID, fixture.secondRelayID)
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

    var tokens: String { tokens(access: "cat_test.fixture") }

    func tokens(access: String) -> String {
        let now = Int64(Date().timeIntervalSince1970)
        return #"{"tokens":{"access_token":"\#(access)","access_expires_at":\#(now + 300),"refresh_token":"crt_test.fixture","refresh_expires_at":\#(now + 3600)}}"#
    }

    let secondRelayID = String(repeating: "b", count: 32)

    func pairing(relayID: String) -> String {
        #"{"v":1,"origin":"https://second.example","pairing_id":"pair_second","secret":"\#(String(repeating: "s", count: 32))","expires_at":\#(Int64(Date().timeIntervalSince1970) + 300),"protocol_major":1,"relay_id":"\#(relayID)"}"#
    }

    func claim(relayID: String) -> String {
        let now = Int64(Date().timeIntervalSince1970)
        return #"{"relay_id":"\#(relayID)","controller":{"id":"ctl_second","name":"Second phone","platform":"ios","scopes":["screen.view","relay.admin"],"authorization_revision":1},"tokens":{"access_token":"cat_second.fixture","access_expires_at":\#(now + 300),"refresh_token":"crt_second.fixture","refresh_expires_at":\#(now + 3600)}}"#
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
        try? keychain.deleteProfile(relayID: secondRelayID)
        defaults.removePersistentDomain(forName: suite)
    }
}

private extension CoreRequestStub {
    /// The access token the request carried.
    var bearer: String? {
        request.value(forHTTPHeaderField: "Authorization").map { $0.replacingOccurrences(of: "Bearer ", with: "") }
    }
}
