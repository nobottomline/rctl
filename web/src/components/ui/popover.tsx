import { Popover as PopoverPrimitive } from "@base-ui/react/popover"
import { cn } from "../../lib/cn"

function Popover(props: PopoverPrimitive.Root.Props) {
  return <PopoverPrimitive.Root data-slot="popover" {...props} />
}

function PopoverTrigger(props: PopoverPrimitive.Trigger.Props) {
  return <PopoverPrimitive.Trigger data-slot="popover-trigger" {...props} />
}

function PopoverContent({
  className,
  align = "end",
  side = "top",
  sideOffset = 8,
  anchor,
  ...props
}: PopoverPrimitive.Popup.Props & Pick<PopoverPrimitive.Positioner.Props, "align" | "side" | "sideOffset" | "anchor">) {
  return (
    <PopoverPrimitive.Portal>
      <PopoverPrimitive.Positioner className="isolate z-[80]" align={align} side={side} sideOffset={sideOffset} anchor={anchor} collisionPadding={12}>
        <PopoverPrimitive.Popup
          data-slot="popover-content"
          className={cn(
            "glass flex max-h-(--available-height) w-72 max-w-(--available-width) origin-(--transform-origin) flex-col gap-3 overflow-y-auto overscroll-contain rounded-2xl p-3 text-popover-foreground outline-none transition-[opacity,scale] duration-150 ease-out data-starting:scale-95 data-starting:opacity-0 data-ending:scale-95 data-ending:opacity-0",
            className
          )}
          {...props}
        />
      </PopoverPrimitive.Positioner>
    </PopoverPrimitive.Portal>
  )
}

function PopoverTitle({ className, ...props }: PopoverPrimitive.Title.Props) {
  return <PopoverPrimitive.Title className={cn("text-[13px] font-semibold tracking-[-0.01em]", className)} {...props} />
}

export { Popover, PopoverContent, PopoverTitle, PopoverTrigger }
