import type { ReactNode } from "react"
import { cn } from "@/lib/utils"

/**
 * A settings row: label and help on the left, the control on the right. It
 * stacks by its own width, not the window's, so it holds up beside the
 * sidebar and the settings index too.
 */
export function Row({
  label,
  hint,
  children,
  stack,
}: {
  label: ReactNode
  hint?: ReactNode
  children: ReactNode
  stack?: boolean
}) {
  return (
    <div className="@container fold-hold">
      <div
        className={cn(
          "fold-hold-content flex flex-col gap-3 py-4 @lg:flex-row @lg:items-center @lg:justify-between @lg:gap-8",
          stack && "@lg:flex-col @lg:items-stretch"
        )}
      >
        <div className="min-w-0">
          <div className="text-[14px] font-medium">{label}</div>
          {hint && (
            <div className="mt-0.5 max-w-lg text-[12.5px] text-muted-foreground">
              {hint}
            </div>
          )}
        </div>
        <div className={cn("shrink-0", stack && "w-full")}>{children}</div>
      </div>
    </div>
  )
}

export function Rows({ children }: { children: ReactNode }) {
  // An inset group: a card whose separators stop short of its edges.
  return (
    <div className="divide-y divide-foreground/8 rounded-2xl card-surface px-4 md:px-5">
      {children}
    </div>
  )
}
