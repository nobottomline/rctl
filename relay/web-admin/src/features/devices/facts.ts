import { versionOf } from "@/lib/device-look"
import type { AuditEntry, Device, RelayStatus, UpdateStatus } from "@/types"

/*
 * Plain facts about a device, derived from what the relay and the device
 * report. No React here: the list rows and the inspector share them.
 */

export const LOCAL_POLICY_FEATURE = "network.local_access_policy"
const UPDATE_FEATURE = "update.transactional"
const ROOTLESS_FEATURE = "update.transactional.rootless"

/** Whether the device installs the rootless package (it says so in its features). */
export const isRootless = (d: Device) => d.features.includes(ROOTLESS_FEATURE)

/** Whether the device can update itself transactionally. */
export const canSelfUpdate = (d: Device) => d.features.includes(UPDATE_FEATURE)

/**
 * The package scheme, as far as the device tells. Only a device that can
 * update itself reports it; an older one is "unknown", never guessed.
 */
export function installScheme(d: Device): "rootless" | "rootful" | null {
  if (isRootless(d)) return "rootless"
  if (canSelfUpdate(d)) return "rootful"
  return null
}

/** The package version this relay offers the device, for its install scheme. */
export function targetVersion(d: Device, status: RelayStatus | null): string | undefined {
  return (isRootless(d) ? status?.rootless_update_target_version : status?.update_target_version) || undefined
}

const shortDate = (sec: number) =>
  new Date(sec * 1000).toLocaleDateString(undefined, { month: "short", day: "numeric" })

/**
 * What a row says under the name: why a device needs attention, in one
 * short line, or for a healthy one its model and version. `short` is the
 * phone form, read after the presence word ("Online · 0.4.5"). Never a
 * relative time, which a poll would change.
 */
export function deviceHint(
  d: Device,
  status: RelayStatus | null,
  model?: string
): { long: string; short: string } {
  const version = versionOf(d)
  const both = (text: string, short = text) => ({ long: text, short })
  if (d.status === "revoked") return both(d.revoked_at ? `Revoked ${shortDate(d.revoked_at)}` : "Revoked")
  if (d.status === "pending")
    return d.online
      ? both("Enrolled, waiting for your approval", "Waiting for approval")
      : both("Waiting for approval, offline now", "Waiting, offline")
  if (!d.compatible) {
    const relayMajor = status?.protocol_major
    if (d.protocol_major != null && relayMajor != null && d.protocol_major > relayMajor)
      return both("Newer than this relay; update the relay", "Needs a newer relay")
    return d.update_available
      ? both("Too old for this relay; update it", "Too old, update it")
      : both("Too old for this relay", "Too old for this relay")
  }
  if (d.update_available) {
    const target = targetVersion(d, status)
    return target && version ? both(`${version} → ${target} ready`, `${target} ready`) : both("An update is ready", "Update ready")
  }
  if (!version) return both(model ? `${model} · older software` : "Older software, no version reported", "Older software")
  return both(model ? `${model} · ${version}` : version, version)
}

// ── Updates ─────────────────────────────────────────────────────────────────

export type UpdateStep = 0 | 1 | 2
export const UPDATE_STEPS = ["Download", "Install", "Verify"] as const

export type UpdateProgress =
  | { kind: "running"; step: UpdateStep; label: string }
  | { kind: "rolling-back"; label: string }
  | { kind: "done"; label: string }
  | { kind: "failed"; label: string; rolledBack: boolean }

/**
 * Where an update job stands, from the device's /v1/update_status. The
 * updater's phases (downloading_manifest, downloading_artifacts,
 * installing, verifying, complete, failed, rejected, rolling_back,
 * rolled_back, rollback_failed) fold into three steps and an outcome.
 * `null` for no job at all ("idle").
 */
export function updateProgress(u: UpdateStatus | null): UpdateProgress | null {
  if (!u || u.phase === "idle" || !u.phase) return null
  const phase = u.phase
  if (phase.startsWith("downloading")) return { kind: "running", step: 0, label: "Downloading" }
  if (phase === "installing") return { kind: "running", step: 1, label: "Installing" }
  if (phase === "verifying") return { kind: "running", step: 2, label: "Verifying" }
  if (phase === "complete" || phase === "succeeded") return { kind: "done", label: "Updated" }
  if (phase === "rolling_back") return { kind: "rolling-back", label: "Rolling back" }
  if (phase === "rolled_back") return { kind: "failed", label: "Rolled back", rolledBack: true }
  if (phase === "rejected") return { kind: "failed", label: "Not started", rolledBack: false }
  if (phase === "rollback_failed") return { kind: "failed", label: "Rollback failed", rolledBack: false }
  if (u.terminal) return { kind: "failed", label: "Failed", rolledBack: false }
  return { kind: "running", step: 0, label: phase.replaceAll("_", " ") }
}

/** Whether the job is still moving and worth asking about again. */
export const updateRunning = (u: UpdateStatus | null) => !!u && u.phase !== "idle" && !u.terminal

// ── Activity ────────────────────────────────────────────────────────────────

function detailDevice(e: AuditEntry): string | null {
  if (!e.detail || !e.detail.includes("device_id")) return null
  try {
    const parsed = JSON.parse(e.detail) as { device_id?: unknown }
    return typeof parsed.device_id === "string" ? parsed.device_id : null
  } catch {
    return null
  }
}

/** Events about one device: ones it raised and ones that named it. Newest first. */
export function deviceActivity(audit: AuditEntry[], id: string, limit: number): AuditEntry[] {
  const out: AuditEntry[] = []
  for (const e of audit) {
    if ((e.actor_kind === "device" && e.actor_id === id) || detailDevice(e) === id) out.push(e)
    if (out.length >= limit) break
  }
  return out
}
