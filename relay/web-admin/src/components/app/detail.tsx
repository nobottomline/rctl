import type { ReactNode } from "react"
import { cn } from "@/lib/utils"

/*
 * Facts about one record, as the inspector (components/app/inspector)
 * shows them: titled groups of label/value rows.
 */

/** A titled group of facts in an inspector. */
export function DetailGroup({
  title,
  action,
  children,
  className,
}: {
  title: ReactNode
  action?: ReactNode
  children: ReactNode
  className?: string
}) {
  return (
    <section className={cn("mt-6 first:mt-0", className)}>
      <div className="mb-1 flex min-h-7 items-center justify-between gap-3">
        <h3 className="text-[12px] font-medium text-muted-foreground">{title}</h3>
        {action}
      </div>
      <dl className="divide-y divide-foreground/8 border-y border-foreground/8">
        {children}
      </dl>
    </section>
  )
}

/** One fact: the label left, the value right, cut short when long. */
export function DetailRow({
  label,
  children,
  mono = false,
  wrap = false,
}: {
  label: ReactNode
  children?: ReactNode
  /** Identifiers, versions, addresses. */
  mono?: boolean
  /** Let a long value wrap instead of cutting it off. */
  wrap?: boolean
}) {
  const empty = children === undefined || children === null || children === ""
  return (
    <div className="grid grid-cols-[minmax(0,9rem)_minmax(0,1fr)] items-baseline gap-4 py-2 text-[13px]">
      <dt className="truncate text-muted-foreground">{label}</dt>
      <dd
        className={cn(
          "min-w-0 text-right",
          wrap ? "break-words" : "truncate",
          mono && "font-mono text-[12.5px]",
          empty && "text-muted-foreground"
        )}
      >
        {empty ? "—" : children}
      </dd>
    </div>
  )
}
