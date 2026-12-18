import * as React from "react"
import { Menu as MenuPrimitive } from "@base-ui/react/menu"
import { CheckIcon } from "lucide-react"
import { cn } from "../../lib/cn"
import { overlayFinalFocus, useLastElement, useOverlay } from "../../hooks/useOverlay"

/*
 * Menus (Base UI). Non-modal: the video and the rest of the page keep
 * receiving input while a menu is open, as they did before. The popup is
 * `role="menu"`, which the keyboard forwarder (hooks/useControl) treats as
 * local UI, so arrow keys and typeahead never reach the device. An open menu
 * guards the stage (lib/overlays): the press on the device screen that
 * dismisses it never reaches the device.
 */
function Menu({ modal = false, open, defaultOpen = false, onOpenChange, ...props }: Omit<MenuPrimitive.Root.Props, "actionsRef">) {
  const [own, setOwn] = React.useState(defaultOpen)
  const actions = React.useRef<MenuPrimitive.Root.Actions | null>(null)
  useOverlay(open ?? own, () => actions.current?.close())
  return (
    <MenuPrimitive.Root
      data-slot="menu"
      modal={modal}
      open={open}
      defaultOpen={defaultOpen}
      actionsRef={actions}
      onOpenChange={(next, details) => {
        setOwn(next)
        onOpenChange?.(next, details)
      }}
      {...props}
    />
  )
}

function MenuTrigger(props: MenuPrimitive.Trigger.Props) {
  return <MenuPrimitive.Trigger data-slot="menu-trigger" {...props} />
}

/** The glass and motion every floating list shares (also used by hand-placed menus). */
const menuSurface =
  "glass rounded-2xl p-1.5 text-popover-foreground outline-none origin-(--transform-origin) transition-[opacity,scale] duration-150 ease-out data-starting:scale-95 data-starting:opacity-0 data-ending:scale-95 data-ending:opacity-0"
const menuItem =
  "relative flex min-h-9 w-full cursor-default items-center gap-2.5 rounded-lg px-2.5 py-1.5 text-left text-[13px] outline-none select-none transition-colors hover:bg-wash focus-visible:bg-wash data-highlighted:bg-wash data-disabled:pointer-events-none data-disabled:opacity-50 [&_svg]:pointer-events-none [&_svg]:shrink-0 [&_svg:not([class*='size-'])]:size-4"

function MenuContent({
  align = "start",
  side = "bottom",
  sideOffset = 6,
  className,
  finalFocus,
  ...props
}: MenuPrimitive.Popup.Props & Pick<MenuPrimitive.Positioner.Props, "align" | "side" | "sideOffset">) {
  const [popup, popupRef] = useLastElement<HTMLDivElement>()
  return (
    <MenuPrimitive.Portal>
      <MenuPrimitive.Positioner className="isolate z-[80] outline-none" align={align} side={side} sideOffset={sideOffset} collisionPadding={12}>
        <MenuPrimitive.Popup
          data-slot="menu-content"
          ref={popupRef}
          finalFocus={overlayFinalFocus(finalFocus, popup)}
          className={cn(
            menuSurface,
            "max-h-(--available-height) min-w-[max(var(--anchor-width),11rem)] max-w-[min(20rem,var(--available-width))] overflow-y-auto",
            className
          )}
          {...props}
        />
      </MenuPrimitive.Positioner>
    </MenuPrimitive.Portal>
  )
}

function MenuItem({
  className,
  variant = "default",
  ...props
}: MenuPrimitive.Item.Props & { variant?: "default" | "destructive" }) {
  return (
    <MenuPrimitive.Item
      data-slot="menu-item"
      data-variant={variant}
      className={cn(menuItem, variant === "destructive" && "text-destructive data-highlighted:bg-destructive/10", className)}
      {...props}
    />
  )
}

function MenuRadioGroup(props: MenuPrimitive.RadioGroup.Props) {
  return <MenuPrimitive.RadioGroup data-slot="menu-radio-group" {...props} />
}

function MenuRadioItem({ className, children, ...props }: MenuPrimitive.RadioItem.Props) {
  return (
    <MenuPrimitive.RadioItem data-slot="menu-radio-item" className={cn(menuItem, "pr-9", className)} {...props}>
      <span className="min-w-0 flex-1 truncate">{children}</span>
      <span className="pointer-events-none absolute right-2.5 flex items-center">
        <MenuPrimitive.RadioItemIndicator>
          <CheckIcon />
        </MenuPrimitive.RadioItemIndicator>
      </span>
    </MenuPrimitive.RadioItem>
  )
}

function MenuSeparator({ className, ...props }: React.ComponentProps<"div">) {
  return <div role="separator" className={cn("-mx-1.5 my-1.5 h-px bg-border", className)} {...props} />
}

export { Menu, MenuContent, MenuItem, MenuRadioGroup, MenuRadioItem, MenuSeparator, MenuTrigger, menuItem, menuSurface }
