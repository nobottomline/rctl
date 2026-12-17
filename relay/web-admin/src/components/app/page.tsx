import type { ComponentProps, ReactNode } from "react"
import { useFitRow } from "@/hooks/use-fit-row"
import { Button } from "@/components/ui/button"
import { Skeleton } from "@/components/ui/skeleton"
import { cn } from "@/lib/utils"

export function PageHeader({
  title,
  subtitle,
  actions,
  leading,
}: {
  title: ReactNode
  subtitle?: ReactNode
  actions?: ReactNode
  leading?: ReactNode
}) {
  return (
    <div className="mb-6 flex flex-wrap items-end justify-between gap-3 md:mb-8">
      <div className="flex min-w-0 items-center gap-3.5">
        {leading}
        <div className="min-w-0">
          <h1 className="truncate text-[26px] leading-tight font-semibold tracking-[-0.03em] md:text-[30px]">
            {title}
          </h1>
          {subtitle && (
            <p className="mt-1 text-[13.5px] text-muted-foreground">
              {subtitle}
            </p>
          )}
        </div>
      </div>
      {actions && (
        <div className="flex flex-wrap items-center gap-2">{actions}</div>
      )}
    </div>
  )
}

/** A card: solid, with a hairline and the faintest lift. No blur. */
export function Panel({ className, ...props }: ComponentProps<"div">) {
  return (
    <div className={cn("rounded-2xl card-surface", className)} {...props} />
  )
}

/**
 * A titled block. By default it is open (rules, no box), which keeps pages
 * from turning into a grid of cards; pass `boxed` for a surface.
 */
export function Section({
  title,
  action,
  children,
  className,
  boxed,
}: {
  title?: ReactNode
  action?: ReactNode
  children: ReactNode
  className?: string
  boxed?: boolean
}) {
  return (
    <section className={cn(boxed && "rounded-2xl card-surface", className)}>
      {(title || action) && (
        <div
          className={cn(
            "flex min-h-9 flex-wrap items-center justify-between gap-x-3 gap-y-2",
            boxed ? "border-b border-foreground/8 px-4 py-2.5 md:px-5" : "mb-2"
          )}
        >
          {title && (
            <h2 className="text-[14px] font-semibold tracking-[-0.01em]">
              {title}
            </h2>
          )}
          {action}
        </div>
      )}
      {children}
    </section>
  )
}

/** A ruled list: rows separated by hairlines, no outer box. */
/**
 * A clickable row inside a RuledList: a rounded highlight that overhangs the
 * dividers, kept while its menu is open. Put it on an element inside the <li>.
 */
export const ROW_HIGHLIGHT =
  "-mx-2 flex items-center gap-1 rounded-lg pr-2 transition-colors hover:bg-wash data-popup-open:bg-wash has-data-popup-open:bg-wash [-webkit-touch-callout:none]"

/** A ghost button inside a highlighted row: one step above the row's own. */
export const ROW_ACTION = "hover:bg-wash-strong aria-expanded:bg-wash-strong"

export function RuledList({ className, ...props }: ComponentProps<"ul">) {
  return <ul className={cn("divide-y border-y", className)} {...props} />
}

/**
 * Figures side by side: two columns, four on a wider screen. The columns
 * follow the room, never the values, so a refresh moves nothing; a value
 * too long for its column gets smaller instead of being cut (see Stat).
 */
export function StatRow({
  children,
  className,
}: {
  children: ReactNode
  className?: string
}) {
  const row = useFitRow<HTMLDivElement>()
  return (
    <div
      ref={row}
      className={cn(
        "grid min-w-0 grid-cols-2 gap-x-8 gap-y-4 sm:grid-cols-4",
        className
      )}
    >
      {children}
    </div>
  )
}

export function Stat({
  label,
  children,
  hint,
  className,
  wrap,
}: {
  label: ReactNode
  children: ReactNode
  hint?: string
  className?: string
  /** Let a long value wrap instead of cutting it off. */
  wrap?: boolean
}) {
  return (
    <div className={cn("min-w-0", className)} title={hint}>
      <div className="truncate text-[12px] text-muted-foreground">{label}</div>
      <div
        data-slot={wrap ? undefined : "figure"}
        className={cn(
          "mt-1 font-display text-(length:--figure-size) leading-tight",
          wrap ? "break-words" : "truncate"
        )}
      >
        {children}
      </div>
    </div>
  )
}

/**
 * Content still loading under a page's header: a few quiet rows, not a
 * layout of its own that would jump into something else.
 */
export function ContentSkeleton({ rows = 5 }: { rows?: number }) {
  return (
    <div className="flex flex-col gap-2" aria-busy="true">
      {Array.from({ length: rows }, (_, i) => (
        <Skeleton key={i} className="h-12 rounded-lg" />
      ))}
    </div>
  )
}

/**
 * A page whose data takes over a second: its title's place and a few rows.
 * Until then the previous page stays, with the bar in the header.
 */
export function PagePending() {
  return (
    <div className="flex flex-col gap-6" aria-busy="true">
      <Skeleton className="h-9 w-56" />
      <ContentSkeleton />
    </div>
  )
}

export function PageSkeleton() {
  return (
    <div className="flex flex-col gap-6">
      <Skeleton className="h-9 w-56" />
      <Skeleton className="h-56 rounded-2xl" />
      <div className="grid gap-6 md:grid-cols-2">
        <Skeleton className="h-64 rounded-2xl" />
        <Skeleton className="h-64 rounded-2xl" />
      </div>
    </div>
  )
}

export function QueryError({
  onRetry,
  message = "Something went wrong.",
}: {
  onRetry: () => void
  message?: string
}) {
  return (
    <div className="mt-20 flex flex-col items-center gap-3 text-center">
      <p className="text-muted-foreground">{message}</p>
      <Button variant="outline" onClick={onRetry}>
        Try again
      </Button>
    </div>
  )
}
