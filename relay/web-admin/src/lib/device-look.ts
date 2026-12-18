import type { Tone } from "@/components/app/status"
import type { Device, RelayStatus } from "@/types"

/*
 * How one device reads anywhere in the console: the state in a few words,
 * its tone, the one action a row offers, and the note the inspector leads
 * with when the device needs something. Rows, the overview, the relay field
 * and the inspector all take it from here.
 */

export type PrimaryAction = "open" | "approve" | "update"

/** What the device's glyph shows: awake, asking for something, or dark. */
export type ScreenState = "live" | "attention" | "dark"

export type DeviceLook = {
  screen: ScreenState
  /** A pill beside the name, only for states that need attention. */
  badge: { tone: Tone; label: string } | null
  /** The state in a few words. Never a time: rows must not change width on a poll. */
  state: string
  stateTone: Tone
  /** The row's single inline action, if any. */
  action: { kind: PrimaryAction; label: string } | null
  /** Shown first in the inspector when the device needs something. */
  note?: string
}

export function versionOf(d: Device): string {
  return d.package_version || d.daemon_version || ""
}

const ROOTLESS_FEATURE = "update.transactional.rootless"

/** Whether the device installs the rootless package (it says so in its features). */
export const isRootless = (d: Device) => d.features.includes(ROOTLESS_FEATURE)

/** The package version this relay offers the device, for its install scheme. */
export function targetVersion(d: Device, status: RelayStatus | null): string | undefined {
  return (isRootless(d) ? status?.rootless_update_target_version : status?.update_target_version) || undefined
}

function incompatibleNote(d: Device, status: RelayStatus | null) {
  const relayMajor = status?.protocol_major
  if (d.protocol_major != null && relayMajor != null && d.protocol_major > relayMajor)
    return `This device speaks protocol ${d.protocol_major}, newer than this relay (${relayMajor}). Update the relay to use it.`
  return "This device’s software is too old for this relay. Update it to use it again."
}

export function lookOf(d: Device, status: RelayStatus | null): DeviceLook {
  if (d.status === "revoked")
    return { screen: "dark", badge: null, state: "Revoked", stateTone: "muted", action: null }
  if (d.status === "pending")
    return {
      screen: d.online ? "attention" : "dark",
      badge: { tone: "warning", label: "Pending" },
      state: d.online ? "Waiting for approval" : "Waiting, offline",
      stateTone: "warning",
      action: { kind: "approve", label: "Approve" },
      note: "Enrolled and waiting. It cannot be used until you approve it.",
    }
  if (!d.compatible)
    return {
      screen: d.online ? "attention" : "dark",
      badge: { tone: "negative", label: "Incompatible" },
      state: d.online ? "Can’t be controlled" : "Offline",
      stateTone: "negative",
      action: d.update_available && d.online ? { kind: "update", label: "Update" } : null,
      note: incompatibleNote(d, status),
    }
  if (d.update_available) {
    const target = targetVersion(d, status)
    return {
      screen: d.online ? "attention" : "dark",
      badge: { tone: "brand", label: "Update" },
      state: d.online ? "Online" : "Offline",
      stateTone: d.online ? "positive" : "muted",
      action: d.online ? { kind: "update", label: "Update" } : null,
      note: `A newer device package is available${target ? ` (${target})` : ""}.`,
    }
  }
  if (d.online)
    return {
      screen: "live",
      badge: null,
      state: "Online",
      stateTone: "positive",
      action: { kind: "open", label: "Open" },
    }
  return { screen: "dark", badge: null, state: "Offline", stateTone: "muted", action: null }
}

/** Whether the action can run right now (an offline device cannot be opened). */
export function actionReady(d: Device, kind: PrimaryAction): boolean {
  if (kind === "approve") return d.status === "pending"
  return d.online && d.status === "approved" && (kind === "update" || d.compatible)
}
