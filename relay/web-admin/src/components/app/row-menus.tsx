import type { ReactElement, ReactNode } from "react"
import { MoreHorizontalIcon } from "lucide-react"
import { ContextActionItems, DropdownActionItems, type MenuAction } from "@/components/app/action-menu"
import { provideRowMenus } from "@/components/app/item-row"
import { ROW_ACTION } from "@/components/app/page"
import { Button } from "@/components/ui/button"
import { ContextMenu, ContextMenuContent, ContextMenuTrigger } from "@/components/ui/context-menu"
import { DropdownMenu, DropdownMenuContent, DropdownMenuTrigger } from "@/components/ui/dropdown-menu"
import { cn } from "@/lib/utils"

/*
 * The menus of an ItemRow, from one MenuAction[]: the "…" button and the
 * context menu (right click, long press). Loaded with the list pages, see
 * item-row.tsx.
 */

function RowMenuButton({ actions }: { actions: MenuAction[] }) {
  return (
    <DropdownMenu>
      <DropdownMenuTrigger
        render={
          <Button
            variant="ghost"
            size="icon-sm"
            aria-label="More actions"
            className={cn("text-muted-foreground", ROW_ACTION)}
          />
        }
      >
        <MoreHorizontalIcon />
      </DropdownMenuTrigger>
      <DropdownMenuContent align="end" className="w-56">
        <DropdownActionItems actions={actions} />
      </DropdownMenuContent>
    </DropdownMenu>
  )
}

function ContextRow({ actions, row, children }: { actions: MenuAction[]; row: ReactElement; children: ReactNode }) {
  return (
    <ContextMenu>
      <ContextMenuTrigger render={row}>{children}</ContextMenuTrigger>
      <ContextMenuContent className="w-56">
        <ContextActionItems actions={actions} />
      </ContextMenuContent>
    </ContextMenu>
  )
}

provideRowMenus({ Button: RowMenuButton, ContextRow })
