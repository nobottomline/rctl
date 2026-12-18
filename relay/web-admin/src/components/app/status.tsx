import type { ReactNode } from "react"
import { cn } from "@/lib/utils"
import type { DeviceStatus } from "@/types"

/*
 * Status in the quiet style: a small dot and a muted word for states that
 * are normal, a tinted pill only for the ones that ask for attention. A row
 * that is fine carries no badge at all.
 */

export type Tone = "positive" | "warning" | "negative" | "brand" | "muted"

const DOT: Record<Tone, string> = {
  positive: "bg-positive",
  warning: "bg-warning",
  negative: "bg-destructive",
  brand: "bg-brand",
  muted: "bg-muted-foreground/45",
}

const PILL: Record<Tone, string> = {
  positive: "bg-positive/12 text-positive",
  warning: "bg-warning/12 text-warning",
  negative: "bg-destructive/12 text-destructive",
  brand: "bg-brand/12 text-brand",
  muted: "bg-wash text-muted-foreground",
}

/** A dot and a word: "Online", "Offline", "Active". */
export function StatusDot({
  tone,
  pulse = false,
  children,
  className,
}: {
  tone: Tone
  /** A soft ping, for something live right now. */
  pulse?: boolean
  children?: ReactNode
  className?: string
}) {
  return (
    <span
      className={cn(
        "inline-flex items-center gap-1.5 text-xs whitespace-nowrap text-muted-foreground",
        className
      )}
    >
      <span className="relative flex size-1.5 shrink-0">
        {pulse && (
          <span
            className={cn(
              "absolute inline-flex size-full animate-ping rounded-full opacity-60 motion-reduce:hidden",
              DOT[tone]
            )}
          />
        )}
        <span
          className={cn("relative inline-flex size-1.5 rounded-full", DOT[tone])}
        />
      </span>
      {children}
    </span>
  )
}

/** A small tinted pill for a state that needs attention. */
export function StatusPill({
  tone,
  children,
  className,
  title,
}: {
  tone: Tone
  children: ReactNode
  className?: string
  title?: string
}) {
  return (
    <span
      title={title}
      className={cn(
        "inline-flex shrink-0 items-center rounded-full border border-transparent px-2 py-px text-[10px] font-medium tracking-wide whitespace-nowrap uppercase",
        PILL[tone],
        className
      )}
    >
      {children}
    </span>
  )
}

/** Online or offline, for a device or a controller. */
export function Presence({
  online,
  className,
}: {
  online: boolean
  className?: string
}) {
  return (
    <StatusDot tone={online ? "positive" : "muted"} className={className}>
      {online ? "Online" : "Offline"}
    </StatusDot>
  )
}

/** Only the exceptions: approved devices carry no pill. */
export function DeviceStatusPill({ status }: { status: DeviceStatus }) {
  if (status === "pending") return <StatusPill tone="warning">Pending</StatusPill>
  if (status === "revoked") return <StatusPill tone="negative">Revoked</StatusPill>
  return null
}
