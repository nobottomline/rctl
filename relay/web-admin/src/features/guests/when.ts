/*
 * Words for when something ends or happened, used by guest links and
 * enrollment tokens. Relay timestamps are unix seconds. Read the clock
 * with `useNow()` (components/app/time) so the text follows it.
 *
 * `untilText` is for the future only: a token valid for 22 more hours
 * reads "in 22 h", never "just now".
 */

/** A token that never expires carries a deadline this far out (~2096). */
export const NEVER = 4_000_000_000

/** "in 12 min", "in 22 h", "in 3 d". Past or present: "now". */
export function untilText(sec: number, nowMs: number): string {
  const diff = sec - nowMs / 1000
  if (diff <= 0) return "now"
  const mins = Math.max(1, Math.round(diff / 60))
  if (mins < 60) return `in ${mins} min`
  const hrs = Math.round(diff / 3600)
  if (hrs < 48) return `in ${hrs} h`
  return `in ${Math.round(diff / 86400)} d`
}

/** "just now", "18 min ago", "3 h ago", "5 d ago", then a date. */
export function agoText(sec: number, nowMs: number): string {
  const diff = Math.max(0, nowMs / 1000 - sec)
  if (diff < 45) return "just now"
  const mins = Math.max(1, Math.round(diff / 60))
  if (mins < 60) return `${mins} min ago`
  const hrs = Math.round(diff / 3600)
  if (hrs < 24) return `${hrs} h ago`
  const days = Math.round(diff / 86400)
  if (days < 30) return `${days} d ago`
  return dateText(sec)
}

/** "Dec 3". */
export function dateText(sec: number): string {
  return new Date(sec * 1000).toLocaleDateString(undefined, { month: "short", day: "numeric" })
}

/** "Dec 3, 14:20", for the exact moment beside a relative one. */
export function momentText(sec: number): string {
  return new Date(sec * 1000).toLocaleString(undefined, {
    month: "short",
    day: "numeric",
    hour: "2-digit",
    minute: "2-digit",
  })
}
