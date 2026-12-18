import { lazy, Suspense, useState, type ReactNode } from "react"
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
import { useIsMobile } from "@/hooks/use-mobile"
import { cn } from "@/lib/utils"

// Phones only: the drawer's code is not loaded on a desktop.
const ResponsiveDrawer = lazy(() => import("./responsive-drawer").then((m) => ({ default: m.ResponsiveDrawer })))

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
  /*
   * Where focus goes back on close. Base UI records the element focused
   * when the popup mounts, but a form's autoFocus field has taken focus by
   * then, so it would return to a field that no longer exists. The opener
   * is read as `open` turns on, before anything inside commits.
   */
  const [opener, setOpener] = useState<{ open: boolean; el: HTMLElement | null }>({ open, el: null })
  if (opener.open !== open) {
    const active = open && typeof document !== "undefined" ? document.activeElement : null
    setOpener({ open, el: active instanceof HTMLElement && active !== document.body ? active : opener.el })
  }
  const finalFocus = () => (opener.el?.isConnected ? opener.el : true)
  if (mobile)
    return (
      <Suspense fallback={null}>
        <ResponsiveDrawer
          open={open}
          onOpenChange={onOpenChange}
          title={title}
          description={description}
          dismissible={dismissible}
          finalFocus={finalFocus}
        >
          {children}
        </ResponsiveDrawer>
      </Suspense>
    )
  return (
    <Dialog
      open={open}
      onOpenChange={onOpenChange}
      disablePointerDismissal={!dismissible}
    >
      <DialogContent
        panel
        showCloseButton={false}
        finalFocus={finalFocus}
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
