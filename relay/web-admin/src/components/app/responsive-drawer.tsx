import type { ReactNode } from "react"
import { DialogBody } from "@/components/ui/dialog"
import { Drawer, DrawerContent, DrawerDescription, DrawerHeader, DrawerTitle } from "@/components/ui/drawer"

/** ResponsiveDialog on a phone: a bottom drawer that scrolls as one piece. */
export function ResponsiveDrawer({
  open,
  onOpenChange,
  title,
  description,
  children,
  dismissible,
  finalFocus,
}: {
  open: boolean
  onOpenChange: (open: boolean) => void
  title: ReactNode
  description?: ReactNode
  children: ReactNode
  dismissible: boolean
  /** Where focus goes back on close (see ResponsiveDialog). */
  finalFocus?: () => HTMLElement | boolean
}) {
  return (
    <Drawer open={open} onOpenChange={onOpenChange} disablePointerDismissal={!dismissible} showSwipeHandle>
      <DrawerContent className="max-h-[92svh]" finalFocus={finalFocus}>
        <DialogBody className="pt-5">
          <DrawerHeader className="p-0 pb-3 text-left">
            <DrawerTitle className="font-display text-xl">{title}</DrawerTitle>
            {description && <DrawerDescription>{description}</DrawerDescription>}
          </DrawerHeader>
          {children}
        </DialogBody>
      </DrawerContent>
    </Drawer>
  )
}
