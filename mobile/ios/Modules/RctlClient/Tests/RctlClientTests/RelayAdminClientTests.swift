import CryptoKit
import Foundation
import Testing
@testable import RctlClient

@Suite("Relay administration client")
struct RelayAdminClientTests {
    // MARK: Requests

    @Test("Reads are signed GETs under the admin prefix without a body")
    func signedRead() async throws {
        let relay = AdminRelay { _ in .json(#"{"version":"1.4.0","devices_total":3,"future_field":{"x":1}}"#) }
        let status = try await relay.client.status()
        #expect(status.version == "1.4.0")
        #expect(status.devicesTotal == 3)
        let request = try #require(relay.requests.first)
        #expect(request.method == "GET")
        #expect(request.path == "/api/controller/admin/status")
        #expect(request.body.isEmpty)
        #expect(request.headers["Authorization"] == "Bearer cat_example.secret-value")
        #expect(request.headers["X-RCTL-Signature"]?.isEmpty == false)
        #expect(request.headers["Cache-Control"] == "no-store")
        #expect(request.headers["Cookie"] == nil)
    }

    @Test("Actions without parameters send an empty JSON object")
    func emptyBodyIsJSONObject() async throws {
        let relay = AdminRelay { _ in .json(#"{"ok":true}"#) }
        try await relay.client.approveDevice(id: "ipad.air_3")
        let request = try #require(relay.requests.first)
        #expect(request.method == "POST")
        #expect(request.path == "/api/controller/admin/devices/ipad.air_3/approve")
        #expect(request.body == Data("{}".utf8))
        #expect(request.headers["Content-Type"] == "application/json")
        #expect(try relay.verifiesSignature(of: request))
    }

    @Test("Audit pages sign the canonical query")
    func auditPaging() async throws {
        let relay = AdminRelay { _ in .json(#"{"audit":[{"id":41,"ts":1700000000,"event":"device_connected"}]}"#) }
        let page = try await relay.client.audit(limit: 100, beforeID: 42)
        #expect(page.map(\.id) == [41])
        let request = try #require(relay.requests.first)
        #expect(request.path == "/api/controller/admin/audit")
        #expect(request.query == "before_id=42&limit=100")
        #expect(try relay.verifiesSignature(of: request))
        await #expect(throws: ControllerClientError.invalidResponse) { _ = try await relay.client.audit(limit: 501) }
        await #expect(throws: ControllerClientError.invalidResponse) { _ = try await relay.client.audit(limit: 0) }
        #expect(relay.requests.count == 1, "Out-of-range pages are rejected before a request")
    }

    @Test("Mutation bodies match the browser admin contract")
    func mutationBodies() async throws {
        let relay = AdminRelay { request in
            switch request.path {
            case "/api/controller/admin/enrollments":
                .json(#"{"token":"enr_abc.secret","expires_at":"2026-12-18T10:30:00Z","relay_url":"wss://relay.example/ws"}"#, status: 201)
            case "/api/controller/admin/guest-grants":
                .json(#"{"id":"gst_1","invitation_url":"https://relay.example/share/gst_1#s","expires_at":1700003600,"claim_deadline":1700000900,"authorization_revision":1}"#, status: 201)
            case "/api/controller/admin/controllers/ctl_peer/permissions":
                .json(#"{"ok":true,"scopes":["screen.view","relay.admin"],"authorization_revision":8,"changed":true}"#)
            case "/api/controller/admin/devices/dev-1/local-access":
                .json(#"{"ok":true,"enabled":false,"mode":"relay-only","listen":"127.0.0.1:8080","restarting":true}"#)
            case "/api/controller/admin/updates/policy":
                .json(#"{"installed":"1.4.0","available":false,"phase":"idle","policy":{"automatic":true,"hour_utc":4}}"#)
            default:
                .json(#"{"error":"not_found"}"#, status: 404)
            }
        }
        let enrollment = try await relay.client.createEnrollment(label: "  Kitchen  ", ttlSeconds: -1)
        #expect(enrollment.relayEnvironment == "RELAY_URL=wss://relay.example/ws\nENROLL_TOKEN=enr_abc.secret")
        #expect(!String(describing: enrollment).contains("secret"), "Secrets never appear in descriptions")
        let invitation = try await relay.client.createGuestGrant(deviceID: "dev-1", label: "Guest", permissions: ["screen.view"],
                                                                 ttlSeconds: 3600, allowDirect: false)
        #expect(!String(describing: invitation).contains("share"))
        let permissions = try await relay.client.updateControllerPermissions(id: "ctl_peer", scopes: [.screenView, .relayAdmin], expectedRevision: 7)
        #expect(permissions.authorizationRevision == 8)
        let access = try await relay.client.setDeviceLocalAccess(id: "dev-1", enabled: false)
        #expect(access.mode == .relayOnly && access.restarting)
        let policy = try await relay.client.setHostUpdatePolicy(.init(automatic: true, hourUTC: 4))
        #expect(policy.policy == .init(automatic: true, hourUTC: 4))

        let bodies = relay.requests.map { String(decoding: $0.body, as: UTF8.self) }
        #expect(bodies == [
            #"{"label":"Kitchen","ttl_seconds":-1}"#,
            #"{"allow_direct":false,"device_id":"dev-1","label":"Guest","permissions":["screen.view"],"ttl_seconds":3600}"#,
            #"{"expected_revision":7,"scopes":["screen.view","relay.admin"]}"#,
            #"{"enabled":false}"#,
            #"{"automatic":true,"hour_utc":4}"#,
        ])
        #expect(relay.requests.allSatisfy { $0.headers["Content-Type"] == "application/json" })
    }

    @Test("A controller never asks for a pairing that includes relay.admin")
    func pairingRejectsRelayAdmin() async throws {
        let relay = AdminRelay { _ in .json(#"{"error":"relay_admin_requires_browser"}"#, status: 403) }
        await #expect(throws: ControllerClientError.invalidResponse) {
            _ = try await relay.client.createControllerPairing(name: "Phone", scopes: [.screenView, .relayAdmin], ttlSeconds: 300)
        }
        #expect(relay.requests.isEmpty)
    }

    @Test("Identifiers must be one literal path segment", arguments: ["../status", "a/b", "", ".", "..", "id with space", "ünicode"])
    func unsafeIdentifiers(_ id: String) async throws {
        let relay = AdminRelay { _ in .json(#"{"ok":true}"#) }
        await #expect(throws: ControllerClientError.invalidResponse) { try await relay.client.revokeDevice(id: id) }
        #expect(relay.requests.isEmpty)
    }

    @Test("Relay error codes surface unchanged")
    func errorCodes() async throws {
        let relay = AdminRelay { request in
            request.path.hasSuffix("/status") ? .json(#"{"error":"insufficient_scope"}"#, status: 403) : .text("Bad gateway", status: 502)
        }
        await #expect(throws: ControllerClientError.http(status: 403, code: "insufficient_scope")) { _ = try await relay.client.status() }
        await #expect(throws: ControllerClientError.http(status: 502, code: "http_error")) { _ = try await relay.client.devices() }
    }

    // MARK: Decoding

    @Test("Devices decode every status and keep unknown values")
    func devicesDecodeLeniently() async throws {
        let relay = AdminRelay { _ in .json("""
        {"devices":[
          {"id":"dev-pending","name":"Hall iPad","status":"pending","online":true,"created_at":1,"updated_at":2,"features":[],"compatible":true},
          {"id":"dev-revoked","name":"Old iPad","status":"revoked","online":false,"features":["update.transactional"],"compatible":false,"compatibility_error":"Protocol 0.9","legacy_protocol":true,"new_field":[1,2]},
          {"id":"dev-future","name":"Next iPad","status":"quarantined","online":"yes"},
          {"name":"No identity"}
        ]}
        """) }
        let devices = try await relay.client.devices()
        #expect(devices.map(\.id) == ["dev-pending", "dev-revoked", "dev-future"], "A row without an id is skipped, not fatal")
        #expect(devices[0].status == .pending)
        #expect(devices[1].status == .revoked && !devices[1].compatible && devices[1].legacyProtocol)
        #expect(devices[1].supports(RelayAdminDevice.transactionalUpdateFeature))
        #expect(devices[2].status == .unrecognized("quarantined"))
        #expect(devices[2].online == false, "A mistyped optional value falls back")
    }

    @Test("Controllers decode client profile, telemetry and scopes leniently")
    func controllersDecode() async throws {
        let relay = AdminRelay { _ in .json("""
        {"controllers":[{"id":"ctl_a","name":"Field phone","platform":"ios","status":"active",
          "scopes":["screen.view","relay.admin","future.scope"],"authorization_revision":4,"created_at":10,
          "presence":"online","heartbeat_at":20,"open_sessions":2,"key_fingerprint":"fp",
          "client":{"model":"iPhone15,2","model_name":"iPhone 14 Pro","idiom":"phone","system_version":"17.2"},
          "telemetry":{"battery_level":81,"low_power":false,"thermal":"nominal"}},
         {"id":"ctl_b","name":"Lost tablet","platform":"android","status":"revoked","scopes":["screen.view"],"presence":"standby"}]}
        """) }
        let controllers = try await relay.client.controllers()
        #expect(controllers.count == 2)
        #expect(controllers[0].scopes == [.screenView, .relayAdmin])
        #expect(controllers[0].unrecognizedScopes == ["future.scope"])
        #expect(controllers[0].hasRelayAdmin)
        #expect(controllers[0].client?.modelName == "iPhone 14 Pro")
        #expect(controllers[0].client?.capabilities == [])
        #expect(controllers[0].telemetry?.batteryLevel == 81)
        #expect(controllers[1].status == .revoked && controllers[1].platform == "android")
        #expect(controllers[1].presence == .unrecognized("standby"))
    }

    @Test("Every list and detail model decodes the relay's fixtures")
    func remainingModelsDecode() async throws {
        let relay = AdminRelay { request in
            switch request.path.replacingOccurrences(of: RelayAdminClient.pathPrefix + "/", with: "") {
            case "updates": .json("""
                {"agent_version":"2","installed":"1.3.0","latest":"1.4.0","available":true,"checked_at":1700000000,
                 "phase":"recovery_required","job":{"target":"1.4.0","phase":"mystery","started_at":5},"policy":{"automatic":false,"hour_utc":99}}
                """)
            case "sessions": .json(#"{"sessions":[{"id":"sess_1","current":false,"expires_at":9,"created_at":1,"last_seen_at":2,"ip":"192.0.2.4","user_agent":"Mozilla/5.0","touch_points":5}]}"#)
            case "enrollments": .json(#"{"enrollments":[{"id":"enr_1","label":"","status":"active","created_at":1,"expires_at":4102444800},{"id":"enr_2","label":"Den","status":"burned","created_at":1,"expires_at":2}]}"#)
            case "guest-grants": .json(#"{"grants":[{"id":"g1","device_id":"dev-1","device_name":"Den iPad","label":"Guest","permissions":["screen.view"],"authorization_revision":2,"expires_at":9,"created_at":1,"claim_deadline":3,"status":"invited","connections":0,"allow_direct":false}],"permissions":["screen.view"]}"#)
            case "devices/dev-1/info": .json(#"{"model":"iPad Air","model_id":"iPad13,1","ios":"14.4","battery":"81%","brightness":0.5,"unexpected":true}"#)
            case "devices/dev-1/diagnostics": .json(#"{"categories":[{"title":"Network","fields":[{"label":"Wi-Fi","value":"connected"},{"label":"Retries","value":3},{"label":"VPN","value":false}]}]}"#)
            case "devices/dev-1/update-status": .json(#"{"phase":"downloading","terminal":false,"to_version":"0.4.0"}"#)
            case "devices/dev-1/local-access": .json(#"{"ok":true,"enabled":true,"mode":"lan","listen":"0.0.0.0:8080","restarting":false,"discovery":"advertising"}"#)
            default: .json(#"{"error":"not_found"}"#, status: 404)
            }
        }
        let updates = try await relay.client.hostUpdates()
        #expect(updates.phase == .recoveryRequired && updates.available)
        #expect(updates.job?.phase == .unrecognized("mystery"))
        #expect(updates.policy.hourUTC == 23, "Out-of-range hours are clamped")
        let sessions = try await relay.client.browserSessions()
        #expect(sessions.first?.touchPoints == 5)
        let enrollments = try await relay.client.enrollments()
        #expect(enrollments[0].neverExpires && enrollments[0].isActive)
        #expect(enrollments[1].status == .unrecognized("burned"))
        let grants = try await relay.client.guestGrants()
        #expect(grants.first?.status.isLive == true)
        let info = try await relay.client.deviceInfo(id: "dev-1")
        #expect(info.modelID == "iPad13,1" && info.brightness == 0.5)
        let diagnostics = try await relay.client.deviceDiagnostics(id: "dev-1")
        #expect(diagnostics.categories.first?.fields.map(\.value) == ["connected", "3", "No"])
        let status = try await relay.client.deviceUpdateStatus(id: "dev-1")
        #expect(status.phase == "downloading" && !status.isIdle)
        let access = try await relay.client.deviceLocalAccess(id: "dev-1")
        #expect(access.mode == .lan && access.enabled)
    }

    @Test("Audit detail fields flatten to strings")
    func auditDetailFields() throws {
        var entry = RelayAdminAuditEntry(id: 1, event: "history_retention_applied")
        entry.detail = #"{"controllers":2,"tokens":"3","purged":true,"nested":{"x":1}}"#
        #expect(entry.detailFields == ["controllers": "2", "tokens": "3", "purged": "true"])
        entry.detail = "not json"
        #expect(entry.detailFields.isEmpty)
    }

    // MARK: Capabilities

    @Test("Capabilities are read without credentials and gate administration")
    func capabilities() async throws {
        let relay = AdminRelay { request in
            request.path == "/v1/capabilities"
                ? .json(#"{"product":"rctl","component":"relay","relay":{"version":"1.4.0"},"protocol":{"major":1,"minor":6},"features":["admin.audit","controller.relay_admin_v1"]}"#)
                : .json("{}", status: 404)
        }
        let capabilities = try await relay.api.relayCapabilities(origin: relay.origin)
        #expect(capabilities.supportsRelayAdministration)
        #expect(capabilities.protocolVersion.minor == 6)
        let request = try #require(relay.requests.first)
        #expect(request.method == "GET")
        #expect(request.headers["Authorization"] == nil)
        #expect(request.headers["X-RCTL-Signature"] == nil)
        #expect(request.headers["Cookie"] == nil)
        await #expect(throws: ControllerClientError.insecureRelayOrigin) {
            _ = try await relay.api.relayCapabilities(origin: "http://relay.example")
        }
    }

    @Test("A device capabilities document is not a relay")
    func capabilitiesRejectDevice() async throws {
        let relay = AdminRelay { _ in
            .json(#"{"product":"rctl","component":"daemon","daemon":{"version":"0.3"},"browser":{"version":"0.3"},"protocol":{"major":1,"minor":0},"features":[]}"#)
        }
        await #expect(throws: ControllerClientError.invalidResponse) { _ = try await relay.api.relayCapabilities(origin: relay.origin) }
    }

    // MARK: Device package

    @Test("Packages stream to the caller's file with a sanitized name")
    func packageDownload() async throws {
        let payload = Data((0..<200_000).map { UInt8($0 % 251) })
        let relay = AdminRelay { _ in
            .binary(payload, headers: ["Content-Disposition": #"attachment; filename="../../rctl-relay-device_0.4.0_iphoneos-arm.deb""#])
        }
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file) }
        let package = try await relay.client.downloadDevicePackage(deviceName: "", architecture: .rootful, label: nil, ttlSeconds: 1800, to: file)
        #expect(package.filename == "rctl-relay-device_0.4.0_iphoneos-arm.deb")
        #expect(package.byteCount == Int64(payload.count))
        #expect(try Data(contentsOf: file) == payload)
        let request = try #require(relay.requests.first)
        #expect(request.path == "/api/controller/admin/device-package")
        #expect(String(decoding: request.body, as: UTF8.self) == #"{"architecture":"iphoneos-arm","device_name":"Device","ttl_seconds":1800}"#)
    }

    @Test("An oversized package is refused before its body and leaves no file")
    func packageLimit() async throws {
        let relay = AdminRelay { _ in
            .binary(Data([1, 2, 3]), headers: ["Content-Length": String(RelayAdminClient.packageLimit + 1)], finishes: false)
        }
        let file = temporaryFile()
        await #expect(throws: ControllerClientError.responseTooLarge) {
            _ = try await relay.client.downloadDevicePackage(deviceName: "iPad", architecture: nil, label: nil, ttlSeconds: 1800, to: file)
        }
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test("A streamed body crossing the bound removes the partial file", arguments: requestDelegations)
    func streamedLimit(_ delegation: RequestDelegation) async throws {
        let relay = AdminRelay { _ in .binary(Data(repeating: 7, count: 4096), finishes: false) }
        let file = temporaryFile()
        let request = URLRequest(url: URL(string: relay.origin + "/stream")!)
        let operation = BoundedControllerRequest(session: relay.session, request: request, limit: 1024,
                                                 delegation: delegation, destination: .file(file))
        await #expect(throws: ControllerClientError.responseTooLarge) {
            _ = try await withCheckedThrowingContinuation { operation.start($0) }
        }
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test("Package errors decode the relay's code")
    func packageError() async throws {
        let relay = AdminRelay { _ in .json(#"{"error":"device_package_busy"}"#, status: 429) }
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file) }
        await #expect(throws: ControllerClientError.http(status: 429, code: "device_package_busy")) {
            _ = try await relay.client.downloadDevicePackage(deviceName: "iPad", architecture: nil, label: nil, ttlSeconds: 1800, to: file)
        }
    }

    @Test("Package filenames are sanitized", arguments: [
        (#"attachment; filename="rctl-device.deb""#, "rctl-device.deb"),
        (#"attachment; filename=rctl_0.4.0.deb"#, "rctl_0.4.0.deb"),
        (#"attachment; filename=rctl_0.5.0+relay_iphoneos-arm.deb"#, "rctl_0.5.0+relay_iphoneos-arm.deb"),
        (#"attachment; filename="rctl_0.5.0~beta1+relay_iphoneos-arm64.deb""#, "rctl_0.5.0~beta1+relay_iphoneos-arm64.deb"),
        (#"attachment; filename="/etc/passwd""#, "rctl-device.deb"),
        (#"attachment; filename="C:\\temp\\kit.deb""#, "kit.deb"),
        (#"attachment; filename="script.sh""#, "rctl-device.deb"),
        (#"attachment; filename=".deb""#, "rctl-device.deb"),
        (#"attachment; filename="name with space.deb""#, "rctl-device.deb"),
        (#"attachment; filename*=UTF-8''rctl%2Dpkg.deb; filename="x.deb""#, "rctl-pkg.deb"),
        ("inline", "rctl-device.deb"),
    ])
    func filenameSanitization(_ header: String, _ expected: String) {
        #expect(RelayAdminClient.packageFilename(contentDisposition: header) == expected)
    }

    @Test("Missing Content-Disposition falls back")
    func filenameFallback() {
        #expect(RelayAdminClient.packageFilename(contentDisposition: nil) == "rctl-device.deb")
    }

    @Test("Every package failure removes the caller's file, written or not")
    func packageFailuresRemoveTheFile() async throws {
        let busy = AdminRelay { _ in .json(#"{"error":"device_package_busy"}"#, status: 429) }
        let refused = temporaryFile()
        FileManager.default.createFile(atPath: refused.path, contents: nil)
        await #expect(throws: ControllerClientError.http(status: 429, code: "device_package_busy")) {
            _ = try await busy.client.downloadDevicePackage(deviceName: "iPad", architecture: nil, label: nil, ttlSeconds: 1800, to: refused)
        }
        #expect(!FileManager.default.fileExists(atPath: refused.path), "An error status streams nothing, yet the prepared file goes")

        let empty = AdminRelay { _ in .binary(Data()) }
        let emptyFile = temporaryFile()
        await #expect(throws: ControllerClientError.invalidResponse) {
            _ = try await empty.client.downloadDevicePackage(deviceName: "iPad", architecture: nil, label: nil, ttlSeconds: 1800, to: emptyFile)
        }
        #expect(!FileManager.default.fileExists(atPath: emptyFile.path))

        let payload = AdminRelay { _ in .binary(Data(repeating: 9, count: 4096)) }
        let cancelled = temporaryFile()
        FileManager.default.createFile(atPath: cancelled.path, contents: nil)
        let download = Task {
            try await payload.client.downloadDevicePackage(deviceName: "iPad", architecture: nil, label: nil, ttlSeconds: 1800, to: cancelled)
        }
        download.cancel()
        await #expect(throws: CancellationError.self) { _ = try await download.value }
        #expect(!FileManager.default.fileExists(atPath: cancelled.path), "A cancelled download never leaves a credential behind")
    }

    @Test("Cancelling a package mid-stream removes the partial file", arguments: requestDelegations)
    func packageCancelledWhileStreaming(_ delegation: RequestDelegation) async throws {
        let relay = AdminRelay { _ in .binary(Data(repeating: 5, count: 2048), finishes: false) }
        let file = temporaryFile()
        let request = URLRequest(url: URL(string: relay.origin + "/stream")!)
        let operation = BoundedControllerRequest(session: relay.session, request: request, limit: 1 << 20,
                                                 delegation: delegation, destination: .file(file))
        let transfer = Task {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { operation.start($0) }
            } onCancel: { operation.cancel() }
        }
        let deadline = Date().addingTimeInterval(5)
        while (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) != 2048, Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(FileManager.default.fileExists(atPath: file.path), "The body was streaming")
        transfer.cancel()
        await #expect(throws: CancellationError.self) { _ = try await transfer.value }
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    // MARK: Acknowledgements and scopes

    @Test("Acknowledgements accept an empty body or a JSON object, nothing else")
    func acknowledgementBodies() async throws {
        let empty = AdminRelay { _ in .text("", status: 200) }
        try await empty.client.approveDevice(id: "dev-1")
        let object = AdminRelay { _ in .json("{}") }
        try await object.client.revokeBrowserSession(id: "ses_1")
        let page = AdminRelay { _ in .text("<html>sign in to the proxy</html>", status: 200) }
        await #expect(throws: ControllerClientError.invalidResponse) { try await page.client.deleteDevice(id: "dev-1") }
        let refused = AdminRelay { _ in .json(#"{"error":"device_offline"}"#, status: 409) }
        await #expect(throws: ControllerClientError.http(status: 409, code: "device_offline")) {
            try await refused.client.respringDevice(id: "dev-1")
        }
    }

    @Test("Permission edits send the complete raw scope set, unknown scopes included")
    func permissionsKeepUnrecognizedScopes() async throws {
        let relay = AdminRelay { _ in
            .json(#"{"ok":true,"scopes":["screen.view","relay.admin","future.scope"],"authorization_revision":9,"changed":true}"#)
        }
        let result = try await relay.client.updateControllerPermissions(
            id: "ctl_peer", scopes: ["screen.view", "relay.admin", "future.scope"], expectedRevision: 8)
        #expect(result.unrecognizedScopes == ["future.scope"])
        let request = try #require(relay.requests.first)
        #expect(String(decoding: request.body, as: UTF8.self) == #"{"expected_revision":8,"scopes":["screen.view","relay.admin","future.scope"]}"#)
    }

    @Test("Revocation and permission edits report the device confirmation, and older relays report nothing")
    func controllerDisconnectConfirmation() async throws {
        let current = AdminRelay { request in
            switch request.path {
            case "/api/controller/admin/controllers/ctl_peer/revoke": .json(#"{"ok":true,"disconnect_confirmed":false}"#)
            default: .json(#"{"ok":true,"scopes":["screen.view"],"authorization_revision":3,"changed":true,"disconnect_confirmed":true}"#)
            }
        }
        #expect(try await current.client.revokeController(id: "ctl_peer").disconnectConfirmed == false)
        #expect(try await current.client.updateControllerPermissions(id: "ctl_peer", scopes: ["screen.view"], expectedRevision: 2)
            .disconnectConfirmed == true)
        let older = AdminRelay { request in
            switch request.path {
            case "/api/controller/admin/controllers/ctl_peer/revoke": .json(#"{"ok":true}"#)
            default: .json(#"{"ok":true,"scopes":["screen.view"],"authorization_revision":3,"changed":true}"#)
            }
        }
        #expect(try await older.client.revokeController(id: "ctl_peer").disconnectConfirmed == nil)
        #expect(try await older.client.updateControllerPermissions(id: "ctl_peer", scopes: ["screen.view"], expectedRevision: 2)
            .disconnectConfirmed == nil)
        let empty = AdminRelay { _ in .text("", status: 200) }
        #expect(try await empty.client.revokeController(id: "ctl_peer").disconnectConfirmed == nil)
        let malformed = AdminRelay { _ in .json(#"{"ok":true,"disconnect_confirmed":"yes"}"#) }
        #expect(try await malformed.client.revokeController(id: "ctl_peer").disconnectConfirmed == nil)
        let html = AdminRelay { _ in .text("<html></html>", status: 200) }
        await #expect(throws: ControllerClientError.invalidResponse) { try await html.client.revokeController(id: "ctl_peer") }
    }

    @Test("Pairing codes never describe their secret")
    func pairingPayloadIsRedacted() throws {
        let secret = String(repeating: "q", count: 40)
        let json = #"{"v":1,"origin":"https://relay.example","pairing_id":"pair_x","secret":"\#(secret)","expires_at":1,"protocol_major":1,"relay_id":"\#(String(repeating: "r", count: 32))"}"#
        let payload = try JSONDecoder().decode(ControllerPairingPayload.self, from: Data(json.utf8))
        var dumped = ""
        dump(payload, to: &dumped)
        for text in [String(describing: payload), String(reflecting: payload), "\(payload)", dumped] {
            #expect(!text.contains(secret), "\(text)")
        }
    }

    private func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("rctl-test-\(UUID().uuidString).deb")
    }
}

// MARK: - Relay double

/// A scripted relay on a unique host, so suites run in parallel without
/// sharing state. Records each request with its drained body.
final class AdminRelay: @unchecked Sendable {
    struct Recorded {
        var method: String
        var path: String
        var query: String
        var headers: [String: String]
        var body: Data
    }

    enum Reply {
        case json(String, status: Int = 200)
        case text(String, status: Int)
        case binary(Data, headers: [String: String] = [:], finishes: Bool = true)
    }

    let origin: String
    let session: URLSession
    let api: ControllerAPIClient
    let key: ControllerSigningKey
    private let lock = NSLock()
    private var recorded: [Recorded] = []
    fileprivate let respond: @Sendable (Recorded) -> Reply

    init(_ respond: @escaping @Sendable (Recorded) -> Reply) {
        let host = "r\(UUID().uuidString.lowercased().prefix(12)).relay.example"
        origin = "https://\(host)"
        self.respond = respond
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AdminRelayProtocol.self]
        session = URLSession(configuration: configuration)
        api = ControllerAPIClient(session: session)
        var scalar = Data(repeating: 0, count: 32)
        scalar[31] = 1
        key = try! ControllerSigningKey(softwareRawRepresentation: scalar) // swiftlint:disable:this force_try
        AdminRelayProtocol.register(self, host: host)
    }

    deinit {
        session.invalidateAndCancel()
    }

    var client: RelayAdminClient {
        RelayAdminClient(api: api, credentials: ControllerRequestCredentials(
            origin: origin, accessToken: "cat_example.secret-value", signingKey: key))
    }

    var requests: [Recorded] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    fileprivate func record(_ request: Recorded) {
        lock.lock()
        recorded.append(request)
        lock.unlock()
    }

    /// Re-derives the rctl-request-v1 proof from what actually went on the wire.
    func verifiesSignature(of request: Recorded) throws -> Bool {
        let message = [
            "rctl-request-v1", "cat_example",
            request.headers["X-RCTL-Timestamp"] ?? "", request.headers["X-RCTL-Nonce"] ?? "",
            request.method, request.path, request.query,
            Data(SHA256.hash(data: request.body)).base64URLEncodedString,
        ].joined(separator: "\n")
        guard let encoded = request.headers["X-RCTL-Signature"], let der = Data(base64URLString: encoded) else { return false }
        let signature = try P256.Signing.ECDSASignature(derRepresentation: der)
        let publicKey = try P256.Signing.PublicKey(x963Representation: key.publicKeySPKIDER.suffix(65))
        return publicKey.isValidSignature(signature, for: SHA256.hash(data: Data(message.utf8)))
    }
}

private final class AdminRelayProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var relays: [String: WeakRelay] = [:]

    private struct WeakRelay { weak var relay: AdminRelay? }

    static func register(_ relay: AdminRelay, host: String) {
        lock.lock()
        relays[host] = WeakRelay(relay: relay)
        lock.unlock()
    }

    private static func relay(for host: String?) -> AdminRelay? {
        lock.lock()
        defer { lock.unlock() }
        return host.flatMap { relays[$0]?.relay }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let relay = Self.relay(for: url.host) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let recorded = AdminRelay.Recorded(
            method: request.httpMethod ?? "GET",
            path: components?.percentEncodedPath ?? url.path,
            query: components?.percentEncodedQuery ?? "",
            headers: request.allHTTPHeaderFields ?? [:],
            body: request.drainedBody
        )
        relay.record(recorded)
        let reply = relay.respond(recorded)
        let status: Int
        var headers: [String: String]
        let body: Data
        var finishes = true
        switch reply {
        case let .json(text, code):
            (status, headers, body) = (code, ["Content-Type": "application/json"], Data(text.utf8))
        case let .text(text, code):
            (status, headers, body) = (code, ["Content-Type": "text/plain"], Data(text.utf8))
        case let .binary(data, extra, finish):
            status = 200
            headers = ["Content-Type": "application/vnd.debian.binary-package"].merging(extra) { _, new in new }
            body = data
            finishes = finish
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        var offset = 0
        while offset < body.count {
            let end = min(body.count, offset + 16_384)
            client?.urlProtocol(self, didLoad: body.subdata(in: offset..<end))
            offset = end
        }
        if finishes { client?.urlProtocolDidFinishLoading(self) }
    }
}

private extension URLRequest {
    /// URLProtocol receives upload bodies as a stream.
    var drainedBody: Data {
        if let httpBody { return httpBody }
        guard let stream = httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}
