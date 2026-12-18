// Which rail actions stay on the rail when it is too short for all of them.
// The rail keeps its order; space goes by priority, so on a phone the device
// buttons stay and the tools move into the overflow menu first. Strict
// priority: once one action does not fit, nothing of lower priority is
// squeezed in behind it, so the set never reshuffles as the window grows.

export type RailFitItem = { id: string; group: string; priority: number }

/** Button size along the rail: 40 px for a mouse, 44 px for touch. */
export const RAIL_SLOT = 40
export const RAIL_SLOT_TOUCH = 44
export const RAIL_GAP = 2
export const RAIL_SEPARATOR = 13 // hairline between groups, with its margins

/** The main-axis length the given items take on the rail, in order. */
export function railLength(items: readonly RailFitItem[], slot = RAIL_SLOT): number {
  if (!items.length) return 0
  let groups = 0
  let last: string | null = null
  for (const item of items) if (item.group !== last) { groups++; last = item.group }
  return items.length * slot + (items.length - 1) * RAIL_GAP + (groups - 1) * RAIL_SEPARATOR
}

/** The ids that fit in `length` px; the rest belong in the overflow menu. */
export function fitRail(items: readonly RailFitItem[], length: number, slot = RAIL_SLOT): Set<string> {
  const chosen = new Set<string>()
  const byPriority = [...items].sort((a, b) => b.priority - a.priority)
  for (const item of byPriority) {
    chosen.add(item.id)
    if (railLength(items.filter((candidate) => chosen.has(candidate.id)), slot) > length) {
      chosen.delete(item.id)
      break
    }
  }
  return chosen
}

/** A rail flyout that is open, and where it opened from: its rail button or the overflow menu. */
export type RailOpen = { id: string; fromMenu: boolean } | null

/**
 * The open flyout, if it still has a place to open from: its action exists,
 * has a flyout, and sits where it was opened (on the rail or in the menu).
 * When the action goes away (a macro stopped) or moves between the rail and
 * the menu (a resize or rotation), the flyout closes rather than linger as
 * state nobody can see. `identity` is the guest's card at the rail's head.
 */
export function railOpenStill(
  open: RailOpen,
  shown: readonly { id: string; flyout?: unknown }[],
  hidden: readonly { id: string; flyout?: unknown }[],
  identity: boolean,
): RailOpen {
  if (!open) return null
  if (open.id === 'identity') return identity && !open.fromMenu ? open : null
  return (open.fromMenu ? hidden : shown).some((action) => action.id === open.id && action.flyout) ? open : null
}
