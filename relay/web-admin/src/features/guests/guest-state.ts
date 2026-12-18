import type { Tone } from "@/components/app/status"
import type { GuestGrant } from "@/lib/guestAccess"
import { dateText, untilText } from "./when"

/*
 * A guest link's state as the console shows it. The relay decides the
 * status when it answers; between two polls a deadline can pass, so the
 * clock is applied on top: a link whose time ran out reads as expired
 * at once, not ten seconds later.
 */

export type GuestPhase = "connected" | "claimed" | "invited" | "expired" | "ended" | "revoked"

export function guestPhase(g: GuestGrant, nowMs: number): GuestPhase {
  const now = nowMs / 1000
  if (g.status === "revoked") return "revoked"
  if (g.status === "ended") return "ended"
  if (g.status === "expired" || g.expires_at <= now) return "expired"
  if (g.status === "invited") return g.claim_deadline <= now ? "expired" : "invited"
  return g.connections > 0 ? "connected" : "claimed"
}

/** Open: the link still works (not yet opened, or opened and running). */
export const isOpenPhase = (p: GuestPhase) => p === "connected" || p === "claimed" || p === "invited"

/** By the relay's status alone, for counts that must match other pages. */
export const isOpenGrant = (g: GuestGrant) => g.status === "active" || g.status === "invited"

const LOOK: Record<GuestPhase, { label: string; tone: Tone }> = {
  connected: { label: "Connected", tone: "positive" },
  claimed: { label: "Opened", tone: "brand" },
  invited: { label: "Not opened", tone: "brand" },
  expired: { label: "Expired", tone: "muted" },
  ended: { label: "Ended", tone: "muted" },
  revoked: { label: "Revoked", tone: "muted" },
}

export function phaseLook(p: GuestPhase) {
  return LOOK[p]
}

/** The time that matters in this state, for a row's meta line. */
export function phaseWhen(g: GuestGrant, p: GuestPhase, nowMs: number): string {
  if (p === "invited") return `closes ${untilText(g.claim_deadline, nowMs)}`
  if (p === "connected" || p === "claimed") return `ends ${untilText(g.expires_at, nowMs)}`
  return `created ${dateText(g.created_at)}`
}

/** The label a person gave the link, or what it is for. */
export const grantTitle = (g: GuestGrant) => g.label || `Guest on ${g.device_name}`
