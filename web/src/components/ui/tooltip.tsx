import type { ReactElement } from "react"
import { Tooltip as TooltipPrimitive } from "@base-ui/react/tooltip"
import { cn } from "../../lib/cn"

/*
 * A label for an icon-only control, on hover and keyboard focus. Touch shows
 * none, so the control keeps its aria-label as the accessible name. Not for
 * anything a person needs to read to use the control.
 */
function Tooltip({
  label,
  side = "top",
  children,
  className,
}: {
  label: string
  side?: TooltipPrimitive.Positioner.Props["side"]
  children: ReactElement
  className?: string
}) {
  return (
    <TooltipPrimitive.Root>
      <TooltipPrimitive.Trigger render={children} />
      <TooltipPrimitive.Portal>
        <TooltipPrimitive.Positioner side={side} sideOffset={6} className="isolate z-[90]">
          <TooltipPrimitive.Popup
            className={cn(
              "origin-(--transform-origin) rounded-lg bg-foreground px-2.5 py-1 text-xs leading-snug text-background transition-[opacity,scale] duration-100 ease-out data-starting:scale-95 data-starting:opacity-0 data-ending:opacity-0",
              className
            )}
          >
            {label}
          </TooltipPrimitive.Popup>
        </TooltipPrimitive.Positioner>
      </TooltipPrimitive.Portal>
    </TooltipPrimitive.Root>
  )
}

/** Tooltips opened in quick succession skip their delay. Wrap each client root once. */
function TooltipProvider({ children }: { children: React.ReactNode }) {
  return <TooltipPrimitive.Provider delay={500} closeDelay={0}>{children}</TooltipPrimitive.Provider>
}

export { Tooltip, TooltipProvider }
