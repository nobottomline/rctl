import Foundation
import RctlClient

/// A relay administration error as the user sees it: one plain sentence that
/// says what happened and what to do next. The relay's snake_case code is kept
/// for logic and accessibility hints, never shown as text.
struct RelayAdminFailure: Error, Equatable, Sendable {
    let message: String
    let status: Int?
    let code: String?
    /// Task cancellation or a superseded request: nothing to tell the user.
    let isSilent: Bool

    init(message: String, status: Int? = nil, code: String? = nil, isSilent: Bool = false) {
        self.message = message
        self.status = status
        self.code = code
        self.isSilent = isSilent
    }

    init(_ error: Error) {
        if let failure = error as? RelayAdminFailure {
            self = failure
            return
        }
        // Only task cancellation is silent. The relay transport reports task
        // cancellation as `CancellationError`; a `URLError.cancelled` reaching
        // here is an authentication challenge it refused (proxy sign-in,
        // client certificate), which the user needs to hear about.
        if error is CancellationError {
            self.init(message: "", isSilent: true)
            return
        }
        switch error {
        case let ControllerClientError.http(status, code):
            self.init(message: Self.message(status: status, code: code), status: status, code: code)
        default:
            self.init(message: Self.message(for: error))
        }
    }

    static let alreadyRunning = RelayAdminFailure(message: "", isSilent: true)

    /// A confirmed action whose relay is no longer the selected one: dropped
    /// without a word, like a cancelled task.
    static let relayChanged = RelayAdminFailure(message: "", isSilent: true)

    /// The selected relay no longer lets this phone administer it.
    var revokesAdministration: Bool {
        status == 403 && code == "insufficient_scope"
    }

    /// A compare-and-swap conflict: someone else changed the item first.
    var isConflict: Bool {
        status == 409 && ["controller_permissions_changed", "guest_permissions_changed"].contains(code ?? "")
    }

    /// Spoken after the message, so VoiceOver users can quote the code to the
    /// relay operator without it ever appearing on screen.
    var accessibilityHint: String? {
        guard let code, !code.isEmpty, code != "http_error" else { return nil }
        return "Relay code \(code.replacingOccurrences(of: "_", with: " "))."
    }

    // MARK: - Copy

    /// Codes the browser admin handles, plus every relay and device code the
    /// native endpoints document. Unknown codes fall back to the HTTP status.
    static func message(status: Int, code: String) -> String {
        if let message = codeMessages[code] { return message }
        return statusMessage(status)
    }

    private static let codeMessages: [String: String] = [
        // Authority
        "insufficient_scope": "This phone can no longer administer the relay. Ask the relay owner to grant access again in the browser admin.",
        "relay_admin_requires_browser": "Only the browser admin can grant or remove relay administration.",
        "rate_limited": "Too many requests in a short time. Wait a moment and try again.",
        "not_found": "This item no longer exists on the relay. Refresh and try again.",
        "invalid_request": "The relay did not accept this request. Check the values and try again.",
        "invalid_json": "The relay did not accept this request. Check the values and try again.",
        "json_required": "The relay did not accept this request. Update the app and try again.",
        "invalid_update_origin": "The relay did not accept this request. Update the app and try again.",
        "ambiguous_credentials": "The relay refused a request that carried two kinds of sign-in. Try again; update the app if this continues.",
        "origin_rejected": "The relay refused this request because of where it came from. Update the app and try again.",
        "invalid_before_id": "The relay could not load older activity. Refresh and try again.",
        "controller_scopes_unreadable": "The relay could not read this phone's permissions. Check the relay, then try again.",
        // Browser sessions
        "session_recently_authenticated": "This browser signed in during the last ten minutes. Sign it out from a browser, or try again once ten minutes have passed.",
        // Devices
        "device_offline": "The device is offline. Wait for it to reconnect to the relay and try again.",
        "device_not_approved": "Approve the device before using this action.",
        "device_unreachable": "The relay could not reach the device. Try again in a moment.",
        "device_timeout": "The device did not answer in time. Try again in a moment.",
        "device_rejected_request": "The device rejected the request.",
        "device_failed": "The device could not complete the request. Try again in a moment.",
        "device_busy": "The device is busy with other requests. Try again in a moment.",
        "device_response_too_large": "The device answered with more data than the relay accepts.",
        "invalid_device_response": "The device sent an answer the relay cannot read. Update the device and try again.",
        "invalid_local_access_request": "The relay did not accept the local network setting. Update the app and try again.",
        "invalid_respring_request": "The relay did not accept the restart request. Update the app and try again.",
        "device_local_access_not_supported": "This device's rctl version cannot change local network access. Update the device first.",
        // The device refuses Relay only until its own connection to an
        // approved relay works, so turning off LAN cannot lock the owner out.
        "approved_relay_required": "The device keeps LAN access on until its own connection to an approved relay is working, so turning it off cannot lock you out. Check the device’s relay connection, then try again.",
        "protocol_major_mismatch": "The device uses a protocol this relay does not support. Update it with a package instead.",
        "device_updater_not_supported": "This device cannot install updates remotely. Update it with a package instead.",
        "device_already_current": "The device already runs the target version.",
        "device_update_not_newer": "The available release is not newer than the version on the device.",
        "update_manifest_not_configured": "Device updates are not configured on this relay.",
        "device_confirmation_failed": "The device did not confirm the action. Try again.",
        "device_update_start_failed": "The device could not start the update. Try again.",
        // Enrollment and packages
        "enrollment_active": "Revoke the token before deleting it.",
        "device_package_unavailable": "This relay cannot build device packages right now. Create a token for the manual install instead.",
        "device_package_busy": "Another device package is being built. Try again in a moment.",
        "unsupported_package_architecture": "This relay has no package for that jailbreak type.",
        "invalid_device_package_request": "The relay did not accept the package settings. Check the device name and try again.",
        // Controllers
        "controller_active": "Revoke access before deleting a controller.",
        "controller_permissions_changed": "Controller access changed elsewhere. Reload before saving.",
        "controller_revoked": "This controller is no longer authorized.",
        // Guest access
        "guest_permissions_changed": "Access changed in another session. Reload the permissions and try again.",
        "guest_grant_active": "Revoke this guest access before deleting it.",
        "invalid_guest_grant": "The relay did not accept these guest settings. Check them and try again.",
        "device_guest_access_not_supported": "This device does not support temporary guest access. Update the device first.",
        "device_guest_operations_not_supported": "This device supports only view, touch, keyboard and button access for guests. Update the device to allow more.",
        "webrtc_disabled": "Guest access needs live video, which is turned off on this relay.",
        "turn_unavailable": "This relay has no TURN server for guests. Turn on Allow direct connection, or add TURN to the relay.",
        "guest_https_required": "Guest links need the relay to use an HTTPS address.",
        "guest_grant_limit": "This relay already has the maximum number of live guest links. Revoke one that is no longer needed and try again.",
        // Relay server updates
        "host_updates_not_managed": "Server updates are not managed by the setup wizard on this relay.",
        "update_request_rejected": "The relay's updater refused the request. Check the relay's update status, then try again.",
        "host_updater_unavailable": "The relay could not reach its updater. Check that the updater is running, then try again.",
        "invalid_updater_response": "The relay's updater sent an answer the relay cannot read. Check the updater, then try again.",
    ]

    private static func statusMessage(_ status: Int) -> String {
        switch status {
        case 400, 422: "The relay did not accept this request. Check the values and try again."
        case 401: "The relay ended this phone's session. Pull to refresh, or pair the phone again if this continues."
        case 403: "The relay refused this action for this phone."
        case 404: "This item no longer exists on the relay. Refresh and try again."
        case 409: "Something changed on the relay. Refresh and try again."
        case 413: "The request was too large for the relay."
        case 429: "Too many requests in a short time. Wait a moment and try again."
        case 500...599: "The relay had a problem completing this request. Try again in a moment."
        default: "The relay could not complete this request."
        }
    }

    static func message(for error: Error) -> String {
        switch error {
        case ControllerClientError.invalidResponse:
            "The relay sent an answer this app cannot read. Update the app or the relay."
        case ControllerClientError.responseTooLarge:
            "The relay's answer was larger than this app accepts."
        case ControllerClientError.corruptCredential, ControllerClientError.keyUnavailable:
            "This phone's relay credential is missing or damaged. Pair the phone with the relay again."
        case ControllerClientError.insecureRelayOrigin:
            "Relay administration requires an HTTPS relay."
        case let error as CocoaError where error.isFileError:
            "The download could not be saved on this phone. Free some space and try again."
        case let error as URLError where error.code == .cancelled:
            "The relay asked for a sign-in this app does not support, such as a proxy password or a client certificate. Check how the relay is reached, then try again."
        default:
            ControllerAppModel.message(for: error)
        }
    }
}

private extension CocoaError {
    var isFileError: Bool {
        (CocoaError.Code.fileNoSuchFile.rawValue...CocoaError.Code.fileWriteVolumeReadOnly.rawValue).contains(code.rawValue)
    }
}
