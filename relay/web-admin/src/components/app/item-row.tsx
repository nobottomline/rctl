import {
  useEffect,
  useSyncExternalStore,
  type ComponentType,
  type CSSProperties,
  type PointerEvent as ReactPointerEvent,
  type ReactElement,
  type ReactNode,
} from "react"
import { MoreHorizontalIcon } from "lucide-react"
import type { MenuAction } from "@/components/app/action-menu"
import { ROW_ACTION } from "@/components/app/page"
import { cn } from "@/lib/utils"

/*
 * The rows every list is made of (see list.tsx for the toolbar, filters and
 * the virtualized WindowList). Kept apart so the overview, which shows rows
 * but no toolbar, does not load the list tools.
 *
 * Nothing in a row may change width on a poll: the status and action
 * columns have fixed widths (set once per list with `rowColumns`), times
 * use `Ago`, counts use `Figure`.
 *
 * A row's menus (the "…" button and the context menu) come from
 * row-menus.tsx, which list.tsx loads with every list page; the overview
 * shows rows without menus and so never loads the menu code. A row with a
 * `menu` drawn before that code is in loads it, showing the same row
 * without menus meanwhile (same size, nothing moves).
 */

export type RowMenus = {
  /** The "…" button with the row's actions. */
  Button: ComponentType<{ actions: MenuAction[] }>
  /** The row element, opening the same actions on right click / long press. */
  ContextRow: ComponentType<{ actions: MenuAction[]; row: ReactElement; children: ReactNode }>
}

let rowMenus: RowMenus | null = null
const waiting = new Set<() => void>()

/** Called by row-menus.tsx when it loads. */
export function provideRowMenus(menus: RowMenus) {
  rowMenus = menus
  for (const w of waiting) w()
}

function subscribeMenus(listener: () => void) {
  waiting.add(listener)
  return () => {
    waiting.delete(listener)
  }
}

function useRowMenus(needed: boolean): RowMenus | null {
  const menus = useSyncExternalStore(subscribeMenus, () => rowMenus)
  useEffect(() => {
    if (needed && !menus) void import("./row-menus")
  }, [needed, menus])
  return menus
}

/** A square tile for a row's glyph. */
export function RowTile({
  children,
  className,
}: {
  children: ReactNode
  className?: string
}) {
  return (
    <span
      aria-hidden
      data-slot="row-icon"
      className={cn(
        "relative flex size-9 shrink-0 items-center justify-center rounded-lg bg-wash text-muted-foreground [&>svg]:size-[18px]",
        className
      )}
    >
      {children}
    </span>
  )
}

/** Separates facts on a meta line. */
export const MetaDot = () => (
  <span aria-hidden className="text-muted-foreground/60">
    ·
  </span>
)

/**
 * The fixed widths of a list's status and action columns, as a style for
 * the list container. Every row in the list then lines up, and a status
 * word or an action that comes and goes on a poll moves nothing.
 */
export function rowColumns({
  status = "0px",
  action = "0px",
}: {
  status?: string
  action?: string
}): CSSProperties {
  return { "--row-status": status, "--row-action": action } as CSSProperties
}

/**
 * One record in a list, in fixed columns: glyph, title over a one-line
 * meta, a status, one inline action, and the "…" menu. Text truncates
 * when the list narrows (an inspector docking beside it); nothing wraps.
 *
 * - `id` ties the row to the inspector: focus returns here when it closes.
 * - `selected` marks the record open in the inspector.
 * - `action` is the single inline action (a small button); `menu` holds
 *   every other action, shown in the context menu and the "…" button.
 */
export function ItemRow({
  id,
  glyph,
  title,
  badges,
  meta,
  status,
  action,
  menu,
  selected = false,
  onOpen,
  openLabel,
  muted = false,
  onHover,
  statusCollapses = false,
  badgesWrap = false,
  className,
}: {
  id: string
  glyph?: ReactNode
  title: ReactNode
  /** Small pills right after the title, for states that need attention. */
  badges?: ReactNode
  meta?: ReactNode
  status?: ReactNode
  action?: ReactNode
  menu?: MenuAction[]
  selected?: boolean
  onOpen: () => void
  /** What opening does, for assistive technology ("Studio iPad, details"). */
  openLabel?: string
  /** Faded: revoked, expired, ended. */
  muted?: boolean
  /** The pointer or focus is on the row (to light it up elsewhere). */
  onHover?: (on: boolean) => void
  /**
   * On a list narrower than 34rem the status column folds away (its width
   * goes to the title); put the state in the meta line for that case,
   * shown with `@[34rem]/list:hidden`.
   */
  statusCollapses?: boolean
  /**
   * Badges move under the title when both do not fit on one line, rather
   * than squeezing the title away: for a badge that every narrow width must
   * still show (This browser).
   */
  badgesWrap?: boolean
  className?: string
}) {
  const menus = useRowMenus(!!menu?.length)
  const body = (
    <>
      {glyph}
      <div className="min-w-0">
        <div className={cn("flex min-w-0 items-center gap-2", badgesWrap && "flex-wrap gap-y-1")}>
          <button
            type="button"
            data-row-focus
            onClick={onOpen}
            aria-label={openLabel}
            aria-current={selected ? "true" : undefined}
            onFocus={onHover && (() => onHover(true))}
            onBlur={onHover && (() => onHover(false))}
            className="min-w-0 truncate text-left text-[14px] font-medium outline-none after:absolute after:inset-0 after:rounded-xl focus-visible:after:ring-3 focus-visible:after:ring-ring/40"
          >
            {title}
          </button>
          {badges}
        </div>
        {meta && (
          <div className="mt-0.5 flex min-w-0 items-center gap-x-1.5 overflow-hidden text-[12px] whitespace-nowrap text-muted-foreground [&>*]:min-w-0 [&>*:not(:last-child)]:shrink-0 [&>*:last-child]:truncate">
            {meta}
          </div>
        )}
      </div>
      <div className="flex min-w-0 justify-end overflow-hidden">{status}</div>
      <div className="relative flex min-w-0 justify-end">{action}</div>
      {/* Without a menu the column closes up, gap included. */}
      <div className={cn("relative flex justify-end", menu?.length ? "w-7" : "-ml-3 w-0")}>
        {menu && menu.length > 0 &&
          (menus ? (
            <menus.Button actions={menu} />
          ) : (
            <span aria-hidden className={cn("grid size-7 place-items-center text-muted-foreground", ROW_ACTION)}>
              <MoreHorizontalIcon className="size-4" />
            </span>
          ))}
      </div>
    </>
  )
  const rowClass = cn(
    "group relative -mx-2 grid min-h-15 items-center gap-x-3 rounded-xl px-2 py-2 transition-colors duration-150 [-webkit-touch-callout:none]",
    "grid-cols-[auto_minmax(0,1fr)_var(--row-status,0px)_var(--row-action,0px)_auto]",
    selected
      ? "bg-wash-strong"
      : "hover:bg-wash data-popup-open:bg-wash has-data-popup-open:bg-wash",
    muted && "text-muted-foreground [&_[data-slot=row-icon]]:opacity-55",
    className
  )
  const hover = onHover
    ? {
        onPointerEnter: (e: ReactPointerEvent) => e.pointerType === "mouse" && onHover(true),
        onPointerLeave: () => onHover(false),
      }
    : {}
  const data = { "data-row-id": id, "data-status-collapses": statusCollapses ? "" : undefined }
  if (!menu?.length || !menus)
    return (
      <div {...data} className={rowClass} {...hover}>
        {body}
      </div>
    )
  return (
    <menus.ContextRow actions={menu} row={<div {...data} className={rowClass} {...hover} />}>
      {body}
    </menus.ContextRow>
  )
}

/**
 * The rows of a short list (under ~50 records), ruled. For longer lists use
 * `WindowList` with the same `ItemRow`s.
 */
export function ItemList({
  label,
  children,
  className,
  style,
}: {
  /** What the list holds, for assistive technology. */
  label: string
  children: ReactNode
  className?: string
  style?: CSSProperties
}) {
  return (
    <div
      role="list"
      aria-label={label}
      style={style}
      className={cn("@container/list divide-y border-y [&>*]:py-px", className)}
    >
      {children}
    </div>
  )
}

/** One entry of an `ItemList`. */
export function ItemListEntry({ children }: { children: ReactNode }) {
  return <div role="listitem">{children}</div>
}
