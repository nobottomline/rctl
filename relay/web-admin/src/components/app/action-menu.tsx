import { type ReactNode } from "react"
import {
  ContextMenuItem,
  ContextMenuRadioGroup,
  ContextMenuRadioItem,
  ContextMenuSeparator,
  ContextMenuSub,
  ContextMenuSubContent,
  ContextMenuSubTrigger,
} from "@/components/ui/context-menu"
import {
  DropdownMenuItem,
  DropdownMenuRadioGroup,
  DropdownMenuRadioItem,
  DropdownMenuSeparator,
  DropdownMenuSub,
  DropdownMenuSubContent,
  DropdownMenuSubTrigger,
} from "@/components/ui/dropdown-menu"

/**
 * One row action, rendered the same way in a row's context menu and in its
 * "…" menu. A `choice` turns the item into a radio submenu.
 */
export type MenuAction =
  | "separator"
  | {
      label: string
      icon: ReactNode
      onSelect?: () => void
      destructive?: boolean
      choice?: {
        value: string
        options: { value: string; label: string }[]
        onChange: (value: string) => void
      }
    }

export function DropdownActionItems({ actions }: { actions: MenuAction[] }) {
  return actions.map((a, i) =>
    a === "separator" ? (
      <DropdownMenuSeparator key={i} />
    ) : a.choice ? (
      <DropdownMenuSub key={i}>
        <DropdownMenuSubTrigger>
          {a.icon}
          {a.label}
        </DropdownMenuSubTrigger>
        <DropdownMenuSubContent>
          <DropdownMenuRadioGroup
            value={a.choice.value}
            onValueChange={(v) => a.choice!.onChange(String(v))}
          >
            {a.choice.options.map((o) => (
              <DropdownMenuRadioItem key={o.value} value={o.value}>
                {o.label}
              </DropdownMenuRadioItem>
            ))}
          </DropdownMenuRadioGroup>
        </DropdownMenuSubContent>
      </DropdownMenuSub>
    ) : (
      <DropdownMenuItem
        key={i}
        onClick={a.onSelect}
        variant={a.destructive ? "destructive" : "default"}
      >
        {a.icon}
        {a.label}
      </DropdownMenuItem>
    )
  )
}

export function ContextActionItems({ actions }: { actions: MenuAction[] }) {
  return actions.map((a, i) =>
    a === "separator" ? (
      <ContextMenuSeparator key={i} />
    ) : a.choice ? (
      <ContextMenuSub key={i}>
        <ContextMenuSubTrigger>
          {a.icon}
          {a.label}
        </ContextMenuSubTrigger>
        <ContextMenuSubContent>
          <ContextMenuRadioGroup
            value={a.choice.value}
            onValueChange={(v) => a.choice!.onChange(String(v))}
          >
            {a.choice.options.map((o) => (
              <ContextMenuRadioItem key={o.value} value={o.value}>
                {o.label}
              </ContextMenuRadioItem>
            ))}
          </ContextMenuRadioGroup>
        </ContextMenuSubContent>
      </ContextMenuSub>
    ) : (
      <ContextMenuItem
        key={i}
        onClick={a.onSelect}
        variant={a.destructive ? "destructive" : "default"}
      >
        {a.icon}
        {a.label}
      </ContextMenuItem>
    )
  )
}
