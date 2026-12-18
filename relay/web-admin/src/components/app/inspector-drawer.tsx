import type { ReactNode } from "react"
import { Drawer, DrawerContent } from "@/components/ui/drawer"

/** The inspector on a phone: a bottom drawer, swiped down or closed to leave. */
export function InspectorDrawer({
  open,
  onClose,
  labelledBy,
  children,
}: {
  open: boolean
  onClose: () => void
  labelledBy: string
  children: ReactNode
}) {
  return (
    <Drawer open={open} onOpenChange={(next) => !next && onClose()} showSwipeHandle>
      <DrawerContent aria-labelledby={labelledBy} className="max-h-[92svh]">
        <div className="min-h-0 flex-1 overflow-y-auto overscroll-contain">{children}</div>
      </DrawerContent>
    </Drawer>
  )
}
