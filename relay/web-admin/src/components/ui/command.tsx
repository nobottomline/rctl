"use client"

import * as React from "react"
import { Command as CommandPrimitive } from "cmdk"
import { cn } from "@/lib/utils"

import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog"
import { SearchIcon, CheckIcon } from "lucide-react"

/**
 * Keeps `aria-activedescendant` on the search field and the list naming the
 * highlighted row. cmdk 1.1.1 reads the highlighted row from the DOM before
 * the rows re-render, so after typing it names the previous row and a screen
 * reader announces one step behind (dip/cmdk#373, #413). Rows, the
 * highlight and cmdk's own writes are watched, so the fix-up follows each of
 * them before the next frame and does nothing once cmdk gets it right.
 */
function useActiveDescendant(root: React.RefObject<HTMLDivElement | null>) {
  React.useLayoutEffect(() => {
    const node = root.current
    if (!node) return
    const sync = () => {
      const id = node.querySelector<HTMLElement>(
        '[cmdk-item][aria-selected="true"]'
      )?.id
      for (const owner of node.querySelectorAll("[cmdk-input], [cmdk-list]")) {
        if (!id) owner.removeAttribute("aria-activedescendant")
        else if (owner.getAttribute("aria-activedescendant") !== id)
          owner.setAttribute("aria-activedescendant", id)
      }
    }
    sync()
    const observer = new MutationObserver(sync)
    observer.observe(node, {
      subtree: true,
      childList: true,
      attributeFilter: ["aria-selected", "aria-activedescendant"],
    })
    return () => observer.disconnect()
  }, [root])
}

function Command({
  className,
  ref,
  ...props
}: React.ComponentProps<typeof CommandPrimitive>) {
  const root = React.useRef<HTMLDivElement>(null)
  React.useImperativeHandle(ref, () => root.current!, [])
  useActiveDescendant(root)
  return (
    <CommandPrimitive
      ref={root}
      data-slot="command"
      className={cn(
        "flex size-full flex-col overflow-hidden rounded-2xl bg-popover p-1.5 text-popover-foreground in-data-[slot=dialog-content]:rounded-none in-data-[slot=dialog-content]:bg-transparent",
        className
      )}
      {...props}
    />
  )
}

function CommandDialog({
  title = "Command Palette",
  description,
  children,
  className,
  showCloseButton = false,
  initialFocus,
  ...props
}: Omit<React.ComponentProps<typeof Dialog>, "children"> & {
  title?: string
  description?: string
  className?: string
  showCloseButton?: boolean
  initialFocus?: React.ComponentProps<typeof DialogContent>["initialFocus"]
  children: React.ReactNode
}) {
  return (
    <Dialog {...props}>
      <DialogContent
        className={cn("top-1/3 translate-y-0 overflow-hidden p-0", className)}
        showCloseButton={showCloseButton}
        initialFocus={initialFocus}
      >
        {/* Inside the popup, so the dialog is named by its title. */}
        <DialogHeader className="sr-only">
          <DialogTitle>{title}</DialogTitle>
          {description && <DialogDescription>{description}</DialogDescription>}
        </DialogHeader>
        {children}
      </DialogContent>
    </Dialog>
  )
}

function CommandInput({
  className,
  wrapperClassName,
  before,
  after,
  ...props
}: React.ComponentProps<typeof CommandPrimitive.Input> & {
  wrapperClassName?: string
  /** Between the search icon and the field, such as a scope chip. */
  before?: React.ReactNode
  /** After the field, such as a progress mark or a Cancel button. */
  after?: React.ReactNode
}) {
  // A header rather than a field: no fill of its own (it would read like
  // the highlighted row under it), and a full-width rule that the list
  // scrolls beneath.
  return (
    <div
      data-slot="command-input-wrapper"
      className={cn(
        "-mx-1.5 -mt-1.5 mb-1.5 flex h-12 shrink-0 items-center gap-2.5 border-b border-foreground/8 px-4",
        wrapperClassName
      )}
    >
      <SearchIcon className="size-4 shrink-0 text-muted-foreground" />
      {before}
      <CommandPrimitive.Input
        data-slot="command-input"
        className={cn(
          "h-full w-full min-w-0 bg-transparent text-base outline-hidden placeholder:text-muted-foreground disabled:cursor-not-allowed disabled:opacity-50 md:text-[15px]",
          className
        )}
        {...props}
      />
      {after}
    </div>
  )
}

function CommandList({
  className,
  ...props
}: React.ComponentProps<typeof CommandPrimitive.List>) {
  return (
    <CommandPrimitive.List
      data-slot="command-list"
      className={cn(
        "no-scrollbar max-h-72 scroll-py-1.5 overflow-x-hidden overflow-y-auto outline-none",
        className
      )}
      {...props}
    />
  )
}

function CommandEmpty({
  className,
  ...props
}: React.ComponentProps<typeof CommandPrimitive.Empty>) {
  return (
    <CommandPrimitive.Empty
      data-slot="command-empty"
      className={cn(
        "py-6 text-center text-sm text-muted-foreground",
        className
      )}
      {...props}
    />
  )
}

function CommandGroup({
  className,
  ...props
}: React.ComponentProps<typeof CommandPrimitive.Group>) {
  return (
    <CommandPrimitive.Group
      data-slot="command-group"
      className={cn(
        "overflow-hidden py-0.5 text-foreground **:[[cmdk-group-heading]]:px-2.5 **:[[cmdk-group-heading]]:pt-1.5 **:[[cmdk-group-heading]]:pb-1 **:[[cmdk-group-heading]]:text-xs **:[[cmdk-group-heading]]:font-medium **:[[cmdk-group-heading]]:text-muted-foreground",
        className
      )}
      {...props}
    />
  )
}

function CommandSeparator({
  className,
  ...props
}: React.ComponentProps<typeof CommandPrimitive.Separator>) {
  return (
    <CommandPrimitive.Separator
      data-slot="command-separator"
      className={cn("mx-2.5 my-1.5 h-px bg-foreground/8", className)}
      {...props}
    />
  )
}

function CommandItem({
  className,
  children,
  ...props
}: React.ComponentProps<typeof CommandPrimitive.Item>) {
  return (
    <CommandPrimitive.Item
      data-slot="command-item"
      className={cn(
        "group/command-item relative flex min-h-8 cursor-default items-center gap-2.5 rounded-lg px-2.5 py-1.5 text-sm outline-hidden select-none data-[disabled=true]:pointer-events-none data-[disabled=true]:opacity-50 data-selected:bg-wash data-selected:text-foreground [&_svg]:pointer-events-none [&_svg]:shrink-0 [&_svg:not([class*='size-'])]:size-4 *:[svg]:text-muted-foreground data-selected:*:[svg]:text-foreground",
        className
      )}
      {...props}
    >
      {children}
      <CheckIcon className="ml-auto opacity-0 group-has-data-[slot=command-shortcut]/command-item:hidden group-data-[checked=true]/command-item:opacity-100" />
    </CommandPrimitive.Item>
  )
}

function CommandShortcut({
  className,
  ...props
}: React.ComponentProps<"span">) {
  return (
    <span
      data-slot="command-shortcut"
      className={cn(
        "ml-auto pl-4 text-xs tracking-wide text-muted-foreground",
        className
      )}
      {...props}
    />
  )
}

export {
  Command,
  CommandDialog,
  CommandInput,
  CommandList,
  CommandEmpty,
  CommandGroup,
  CommandItem,
  CommandShortcut,
  CommandSeparator,
}
