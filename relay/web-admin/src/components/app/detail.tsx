import type { ReactNode } from "react"
import { XIcon } from "lucide-react"
import { Button } from "@/components/ui/button"
import { DialogBody } from "@/components/ui/dialog"
import {
  Drawer,
  DrawerContent,
  DrawerDescription,
  DrawerHeader,
  DrawerTitle,
} from "@/components/ui/drawer"
import {
  Sheet,
  SheetClose,
  SheetContent,
  SheetDescription,
  SheetTitle,
} from "@/components/ui/sheet"
import { useIsMobile } from "@/hooks/use-mobile"
import { cn } from "@/lib/utils"

/**
 * An inspector for one record (a device, a controller, a session): a glass
 * sheet from the right on desktop, so the list stays in view beside it, and
 * a bottom drawer on a phone. Title, facts and actions scroll as one.
 * Forms go in ResponsiveDialog instead; this is for reading and for the
 * record's own actions.
 */
export function DetailSheet({
  open,
  onOpenChange,
  title,
  description,
  leading,
  actions,
  children,
}: {
  open: boolean
  onOpenChange: (open: boolean) => void
  title: ReactNode
  description?: ReactNode
  /** An icon tile or mark before the title. */
  leading?: ReactNode
  /** The record's actions, under the title. */
  actions?: ReactNode
  children: ReactNode
}) {
  const mobile = useIsMobile()
  const head = (
    <div className="flex min-w-0 items-center gap-3">
      {leading}
      <div className="min-w-0 flex-1">
        {mobile ? (
          <DrawerTitle className="truncate font-display text-xl">{title}</DrawerTitle>
        ) : (
          <SheetTitle className="truncate font-display text-xl">{title}</SheetTitle>
        )}
        {description &&
          (mobile ? (
            <DrawerDescription className="truncate">{description}</DrawerDescription>
          ) : (
            <SheetDescription className="truncate">{description}</SheetDescription>
          ))}
      </div>
    </div>
  )
  if (mobile)
    return (
      <Drawer open={open} onOpenChange={onOpenChange} showSwipeHandle>
        <DrawerContent className="max-h-[92svh]">
          <DialogBody className="pt-4">
            <DrawerHeader className="p-0 pb-4 text-left">{head}</DrawerHeader>
            {actions && <div className="mb-5 flex flex-wrap gap-2">{actions}</div>}
            {children}
          </DialogBody>
        </DrawerContent>
      </Drawer>
    )
  return (
    <Sheet open={open} onOpenChange={onOpenChange}>
      <SheetContent
        side="right"
        showCloseButton={false}
        className="gap-0 data-[side=right]:w-[min(28rem,calc(100%-2rem))] data-[side=right]:sm:max-w-md"
      >
        <div className="relative px-5 pt-5 pb-4 pr-12">
          {head}
          <SheetClose
            render={
              <Button
                variant="ghost"
                size="icon-sm"
                className="absolute top-4 right-4 text-muted-foreground hover:text-foreground"
              />
            }
          >
            <XIcon />
            <span className="sr-only">Close</span>
          </SheetClose>
        </div>
        {actions && <div className="flex flex-wrap gap-2 px-5 pb-5">{actions}</div>}
        <div className="px-5 pb-[max(1.25rem,env(safe-area-inset-bottom))]">
          {children}
        </div>
      </SheetContent>
    </Sheet>
  )
}

/** A titled group of facts inside a DetailSheet. */
export function DetailGroup({
  title,
  action,
  children,
  className,
}: {
  title: ReactNode
  action?: ReactNode
  children: ReactNode
  className?: string
}) {
  return (
    <section className={cn("mt-6 first:mt-0", className)}>
      <div className="mb-1 flex min-h-7 items-center justify-between gap-3">
        <h3 className="text-[12px] font-medium text-muted-foreground">{title}</h3>
        {action}
      </div>
      <dl className="divide-y divide-foreground/8 border-y border-foreground/8">
        {children}
      </dl>
    </section>
  )
}

/** One fact: the label left, the value right, cut short when long. */
export function DetailRow({
  label,
  children,
  mono = false,
  wrap = false,
}: {
  label: ReactNode
  children?: ReactNode
  /** Identifiers, versions, addresses. */
  mono?: boolean
  /** Let a long value wrap instead of cutting it off. */
  wrap?: boolean
}) {
  const empty = children === undefined || children === null || children === ""
  return (
    <div className="grid grid-cols-[minmax(0,9rem)_minmax(0,1fr)] items-baseline gap-4 py-2 text-[13px]">
      <dt className="truncate text-muted-foreground">{label}</dt>
      <dd
        className={cn(
          "min-w-0 text-right",
          wrap ? "break-words" : "truncate",
          mono && "font-mono text-[12.5px]",
          empty && "text-muted-foreground"
        )}
      >
        {empty ? "—" : children}
      </dd>
    </div>
  )
}
