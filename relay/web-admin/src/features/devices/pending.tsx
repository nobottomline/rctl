import { cn } from "@/lib/utils"

/**
 * A value still on its way, in place of a line of text: an inline bar that
 * holds a no-break space, so it has the text's line height and baseline
 * and nothing moves when the real value replaces it.
 */
export function Pending({ width = "w-24", className }: { width?: string; className?: string }) {
  return (
    <span
      aria-hidden
      className={cn(
        "inline-block scale-y-[0.72] animate-pulse rounded-md bg-wash align-baseline motion-reduce:animate-none",
        width,
        className
      )}
    >
      {"\u00a0"}
    </span>
  )
}
