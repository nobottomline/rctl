import type { ActorContext, ActorInfo } from "@/lib/actors"
import { humanizeEvent, rfc3339ToSec, shortId } from "@/lib/format"
import { GUEST_PERMISSIONS } from "@/lib/guestPermissions.generated"
import { scopeLabel } from "@/lib/scopes"
import {
  controllerName,
  deviceName,
  entryDetail,
  grantName,
  str,
} from "@/features/activity/model"
import type { AuditEntry } from "@/types"

/*
 * An entry in words, for the inspector: one sentence saying who did what
 * to what, and the facts in its detail that a person can read (names,
 * modes, permission changes), leaving identifiers to the raw payload.
 */

/** The actor as the subject of a sentence. */
function subject(actor: ActorInfo | null, e: AuditEntry): string {
  if (!actor) return e.ip ? `Someone at ${e.ip}` : "Someone"
  switch (actor.kind) {
    case "admin":
      return actor.label === "Admin session" ? "An admin" : `An admin using ${actor.label.replace(" · ", " on ")}`
    case "controller":
      return actor.label
    case "guest":
      return actor.label === "Guest" ? "A guest" : `The guest of “${actor.label}”`
    case "system":
      return "The relay"
    default:
      return actor.label
  }
}

const plural = (n: unknown, word: string) => `${Number(n) || 0} ${word}${Number(n) === 1 ? "" : "s"}`

const FAIL_REASON: Record<string, string> = {
  invalid_secret: "the wrong admin secret",
  invalid_json: "a malformed request",
}

export function summarize(e: AuditEntry, actor: ActorInfo | null, ctx: ActorContext): string {
  const d = entryDetail(e) ?? {}
  const who = subject(actor, e)
  const grantId = str(d.grant_id)
  const liveGrant = grantId ? ctx.grants.get(grantId) : undefined
  const deviceId = str(d.device_id) ?? str(d.claimed_device_id) ?? (e.actor_kind === "device" ? e.actor_id : undefined)
  // Guest events name the link, not the device; the link knows its device.
  const device = deviceId ? deviceName(deviceId, e, ctx) : (liveGrant?.device_name ?? "a device")
  const controllerId = str(d.controller_id)
  const controller = controllerId ? controllerName(controllerId, e, ctx) : "a controller"
  const grant = grantId ? grantName(grantId, ctx) : "a guest link"
  const grantRef = grant === "a guest link" ? grant : `the guest link “${grant}”`

  switch (e.event) {
    case "admin_login_succeeded":
      return `${who} signed in.`
    case "admin_login_failed":
      return `${e.ip ? `Someone at ${e.ip}` : "Someone"} tried to sign in with ${FAIL_REASON[str(d.reason) ?? ""] ?? "credentials the relay refused"}.`
    case "admin_logout":
      return `${who} signed out.`
    case "admin_session_revoked":
      return d.current_revoked === true ? `${who} signed their own session out.` : `${who} signed another admin session out.`
    case "admin_other_sessions_revoked":
      return `${who} signed out ${plural(d.revoked, "other session")}.`
    case "admin_all_sessions_revoked":
      return `${who} signed out every admin session (${plural(d.revoked, "session")}).`
    case "admin_device_approved":
      return `${who} approved ${device}.`
    case "admin_device_revoked":
      return `${who} revoked the access of ${device}.`
    case "admin_device_deleted":
      return `${who} deleted ${device} from the relay.`
    case "admin_device_update_started":
      return `${who} started an update on ${device}.`
    case "admin_device_local_access_changed":
      return d.mode === "relay-only"
        ? `${who} set ${device} to relay only: it stops accepting direct Wi-Fi and USB connections.`
        : d.mode === "lan"
          ? `${who} allowed local network connections to ${device} again.`
          : `${who} changed local network access on ${device}.`
    case "admin_device_respring_requested":
      return `${who} restarted SpringBoard on ${device}.`
    case "admin_host_update_request": {
      const action = str(d.action)?.replace(/^\//, "")
      if (action === "check") return `${who} asked the relay to check for an update.`
      if (action === "install") return `${who} asked the relay to install its update.`
      if (action === "policy") return `${who} changed how the relay updates itself.`
      return `${who} sent a request to the relay updater.`
    }
    case "admin_device_package_created":
      return `${who} downloaded a personalized device package${str(d.package_version) ? ` (${str(d.package_version)})` : ""}.`
    case "admin_device_package_failed":
      return `${who} tried to build a device package, and it failed.`
    case "admin_device_package_download_interrupted":
      return `${who} started downloading a device package; the download stopped before it finished.`
    case "admin_enrollment_created":
      return `${who} created an enrollment token.`
    case "admin_enrollment_revoked":
      return `${who} revoked an enrollment token.`
    case "admin_enrollment_deleted":
      return `${who} deleted an enrollment token from history.`
    case "admin_enrollment_history_cleared":
      return `${who} cleared enrollment history (${plural(d.deleted, "token")}).`
    case "controller_pairing_created":
      return `${who} created a pairing code for a new controller.`
    case "controller_pairing_revoked":
      return `${who} closed a pairing code before it was used.`
    case "controller_paired":
      return `${controllerId ? controller : who} paired with the relay${str(d.platform) ? ` (${str(d.platform)?.toUpperCase()})` : ""}.`
    case "controller_access_refreshed":
      return `${who} renewed its access.`
    case "controller_client_updated":
      return `${who} reported a new app version or device details.`
    case "controller_renamed":
      return `${who} renamed ${actor?.kind === "controller" && actor.key === controllerId ? "itself" : controller}.`
    case "controller_permissions_changed":
      return `${who} changed what ${controller} may do.`
    case "controller_revoked":
      return `${who} revoked the access of ${controller}.`
    case "controller_self_revoked":
      return `${controllerId ? controller : who} gave up its own access.`
    case "controller_deleted":
      return `${who} deleted ${controller} from history.`
    case "controller_history_cleared":
      return `${who} cleared controller history (${plural(d.deleted, "controller")}).`
    case "device_connected":
      return `${device} connected to the relay.`
    case "device_disconnected":
      return `${device} disconnected from the relay.`
    case "device_enrollment_claimed":
      return `${device} enrolled with a one-time token.`
    case "device_secret_authenticated":
      return `${device} proved its identity to the relay.`
    case "device_auth_failed":
      return `A device claiming to be ${device} was refused${str(d.reason) ? `: ${humanizeEvent(str(d.reason)!).toLowerCase()}` : ""}.`
    case "device_protocol_rejected":
      return `${device} was refused because it speaks a protocol this relay does not.`
    case "webrtc_signal_open":
      return `${who} opened a remote session to ${device}.`
    case "guest_grant_created":
      return device === "a device" ? `${who} created ${grantRef}.` : `${who} created ${grantRef} for ${device}.`
    case "guest_permissions_changed":
      return `${who} changed what ${grantRef} allows.`
    case "guest_access_revoked":
      return d.all === true ? `${who} revoked every guest link.` : `${who} revoked ${grantRef}.`
    case "guest_grant_deleted":
      return `${who} deleted ${grantRef} from history.`
    case "guest_invitation_claimed":
      return `A guest opened ${grantRef} and joined.`
    case "guest_session_ended":
      return `${who} left.`
    case "history_retention_applied":
      return `The relay cleared old history: ${plural(d.controllers, "controller")} and ${plural(d.enrollments, "enrollment token")}.`
    case "guest_history_retention_applied":
      return `The relay cleared ${plural(d.grants, "old guest link")}.`
    default:
      return actor ? `${who}: ${humanizeEvent(e.event).toLowerCase()}.` : `${humanizeEvent(e.event)}.`
  }
}

export type Fact = { label: string; value: string; mono?: boolean }

const PERMISSION = new Map<string, string>(GUEST_PERMISSIONS.map((p) => [p.id, p.label]))

const list = (v: unknown): string[] => (Array.isArray(v) ? v.filter((x): x is string => typeof x === "string") : [])

const at = (sec: number) =>
  new Date(sec * 1000).toLocaleString(undefined, { month: "short", day: "numeric", hour: "numeric", minute: "2-digit" })

function when(v: unknown): string | undefined {
  if (typeof v === "number" && v > 0) return at(v)
  if (typeof v === "string" && v) {
    const sec = rfc3339ToSec(v)
    return sec ? at(sec) : v
  }
  return undefined
}

/** The readable facts of an entry's detail, in the order a person asks for them. */
export function facts(e: AuditEntry, ctx: ActorContext): Fact[] {
  const d = entryDetail(e)
  if (!d) return []
  const out: Fact[] = []
  const deviceId = str(d.device_id) ?? str(d.claimed_device_id)
  // A device acting for itself is the actor already.
  if (deviceId && !(e.actor_kind === "device" && e.actor_id === deviceId))
    out.push({ label: str(d.claimed_device_id) ? "Claimed device" : "Device", value: deviceName(deviceId, e, ctx) })
  const controllerId = str(d.controller_id)
  if (controllerId) out.push({ label: "Controller", value: controllerName(controllerId, e, ctx) })
  const grantId = str(d.grant_id)
  if (grantId) {
    const g = ctx.grants.get(grantId)
    out.push({ label: "Guest link", value: g ? `${g.label || "Untitled"} · ${g.device_name}` : `Deleted (${shortId(grantId, 10, 0)})` })
  }
  if (d.mode === "relay-only" || d.mode === "lan")
    out.push({ label: "Local access", value: d.mode === "lan" ? "Allowed on the local network" : "Relay only" })
  if (typeof d.action === "string")
    out.push({ label: "Asked to", value: ({ check: "Check for an update", install: "Install the update", policy: "Update policy" } as Record<string, string>)[d.action.replace(/^\//, "")] ?? d.action })
  if ("previous_scopes" in d || "scopes" in d) {
    const now = list(d.scopes)
    if ("previous_scopes" in d) {
      const before = new Set(list(d.previous_scopes))
      const after = new Set(now)
      const added = now.filter((s) => !before.has(s)).map(scopeLabel)
      const removed = [...before].filter((s) => !after.has(s)).map(scopeLabel)
      if (added.length) out.push({ label: "Allowed", value: added.join(", ") })
      if (removed.length) out.push({ label: "No longer allowed", value: removed.join(", ") })
      if (!added.length && !removed.length) out.push({ label: "Permissions", value: "Unchanged" })
    } else if (now.length) out.push({ label: "Permissions", value: now.map(scopeLabel).join(", ") })
  }
  if (Array.isArray(d.permissions))
    out.push({ label: "Guest may", value: list(d.permissions).map((p) => PERMISSION.get(p) ?? p).join(", ") || "Nothing" })
  if (typeof d.allow_direct === "boolean") out.push({ label: "Direct connection", value: d.allow_direct ? "Allowed" : "Through the relay only" })
  if (str(d.media)) out.push({ label: "Session", value: humanizeEvent(str(d.media)!) })
  const expires = when(d.expires_at)
  if (expires) out.push({ label: "Expires", value: expires })
  if (str(d.reason)) out.push({ label: "Reason", value: humanizeEvent(str(d.reason)!) })
  if (str(d.platform)) out.push({ label: "Platform", value: str(d.platform)!.toUpperCase() })
  if (str(d.package_version)) out.push({ label: "Package", value: str(d.package_version)!, mono: true })
  if (typeof d.authorization_revision === "number") out.push({ label: "Revision", value: String(d.authorization_revision), mono: true })
  return out
}
