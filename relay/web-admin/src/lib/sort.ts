import type { GuestGrant } from "@/lib/guestAccess"
import type { Controller, Device } from "@/types"

/*
 * List order. Every list sorts by a rank (what needs the admin first) and
 * then by name, with the id as the last tie-break, so the same data always
 * gives the same order. Nothing sorts by last_seen_at or any other value the
 * 10 s poll changes: a row never moves because time passed.
 */

const collator = new Intl.Collator(undefined, { numeric: true, sensitivity: "base" })

/** Names as people read them: "iPad 2" before "iPad 10", case ignored. */
export const compareNames = (a: string, b: string) => collator.compare(a, b)

/**
 * A comparator by rank (lower first), then name, then id. Use it with
 * `[...items].sort(...)`; it never depends on time.
 */
export function rankThenName<T>(
  rank: (item: T) => number,
  name: (item: T) => string,
  id: (item: T) => string
): (a: T, b: T) => number {
  return (a, b) =>
    rank(a) - rank(b) || compareNames(name(a), name(b)) || (id(a) < id(b) ? -1 : id(a) > id(b) ? 1 : 0)
}

/**
 * Devices: waiting for approval, then incompatible, then an update ready,
 * then the rest; revoked last. Online state is deliberately not a rank, so
 * a device going offline does not jump across the list.
 */
export function deviceRank(d: Device): number {
  if (d.status === "revoked") return 9
  if (d.status === "pending") return 0
  if (!d.compatible) return 1
  if (d.update_available) return 2
  return 5
}

export const byDevice = rankThenName<Device>(deviceRank, (d) => d.name, (d) => d.id)

/** Controllers: active before revoked. Presence is not a rank. */
export function controllerRank(c: Controller): number {
  return c.status === "revoked" ? 9 : 5
}

export const byController = rankThenName<Controller>(controllerRank, (c) => c.name, (c) => c.id)

/** Guest links: connected, open, then finished ones. */
export function guestRank(g: GuestGrant): number {
  if (g.status === "active") return 0
  if (g.status === "invited") return 1
  return 9
}

export const byGuest = rankThenName<GuestGrant>(
  guestRank,
  (g) => g.label || g.device_name,
  (g) => g.id
)
