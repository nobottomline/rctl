import type { ReactNode } from "react"
import { XIcon } from "lucide-react"
import { Button } from "@/components/ui/button"
import {
  Dialog,
  DialogBody,
  DialogClose,
  DialogContent,
  DialogDescription,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog"
import {
  Drawer,
  DrawerContent,
  DrawerDescription,
  DrawerHeader,
  DrawerTitle,
} from "@/components/ui/drawer"
import { useIsMobile } from "@/hooks/use-mobile"
import { cn } from "@/lib/utils"

/**
 * A centred dialog on desktop, a bottom sheet on phones. Either way it
 * scrolls as one piece: the title, the form and a DialogFooter at its end
 * all ride together, so a short dialog shows everything and a long one
 * scrolls to its actions. On desktop the dialog's height glides when the
 * form changes shape instead of jumping.
 */
export function ResponsiveDialog({
  open,
  onOpenChange,
  title,
  description,
  children,
  className,
  dismissible = true,
}: {
  open: boolean
  onOpenChange: (open: boolean) => void
  title: ReactNode
  description?: ReactNode
  children: ReactNode
  /** Classes for the desktop dialog, such as a wider max width. */
  className?: string
  /**
   * False keeps it open on a press outside, for a step whose content would
   * be lost (a secret shown once). Escape, Close and a swipe still work.
   */
  dismissible?: boolean
}) {
  const mobile = useIsMobile()
  if (mobile) {
    return (
      <Drawer
        open={open}
        onOpenChange={onOpenChange}
        disablePointerDismissal={!dismissible}
        showSwipeHandle
      >
        <DrawerContent className="max-h-[92svh]">
          <DialogBody className="pt-5">
            <DrawerHeader className="p-0 pb-3 text-left">
              <DrawerTitle className="font-display text-xl">
                {title}
              </DrawerTitle>
              {description && (
                <DrawerDescription>{description}</DrawerDescription>
              )}
            </DrawerHeader>
            {children}
          </DialogBody>
        </DrawerContent>
      </Drawer>
    )
  }
  return (
    <Dialog
      open={open}
      onOpenChange={onOpenChange}
      disablePointerDismissal={!dismissible}
    >
      <DialogContent
        panel
        showCloseButton={false}
        className={cn("sm:max-w-lg", className)}
      >
        <DialogBody className="relative pt-5">
          <DialogHeader className="pr-10 pb-3">
            <DialogTitle className="font-display text-xl">{title}</DialogTitle>
            {description && (
              <DialogDescription>{description}</DialogDescription>
            )}
          </DialogHeader>
          {children}
          {/* Last in the body: it rides with the content, as the title
              does, and focus still opens on the form's first field. */}
          <DialogClose
            render={
              <Button
                variant="ghost"
                size="icon-sm"
                className="absolute top-3.5 right-3.5 text-muted-foreground hover:text-foreground"
              />
            }
          >
            <XIcon />
            <span className="sr-only">Close</span>
          </DialogClose>
        </DialogBody>
      </DialogContent>
    </Dialog>
  )
}
