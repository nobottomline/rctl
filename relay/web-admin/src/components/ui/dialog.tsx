"use client"

import * as React from "react"
import { Dialog as DialogPrimitive } from "@base-ui/react/dialog"
import { cn } from "@/lib/utils"

import { Button } from "@/components/ui/button"
import {
  OverlayBoundary,
  useBoundaryRef,
} from "@/components/ui/overlay-boundary"
import {
  OverlayContent,
  OverlayOpen,
  useEnteringOpen,
  useScrimHandoff,
} from "@/components/ui/overlay-presence"
import { useAnimatedHeight } from "@/hooks/use-animated-height"
import { XIcon } from "lucide-react"

function Dialog({ open: asked, ...props }: DialogPrimitive.Root.Props) {
  const open = useEnteringOpen(asked)
  return (
    <OverlayOpen open={open}>
      <DialogPrimitive.Root data-slot="dialog" open={open} {...props} />
    </OverlayOpen>
  )
}

function DialogTrigger({ ...props }: DialogPrimitive.Trigger.Props) {
  return <DialogPrimitive.Trigger data-slot="dialog-trigger" {...props} />
}

function DialogPortal({ ...props }: DialogPrimitive.Portal.Props) {
  return <DialogPrimitive.Portal data-slot="dialog-portal" {...props} />
}

function DialogClose({ ...props }: DialogPrimitive.Close.Props) {
  return <DialogPrimitive.Close data-slot="dialog-close" {...props} />
}

function DialogOverlay({
  className,
  ...props
}: DialogPrimitive.Backdrop.Props) {
  const scrim = useScrimHandoff()
  return (
    <DialogPrimitive.Backdrop
      ref={scrim}
      data-scrim=""
      data-slot="dialog-overlay"
      className={cn(
        // fill-mode-forwards: the backdrop stays faded out until the popup
        // has finished leaving, instead of flashing back to full grey.
        "fixed inset-0 isolate z-50 bg-scrim duration-150 data-open:animate-in data-open:fade-in-0 data-closed:animate-out data-closed:fade-out-0 data-closed:fill-mode-forwards",
        className
      )}
      {...props}
    />
  )
}

const popupBase =
  "glass-panel z-50 text-sm text-popover-foreground outline-none"

function DialogContent({
  className,
  children,
  showCloseButton = true,
  panel = false,
  ...props
}: DialogPrimitive.Popup.Props & {
  showCloseButton?: boolean
  /**
   * A dialog that holds a form: one DialogBody that scrolls as a whole
   * (title, fields and actions alike) inside the dialog's max-height, and a
   * height that glides to each new size instead of jumping.
   */
  panel?: boolean
}) {
  const animated = useAnimatedHeight<HTMLDivElement>()
  const boundaryRef = useBoundaryRef()
  const popupRef = React.useCallback(
    (el: HTMLDivElement | null) => {
      boundaryRef.current = el
      return panel ? animated(el) : undefined
    },
    [panel, animated, boundaryRef]
  )
  return (
    <DialogPortal>
      <DialogOverlay />
      <DialogPrimitive.Popup
        ref={popupRef}
        data-slot="dialog-content"
        data-panel={panel ? "" : undefined}
        className={cn(
          popupBase,
          "fixed top-1/2 left-1/2 w-full max-w-[calc(100%-2rem)] -translate-x-1/2 -translate-y-1/2 rounded-3xl sm:max-w-sm data-open:animate-in data-open:fade-in-0 data-closed:animate-out data-closed:fade-out-0",
          // A form dialog rises into place; any other dialog zooms in.
          panel
            ? "flex max-h-[calc(100svh-3rem)] flex-col overflow-hidden duration-100 ease-out data-open:slide-in-from-bottom-2 data-closed:slide-out-to-bottom-1"
            : "grid gap-4 p-5 duration-150 data-open:zoom-in-95 data-closed:zoom-out-95",
          className
        )}
        {...props}
      >
        <OverlayBoundary boundaryRef={boundaryRef}>
          <OverlayContent>{children}</OverlayContent>
        </OverlayBoundary>
        {showCloseButton && (
          <DialogPrimitive.Close
            data-slot="dialog-close"
            render={
              <Button
                variant="ghost"
                className="absolute top-3 right-3 z-20 text-muted-foreground hover:text-foreground"
                size="icon-sm"
              />
            }
          >
            <XIcon />
            <span className="sr-only">Close</span>
          </DialogPrimitive.Close>
        )}
      </DialogPrimitive.Popup>
    </DialogPortal>
  )
}

/**
 * The single scroll area of a form dialog or sheet. Everything in it,
 * DialogFooter included, is ordinary content: a short dialog shows it all,
 * a long one scrolls title, fields and actions together. A field reached
 * with Tab is scrolled into view by the browser, and on a phone Base UI's
 * keyboard provider (see DrawerContent) keeps a focused field above the
 * keyboard.
 */
function DialogBody({ className, ...props }: React.ComponentProps<"div">) {
  return (
    <div
      data-slot="dialog-body"
      className={cn(
        "min-h-0 flex-1 overflow-y-auto overscroll-contain px-5 pt-1 pb-[max(1.25rem,env(safe-area-inset-bottom))]",
        className
      )}
      {...props}
    />
  )
}

function DialogHeader({ className, ...props }: React.ComponentProps<"div">) {
  return (
    <div
      data-slot="dialog-header"
      className={cn("flex flex-col gap-2", className)}
      {...props}
    />
  )
}

function DialogFooter({
  className,
  showCloseButton = false,
  children,
  ...props
}: React.ComponentProps<"div"> & {
  showCloseButton?: boolean
}) {
  return (
    <div
      data-slot="dialog-footer"
      className={cn(
        // In a DialogBody it ends the content, on the panel's own glass, a
        // little further from the last field; the body pads below it.
        "flex flex-col-reverse justify-end gap-2 pt-2 in-data-[slot=dialog-body]:pt-3 sm:flex-row",
        className
      )}
      {...props}
    >
      {children}
      {showCloseButton && (
        <DialogPrimitive.Close render={<Button variant="secondary" />}>
          Close
        </DialogPrimitive.Close>
      )}
    </div>
  )
}

function DialogTitle({ className, ...props }: DialogPrimitive.Title.Props) {
  return (
    <DialogPrimitive.Title
      data-slot="dialog-title"
      className={cn(
        "font-heading text-[17px] leading-tight font-semibold tracking-[-0.015em]",
        className
      )}
      {...props}
    />
  )
}

function DialogDescription({
  className,
  ...props
}: DialogPrimitive.Description.Props) {
  return (
    <DialogPrimitive.Description
      data-slot="dialog-description"
      className={cn(
        "text-sm leading-relaxed text-muted-foreground *:[a]:underline *:[a]:underline-offset-3 *:[a]:hover:text-foreground",
        className
      )}
      {...props}
    />
  )
}

export {
  Dialog,
  DialogBody,
  DialogClose,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogOverlay,
  DialogPortal,
  DialogTitle,
  DialogTrigger,
}
