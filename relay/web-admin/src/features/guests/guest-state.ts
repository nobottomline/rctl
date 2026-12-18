import type { GuestGrant } from "@/lib/guestAccess"

/** Open: the link still works (not yet opened, or claimed and running). */
export const isOpenGrant = (g: GuestGrant) => g.status === "active" || g.status === "invited"

/** A guest link's state in a word, and its tone. */
export function guestState(g: GuestGrant): { label: string; tone: "positive" | "brand" | "muted" } {
  if (g.status === "active" && g.connections > 0) return { label: "Connected", tone: "positive" }
  if (g.status === "active") return { label: "Claimed", tone: "brand" }
  if (g.status === "invited") return { label: "Not opened", tone: "brand" }
  if (g.status === "revoked") return { label: "Revoked", tone: "muted" }
  return { label: "Ended", tone: "muted" }
}
