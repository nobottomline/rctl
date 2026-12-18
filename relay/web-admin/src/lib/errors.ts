import { ApiError } from "./api"

/**
 * The relay answers with stable codes (`device_offline`), meant for logs and
 * scripts. The screen says the same thing in words: a code listed here by
 * name, anything else by its HTTP status. Use `errorText(err)` wherever an
 * error reaches the screen, never `err.message` (that is the bare code).
 */
const MESSAGES: Record<string, string> = {
  // Sign-in and session
  invalid_secret: "That admin secret is not recognized.",
  unauthorized: "Your session ended. Sign in again.",
  rate_limited: "Too many attempts. Wait a minute and try again.",
  origin_rejected: "This request came from another site and was refused.",
  invalid_update_origin: "This request came from another site and was refused.",
  // Devices
  device_not_found: "This device is no longer on the relay.",
  pending_device_not_found: "This device is no longer waiting for approval.",
  device_offline: "The device is offline.",
  device_timeout: "The device did not answer in time.",
  device_not_approved: "Approve the device first.",
  device_already_current: "The device already runs this release.",
  device_update_not_newer: "The device already runs this release or a newer one.",
  device_updater_not_supported: "This device's package cannot update itself. Install the update by hand.",
  device_update_start_failed: "The device could not start the update.",
  update_manifest_not_configured: "Device updates are not configured on this relay.",
  device_confirmation_failed: "The device did not confirm the change.",
  bad_device_response: "The device sent an answer the relay could not read.",
  device_write_failed: "The relay could not reach the device.",
  device_guest_access_not_supported: "This device does not support guest access. Update it first.",
  device_guest_operations_not_supported: "This device does not support these guest permissions. Update it first.",
  // Packages and enrollment
  device_package_unavailable: "No device package is available on this relay.",
  device_package_busy: "Another package is being built. Try again in a moment.",
  unsupported_package_architecture: "This relay has no package for that architecture.",
  enrollment_not_found: "This enrollment token no longer exists.",
  enrollment_active: "Revoke the token before deleting it.",
  invalid_expiry: "Choose a valid expiry.",
  // Controllers
  controller_not_found: "This controller no longer exists.",
  controller_active: "Revoke the controller before deleting it.",
  controller_revoked: "This controller was revoked.",
  controller_permissions_changed: "Permissions changed meanwhile. Review them and save again.",
  pairing_not_found: "This pairing code no longer exists.",
  pairing_already_used: "This pairing code was already used.",
  invalid_name: "Enter a name.",
  invalid_scopes: "Choose at least one valid permission.",
  // Guest access
  guest_grant_active: "End or revoke this access before removing it.",
  guest_grant_limit: "This device has as many guest links as it can hold. Revoke one first.",
  guest_permissions_changed: "Permissions changed meanwhile. Review them and save again.",
  guest_https_required: "Guest links need the relay to be reached over HTTPS.",
  invalid_permissions: "Choose at least one valid permission.",
  invalid_guest_grant: "The relay refused this link. Check the name and duration.",
  turn_unavailable: "This relay has no TURN server. Allow a direct connection, or set up TURN.",
  webrtc_disabled: "WebRTC is turned off on this relay, so guests cannot connect.",
  // Sessions
  session_not_found: "This session already ended.",
  end_current_session_first: "Sign out of this session instead.",
  // Server updates
  host_updates_not_managed: "Server updates are not managed by the setup wizard.",
  host_updater_unavailable: "The update service is not answering. The relay may be restarting.",
  invalid_updater_response: "The update service sent an answer the relay could not read.",
  // Requests
  invalid_request: "The relay refused this request.",
  invalid_json: "The relay refused this request.",
  body_too_large: "That is more than the relay accepts.",
}

const BY_STATUS: [number, string][] = [
  [401, "Your session ended. Sign in again."],
  [403, "You are not allowed to do this."],
  [404, "This no longer exists."],
  [409, "This changed meanwhile. Refresh and try again."],
  [429, "Too many requests. Wait a minute and try again."],
  [502, "The relay could not reach the device."],
  [503, "The relay is busy or restarting. Try again in a moment."],
  [504, "The device did not answer in time."],
]

/** What to tell a person about an error, in a sentence. */
export function errorText(error: unknown, fallback = "Something went wrong."): string {
  if (error instanceof ApiError) {
    const known = MESSAGES[error.code]
    if (known) return known
    const byStatus = BY_STATUS.find(([status]) => status === error.status)?.[1]
    if (byStatus) return byStatus
    if (error.status >= 500) return "The relay could not finish this. Try again."
    return fallback
  }
  // fetch() itself failed: the relay is unreachable (restart, network).
  if (error instanceof TypeError) return "The relay is unreachable. Check the connection and try again."
  return fallback
}
