import { useCallback, type ReactNode } from "react"
import { MoreHorizontalIcon, SearchIcon, XIcon } from "lucide-react"
import {
  ContextActionItems,
  DropdownActionItems,
  type MenuAction,
} from "@/components/app/action-menu"
import { ROW_ACTION } from "@/components/app/page"
import { Segmented } from "@/components/app/segmented"
import { Figure } from "@/components/app/time"
// Every list page gets row menus at once (see item-row.tsx).
import "@/components/app/row-menus"
import { Button } from "@/components/ui/button"
import {
  ContextMenu,
  ContextMenuContent,
  ContextMenuTrigger,
} from "@/components/ui/context-menu"
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuTrigger,
} from "@/components/ui/dropdown-menu"
import {
  Empty,
  EmptyContent,
  EmptyDescription,
  EmptyHeader,
  EmptyMedia,
  EmptyTitle,
} from "@/components/ui/empty"
import {
  InputGroup,
  InputGroupAddon,
  InputGroupButton,
  InputGroupInput,
} from "@/components/ui/input-group"
import {
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select"
import { Skeleton } from "@/components/ui/skeleton"
import { Tabs, TabsList, TabsTrigger } from "@/components/ui/tabs"
import { useWindowList } from "@/hooks/use-window-list"
import { cn } from "@/lib/utils"

/*
 * The list pages are built from these: a toolbar (search and filter
 * chips), then a ruled list of `ItemRow`s (window-virtualized with
 * `WindowList` when it can grow long). A row opens its record in the
 * inspector; it carries at most one inline action and its other actions
 * twice from one `MenuAction[]`: a context menu (right click, long press)
 * and a "…" button.
 *
 * Nothing in a row may change width on a poll: the status and action
 * columns have fixed widths (set once per list with `rowColumns`), times
 * use `Ago`, counts use `Figure`.
 */

/** The row above a list. It wraps by the page's width, not the window's. */
export function ListToolbar({
  children,
  className,
}: {
  children: ReactNode
  className?: string
}) {
  return (
    <div
      className={cn(
        "flex flex-col gap-2 @xl/main:flex-row @xl/main:flex-wrap @xl/main:items-center",
        className
      )}
    >
      {children}
    </div>
  )
}

export function SearchField({
  value,
  onChange,
  placeholder = "Search",
  label,
  className,
}: {
  value: string
  onChange: (value: string) => void
  placeholder?: string
  /** For assistive technology when the placeholder is not enough. */
  label?: string
  className?: string
}) {
  return (
    <InputGroup
      className={cn(
        "h-10 @xl/main:max-w-xs @xl/main:flex-1 @xl/main:basis-48",
        className
      )}
    >
      <InputGroupAddon>
        <SearchIcon />
      </InputGroupAddon>
      <InputGroupInput
        role="searchbox"
        aria-label={label ?? placeholder}
        placeholder={placeholder}
        value={value}
        maxLength={200}
        onChange={(e) => onChange(e.target.value)}
        onKeyDown={(e) => {
          if (e.key === "Escape" && value) {
            e.preventDefault()
            onChange("")
          }
        }}
      />
      {value && (
        <InputGroupAddon align="inline-end">
          <InputGroupButton
            size="icon-xs"
            aria-label="Clear search"
            onClick={() => onChange("")}
          >
            <XIcon />
          </InputGroupButton>
        </InputGroupAddon>
      )}
    </InputGroup>
  )
}

/** One filter among a few named options, as a select. */
export function FilterSelect<T extends string>({
  value,
  onChange,
  options,
  label,
  className,
}: {
  value: T
  onChange: (value: T) => void
  options: { value: T; label: string }[]
  label: string
  className?: string
}) {
  return (
    <Select value={value} onValueChange={(v) => onChange(v as T)}>
      <SelectTrigger
        aria-label={label}
        className={cn("h-10! min-w-32 flex-1 @xl/main:flex-none", className)}
      >
        <SelectValue>
          {(v: string) => options.find((o) => o.value === v)?.label ?? label}
        </SelectValue>
      </SelectTrigger>
      <SelectContent>
        {options.map((o) => (
          <SelectItem key={o.value} value={o.value}>
            {o.label}
          </SelectItem>
        ))}
      </SelectContent>
    </Select>
  )
}

/** Views of one list ("Active", "Revoked"), with their counts. */
export function ListViews<T extends string>({
  value,
  onChange,
  options,
  className,
}: {
  value: T
  onChange: (value: T) => void
  options: { value: T; label: string; count?: number }[]
  className?: string
}) {
  return (
    <Tabs
      value={value}
      onValueChange={(v) => onChange(v as T)}
      className={cn("@xl/main:ml-auto", className)}
    >
      <TabsList className="w-full [scrollbar-width:none] justify-start overflow-x-auto overflow-y-hidden @xl/main:w-auto [&::-webkit-scrollbar]:hidden">
        {options.map((o) => (
          <TabsTrigger key={o.value} value={o.value}>
            {o.label}
            {o.count !== undefined && (
              <span className="font-figure text-[11px] text-muted-foreground">
                {o.count}
              </span>
            )}
          </TabsTrigger>
        ))}
      </TabsList>
    </Tabs>
  )
}

/**
 * A list rendered against the window's scroll: only the rows on screen are
 * in the DOM, so a thousand rows cost what ten do, and the page keeps one
 * scrollbar. Rows may differ in height; they are measured.
 */
export function WindowList<T>({
  items,
  getKey,
  estimateSize = 60,
  renderRow,
  pin,
  className,
}: {
  items: T[]
  getKey: (item: T) => string
  estimateSize?: number | ((item: T) => number)
  renderRow: (item: T, index: number) => ReactNode
  /** A row kept in the DOM wherever the window stands (an opened one). */
  pin?: number | null
  className?: string
}) {
  const estimate = useCallback(
    (i: number) =>
      typeof estimateSize === "function" ? estimateSize(items[i]) : estimateSize,
    [estimateSize, items]
  )
  const key = useCallback((i: number) => getKey(items[i]), [getKey, items])
  const { virtual, margin, ref } = useWindowList({
    count: items.length,
    estimateSize: estimate,
    getItemKey: key,
    pin,
  })
  return (
    <div
      ref={ref}
      role="list"
      className={cn("@container/list relative border-b", className)}
      style={{ height: virtual.getTotalSize() }}
    >
      {virtual.getVirtualItems().map((row) => (
        <div
          key={row.key}
          role="listitem"
          data-index={row.index}
          ref={virtual.measureElement}
          className="absolute inset-x-0 top-0 border-t"
          style={{ transform: `translateY(${row.start - margin}px)` }}
        >
          {renderRow(items[row.index], row.index)}
        </div>
      ))}
    </div>
  )
}

/**
 * One record in a list: a leading tile, a title with its badges, a muted
 * meta line, and trailing facts. The whole row opens the record; its
 * actions live in the context menu and the "…" button.
 */
export function ListRow({
  leading,
  title,
  badges,
  meta,
  trailing,
  actions,
  onOpen,
  openLabel,
  muted = false,
  className,
}: {
  leading?: ReactNode
  title: ReactNode
  /** Status pills beside the title. */
  badges?: ReactNode
  meta?: ReactNode
  trailing?: ReactNode
  actions?: MenuAction[]
  onOpen?: () => void
  /** What opening does, for assistive technology ("Open Studio iPad"). */
  openLabel?: string
  /** Faded: revoked, expired, ended. */
  muted?: boolean
  className?: string
}) {
  const body = (
    <>
      {leading}
      <div className="min-w-0 flex-1">
        <div className="flex min-w-0 items-center gap-2 text-sm font-medium">
          {onOpen ? (
            <button
              type="button"
              onClick={onOpen}
              aria-label={openLabel}
              className="min-w-0 truncate text-left outline-none after:absolute after:inset-0 after:rounded-lg focus-visible:after:ring-3 focus-visible:after:ring-ring/40"
            >
              {title}
            </button>
          ) : (
            <span className="min-w-0 truncate">{title}</span>
          )}
          {badges}
        </div>
        {meta && (
          <div className="mt-0.5 flex min-w-0 flex-wrap items-center gap-x-1.5 text-xs text-muted-foreground">
            {meta}
          </div>
        )}
      </div>
      {trailing && (
        <div className="relative shrink-0 text-right">{trailing}</div>
      )}
      {actions && actions.length > 0 && (
        <DropdownMenu>
          <DropdownMenuTrigger
            render={
              <Button
                variant="ghost"
                size="icon-sm"
                aria-label="More actions"
                className={cn("relative shrink-0", ROW_ACTION)}
              />
            }
          >
            <MoreHorizontalIcon />
          </DropdownMenuTrigger>
          <DropdownMenuContent align="end" className="w-56">
            <DropdownActionItems actions={actions} />
          </DropdownMenuContent>
        </DropdownMenu>
      )}
    </>
  )
  const rowClass = cn(
    "group relative -mx-2 flex min-h-14 items-center gap-3 rounded-lg px-2 py-2.5 transition-colors [-webkit-touch-callout:none]",
    (onOpen || actions?.length) &&
      "hover:bg-wash data-popup-open:bg-wash has-data-popup-open:bg-wash",
    muted && "text-muted-foreground [&_[data-slot=row-icon]]:opacity-60",
    className
  )
  if (!actions?.length) return <div className={rowClass}>{body}</div>
  return (
    <ContextMenu>
      <ContextMenuTrigger render={<div className={rowClass} />}>
        {body}
      </ContextMenuTrigger>
      <ContextMenuContent className="w-56">
        <ContextActionItems actions={actions} />
      </ContextMenuContent>
    </ContextMenu>
  )
}

/** Nothing to list: why, and what to do about it. */
export function ListEmpty({
  icon,
  title,
  description,
  action,
  className,
}: {
  icon?: ReactNode
  title: ReactNode
  description?: ReactNode
  action?: ReactNode
  className?: string
}) {
  return (
    <Empty className={cn("border-y py-12", className)}>
      <EmptyHeader>
        {icon && <EmptyMedia variant="icon">{icon}</EmptyMedia>}
        <EmptyTitle>{title}</EmptyTitle>
        {description && <EmptyDescription>{description}</EmptyDescription>}
      </EmptyHeader>
      {action && <EmptyContent>{action}</EmptyContent>}
    </Empty>
  )
}

/** Rows still loading: quiet bars at the height rows will take. */
export function ListSkeleton({ rows = 6 }: { rows?: number }) {
  return (
    <div className="flex flex-col gap-2" aria-busy="true">
      {Array.from({ length: rows }, (_, i) => (
        <Skeleton key={i} className="h-14 rounded-lg" />
      ))}
    </div>
  )
}

/** A short note under a list (what history is kept, for how long). */
export function ListFootnote({ children }: { children: ReactNode }) {
  return (
    <p className="mt-3 text-[12px] leading-relaxed text-muted-foreground">
      {children}
    </p>
  )
}

/**
 * Filter chips above a list: one choice, each with its count. The counts
 * keep a fixed width, so a poll that changes one never moves the chips.
 */
export function FilterChips<T extends string>({
  value,
  onChange,
  options,
  label,
  className,
}: {
  value: T
  onChange: (value: T) => void
  options: { value: T; label: string; count?: number }[]
  /** What the chips filter, for assistive technology ("Filter devices"). */
  label: string
  className?: string
}) {
  return (
    <Segmented
      variant="chips"
      label={label}
      value={value}
      onChange={onChange}
      className={cn("@xl/main:ml-auto", className)}
      options={options.map((o) => ({
        value: o.value,
        label:
          o.count === undefined ? (
            o.label
          ) : (
            <span className="inline-flex items-center gap-1">
              {o.label}
              <Figure value={o.count} digits={1} className="opacity-60" />
            </span>
          ),
      }))}
    />
  )
}

export { ItemList, ItemListEntry, ItemRow, MetaDot, RowTile, rowColumns } from "@/components/app/item-row"
