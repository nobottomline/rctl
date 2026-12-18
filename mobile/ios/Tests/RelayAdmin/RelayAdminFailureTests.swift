import Foundation
import RctlClient
import XCTest
@testable import Rctl

/// Administration errors read as plain sentences, never as relay codes.
final class RelayAdminFailureTests: XCTestCase {
    private static let documentedCodes: [(Int, String)] = [
        (403, "insufficient_scope"), (403, "relay_admin_requires_browser"), (429, "rate_limited"), (404, "not_found"),
        (400, "ambiguous_credentials"), (403, "origin_rejected"), (400, "invalid_before_id"), (500, "controller_scopes_unreadable"),
        (415, "json_required"), (403, "invalid_update_origin"), (409, "session_recently_authenticated"),
        (404, "device_offline"), (403, "device_not_approved"), (502, "device_unreachable"), (504, "device_timeout"),
        (400, "device_rejected_request"), (502, "device_failed"), (503, "device_busy"), (502, "device_response_too_large"),
        (502, "invalid_device_response"), (400, "invalid_local_access_request"), (400, "invalid_respring_request"),
        (409, "device_local_access_not_supported"), (409, "approved_relay_required"), (409, "protocol_major_mismatch"), (409, "device_updater_not_supported"),
        (409, "device_already_current"), (409, "device_update_not_newer"), (503, "update_manifest_not_configured"),
        (502, "device_confirmation_failed"), (502, "device_update_start_failed"), (409, "enrollment_active"),
        (503, "device_package_unavailable"), (429, "device_package_busy"), (400, "unsupported_package_architecture"),
        (400, "invalid_device_package_request"), (409, "controller_active"), (409, "controller_permissions_changed"),
        (409, "controller_revoked"), (409, "guest_permissions_changed"), (409, "guest_grant_active"), (400, "invalid_guest_grant"),
        (409, "device_guest_access_not_supported"), (409, "device_guest_operations_not_supported"), (409, "webrtc_disabled"),
        (503, "turn_unavailable"), (409, "guest_https_required"), (409, "guest_grant_limit"), (503, "host_updates_not_managed"),
        (409, "update_request_rejected"), (503, "host_updater_unavailable"), (502, "invalid_updater_response"),
    ]

    func testEveryDocumentedCodeHasASentence() {
        for (status, code) in Self.documentedCodes {
            let failure = RelayAdminFailure(ControllerClientError.http(status: status, code: code))
            XCTAssertFalse(failure.message.isEmpty, code)
            XCTAssertFalse(failure.message.contains(code), "\(code) must not appear in the text")
            XCTAssertFalse(failure.message.contains("_"), "\(code): \(failure.message)")
            XCTAssertTrue(failure.message.hasSuffix("."), "\(code): \(failure.message)")
            XCTAssertFalse(failure.message.contains("!"), code)
            XCTAssertEqual(failure.code, code)
        }
    }

    func testUnknownCodesFallBackToTheStatus() {
        for status in [400, 401, 403, 404, 409, 413, 429, 500, 502, 503, 418] {
            let failure = RelayAdminFailure(ControllerClientError.http(status: status, code: "brand_new_code"))
            XCTAssertFalse(failure.message.contains("_"), "\(status)")
            XCTAssertFalse(failure.message.contains("\(status)"), "Status numbers are not shown either")
        }
        XCTAssertEqual(RelayAdminFailure(ControllerClientError.http(status: 409, code: "brand_new_code")).message,
                       "Something changed on the relay. Refresh and try again.")
    }

    func testTheCodeIsOnlyAnAccessibilityHint() {
        let failure = RelayAdminFailure(ControllerClientError.http(status: 409, code: "controller_active"))
        XCTAssertEqual(failure.accessibilityHint, "Relay code controller active.")
        XCTAssertNil(RelayAdminFailure(ControllerClientError.http(status: 502, code: "http_error")).accessibilityHint)
    }

    func testTransportAndLocalErrors() {
        XCTAssertEqual(RelayAdminFailure(URLError(.notConnectedToInternet)).message, ControllerAppModel.relayUnreachableMessage)
        XCTAssertEqual(RelayAdminFailure(URLError(.timedOut)).message, ControllerAppModel.relayTimeoutMessage)
        XCTAssertTrue(RelayAdminFailure(ControllerClientError.invalidResponse).message.contains("cannot read"))
        XCTAssertTrue(RelayAdminFailure(CancellationError()).isSilent)
    }

    /// The transport turns task cancellation into `CancellationError`; a
    /// cancelled URL load is a refused sign-in challenge and must be heard.
    func testARefusedSignInChallengeIsReported() {
        let failure = RelayAdminFailure(URLError(.cancelled))
        XCTAssertFalse(failure.isSilent)
        XCTAssertEqual(failure.message, "The relay asked for a sign-in this app does not support, such as a proxy password or a client certificate. Check how the relay is reached, then try again.")
    }

    /// Local access and respring share the code with updates.
    func testDeviceConfirmationCopyFitsEveryAction() {
        XCTAssertEqual(RelayAdminFailure(ControllerClientError.http(status: 502, code: "device_confirmation_failed")).message,
                       "The device did not confirm the action. Try again.")
    }

    func testClassifications() {
        XCTAssertTrue(RelayAdminFailure(ControllerClientError.http(status: 403, code: "insufficient_scope")).revokesAdministration)
        XCTAssertTrue(RelayAdminFailure(ControllerClientError.http(status: 409, code: "guest_permissions_changed")).isConflict)
        XCTAssertFalse(RelayAdminFailure(ControllerClientError.http(status: 409, code: "controller_active")).isConflict)
    }
}
