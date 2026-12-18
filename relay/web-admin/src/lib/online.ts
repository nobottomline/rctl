import type { Device } from "@/types"

/*
 * What "online" means, in one place. Every count in the console (the
 * overview headline, the tab badges, list headers, the relay field) comes
 * from these helpers, so the numbers always agree.
 *
 * - Enrolled: known to the relay and not revoked. Revoked devices are kept
 *   for history only and are left out of every total.
 * - Online: enrolled, with a live connection to the relay right now
 *   (`device.online`). Nothing else: not "approved", not "seen recently".
 * - Attention: enrolled and asking the admin for something: waiting for
 *   approval, on a protocol this relay cannot speak, or with an update
 *   ready. A connected device that needs attention still counts as online;
 *   the two are independent.
 */

export function isEnrolled(d: Device): boolean {
  return d.status !== "revoked"
}

export function isOnline(d: Device): boolean {
  return d.status !== "revoked" && d.online
}

export function needsAttention(d: Device): boolean {
  if (d.status === "pending") return true
  if (d.status !== "approved") return false
  return !d.compatible || Boolean(d.update_available)
}

/** Why a device needs attention, most pressing first; null when it does not. */
export function attentionReason(d: Device): "pending" | "incompatible" | "update" | null {
  if (d.status === "pending") return "pending"
  if (d.status !== "approved") return null
  if (!d.compatible) return "incompatible"
  if (d.update_available) return "update"
  return null
}

export type DeviceCounts = {
  /** Enrolled (not revoked). The denominator of every "x of y". */
  total: number
  online: number
  attention: number
  pending: number
  incompatible: number
  updates: number
  /** Kept for history; never part of a total. */
  revoked: number
}

export function deviceCounts(devices: Device[]): DeviceCounts {
  const c: DeviceCounts = {
    total: 0,
    online: 0,
    attention: 0,
    pending: 0,
    incompatible: 0,
    updates: 0,
    revoked: 0,
  }
  for (const d of devices) {
    if (!isEnrolled(d)) {
      c.revoked++
      continue
    }
    c.total++
    if (isOnline(d)) c.online++
    const reason = attentionReason(d)
    if (reason) c.attention++
    if (reason === "pending") c.pending++
    else if (reason === "incompatible") c.incompatible++
    else if (reason === "update") c.updates++
  }
  return c
}

/** "5 of 7 devices online", the one sentence the overview and lists share. */
export function onlineSentence(c: DeviceCounts): string {
  if (c.total === 0) return "No devices yet"
  return `${c.online} of ${c.total} device${c.total === 1 ? "" : "s"} online`
}
