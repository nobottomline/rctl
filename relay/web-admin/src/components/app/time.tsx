import { useSyncExternalStore } from "react"
import { fmtAbs } from "@/lib/format"
import { cn } from "@/lib/utils"

/*
 * Times and counters that change while the page is open. Both use tabular
 * figures inside a box of fixed width, so "9m" becoming "10m", or a count
 * going from 9 to 10, never moves anything beside it.
 */

// One clock for the page, ticking every 20 s: relative times stay honest
// between polls without each row running its own timer.
const TICK_MS = 20_000
let now = Date.now()
const listeners = new Set<() => void>()
let timer = 0

function subscribe(listener: () => void) {
  listeners.add(listener)
  if (!timer)
    timer = window.setInterval(() => {
      now = Date.now()
      for (const l of listeners) l()
    }, TICK_MS)
  return () => {
    listeners.delete(listener)
    if (!listeners.size) {
      window.clearInterval(timer)
      timer = 0
    }
  }
}

/** Milliseconds now, refreshed every 20 s while something reads it. */
export function useNow(): number {
  return useSyncExternalStore(subscribe, () => now)
}

/**
 * A compact relative time: "now", "4m", "3h", "2d", then a date ("Mar 4").
 * Never longer than six characters.
 */
export function compactAgo(sec: number | undefined, nowMs = Date.now()): string {
  if (!sec) return "—"
  const diff = Math.max(0, nowMs / 1000 - sec)
  if (diff < 45) return "now"
  const mins = Math.round(diff / 60)
  if (mins < 60) return `${mins}m`
  const hrs = Math.round(mins / 60)
  if (hrs < 24) return `${hrs}h`
  const days = Math.round(hrs / 24)
  if (days < 30) return `${days}d`
  return new Date(sec * 1000).toLocaleDateString(undefined, { month: "short", day: "numeric" })
}

/**
 * How long ago, right-aligned in a fixed six-character box, with the exact
 * time on hover and for assistive technology.
 */
export function Ago({
  ts,
  className,
  prefix,
}: {
  /** Unix seconds. */
  ts?: number
  className?: string
  /** Read before the time by assistive technology ("seen", "created"). */
  prefix?: string
}) {
  const nowMs = useNow()
  const text = compactAgo(ts, nowMs)
  const exact = ts ? fmtAbs(ts) : "never"
  return (
    <time
      dateTime={ts ? new Date(ts * 1000).toISOString() : undefined}
      title={exact}
      aria-label={`${prefix ? `${prefix} ` : ""}${exact}`}
      className={cn(
        "inline-block w-[6ch] shrink-0 text-right font-figure text-[12px] whitespace-nowrap text-muted-foreground",
        className
      )}
    >
      {text}
    </time>
  )
}

/**
 * A count in tabular figures, as wide as `digits` characters whatever its
 * value, so a badge or a header never changes width on a poll.
 */
export function Figure({
  value,
  digits = 2,
  className,
}: {
  value: number
  digits?: number
  className?: string
}) {
  return (
    <span
      className={cn("inline-block text-center tabular-nums", className)}
      style={{ minWidth: `${digits}ch` }}
    >
      {value}
    </span>
  )
}
