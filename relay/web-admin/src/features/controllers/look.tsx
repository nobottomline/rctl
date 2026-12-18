import { SmartphoneIcon, TabletIcon } from "lucide-react"
import type { Tone } from "@/components/app/status"
import type { Controller } from "@/types"

/*
 * How a controller reads at a glance, shared by its row and its inspector.
 *
 * Presence is the app's foreground heartbeat (online within 90 s). It says
 * nothing about access: an offline controller keeps its permissions, and a
 * revoked one has none whatever it reports.
 */

export function isActive(c: Controller): boolean {
  return c.status === "active"
}

/** Active and sending its foreground heartbeat now. */
export function isOnline(c: Controller): boolean {
  return isActive(c) && c.presence === "online"
}

export function presenceOf(c: Controller): { tone: Tone; label: string; pulse: boolean } {
  if (!isActive(c)) return { tone: "muted", label: "Revoked", pulse: false }
  if (c.presence === "online")
    return (c.open_sessions ?? 0) > 0
      ? { tone: "positive", label: "In session", pulse: true }
      : { tone: "positive", label: "Online", pulse: false }
  if (c.presence === "offline") return { tone: "muted", label: "Offline", pulse: false }
  // An app too old to send heartbeats, or one never opened since pairing.
  return { tone: "muted", label: "Unknown", pulse: false }
}

export function ControllerIcon({ controller, className }: { controller: Controller; className?: string }) {
  const Icon = controller.client?.idiom === "pad" ? TabletIcon : SmartphoneIcon
  return <Icon className={className} />
}

const PLATFORM: Record<string, string> = { ios: "iOS", android: "Android" }

/** "iPhone 15 Pro", or the platform while the app has not reported its model. */
export function modelName(c: Controller): string {
  return c.client?.model_name || c.client?.model || PLATFORM[c.platform] || c.platform
}

/** "iOS 18.2 (22C152)" */
export function systemLine(c: Controller): string | undefined {
  const cl = c.client
  const base = [cl?.system_name, cl?.system_version].filter(Boolean).join(" ")
  if (!base) return undefined
  return cl?.os_build ? `${base} (${cl.os_build})` : base
}

/** "1.6.0 (214) · TestFlight" */
export function appLine(c: Controller): string | undefined {
  const cl = c.client
  if (!cl?.app_version && !cl?.app_build) return undefined
  const base = cl.app_version && cl.app_build ? `${cl.app_version} (${cl.app_build})` : cl.app_version || cl.app_build
  const channel = CHANNEL[cl.install_channel ?? ""]
  return channel ? `${base} · ${channel}` : base
}

const CHANNEL: Record<string, string> = { testflight: "TestFlight", debug: "Debug build", adhoc: "Ad hoc" }

export function permissionCount(c: Controller): string {
  const n = c.scopes.length
  return `${n} permission${n === 1 ? "" : "s"}`
}
