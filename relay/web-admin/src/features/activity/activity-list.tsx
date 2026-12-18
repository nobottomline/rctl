import { memo, useCallback, useMemo } from "react"
import { UserRoundIcon } from "lucide-react"
import { ItemRow, MetaDot, RowTile, rowColumns } from "@/components/app/item-row"
import { useNow } from "@/components/app/time"
import { useWindowList } from "@/hooks/use-window-list"
import { actorPhrase, type ActorInfo } from "@/lib/actors"
import { TONE_TEXT } from "@/lib/audit"
import { fmtAbs } from "@/lib/format"
import { navigate } from "@/lib/router"
import { cn } from "@/lib/utils"
import { KIND_ICON } from "@/features/activity/actor-icon"
import { actorWho, clockTime, dayLabel, type LogItem, type Who } from "@/features/activity/model"

/*
 * The log itself: day headers and entries in one virtual list against the
 * window's scroll, so ten thousand entries cost what twenty do. Rows show
 * the time of day under their day's header, which never changes on a poll
 * (a relative "4m" would tick, and widen, on its own).
 */

type Row = { day: string } | { item: LogItem }

const ROW_HEIGHT = 62
const DAY_HEIGHT = 40

export function ActivityList({
  items,
  selectedId,
  who,
  onWho,
}: {
  items: LogItem[]
  selectedId?: string
  who: Who
  onWho: (who: Who) => void
}) {
  const nowMs = useNow()
  const rows = useMemo(() => {
    const out: Row[] = []
    let day = ""
    for (const item of items) {
      if (item.day !== day) out.push({ day: (day = item.day) })
      out.push({ item })
    }
    return out
  }, [items])

  const estimateSize = useCallback((i: number) => ("day" in rows[i] ? DAY_HEIGHT : ROW_HEIGHT), [rows])
  const getItemKey = useCallback((i: number) => {
    const row = rows[i]
    return "day" in row ? `d:${row.day}` : row.item.id
  }, [rows])
  const pin = useMemo(() => (selectedId ? rows.findIndex((r) => "item" in r && r.item.id === selectedId) : -1), [rows, selectedId])
  const { virtual, margin, ref } = useWindowList({
    count: rows.length,
    estimateSize,
    getItemKey,
    pin: pin >= 0 ? pin : null,
    overscan: 10,
  })

  return (
    <div
      ref={ref}
      role="list"
      aria-label="Activity"
      className="@container/list relative border-b"
      style={{ ...rowColumns({ status: "4.5rem" }), height: virtual.getTotalSize() }}
    >
      {virtual.getVirtualItems().map((v) => {
        const row = rows[v.index]
        return (
          <div
            key={v.key}
            data-index={v.index}
            ref={virtual.measureElement}
            role={"day" in row ? "presentation" : "listitem"}
            className="absolute inset-x-0 top-0"
            style={{ transform: `translateY(${v.start - margin}px)` }}
          >
            {"day" in row ? (
              <h2 className="flex h-10 items-end border-b pb-1.5 text-[12px] font-medium text-muted-foreground">
                {dayLabel(row.day, nowMs)}
              </h2>
            ) : (
              <div className={cn("py-px", !("day" in (rows[v.index + 1] ?? { day: "" })) && "border-b")}>
                <LogRow item={row.item} selected={row.item.id === selectedId} chosen={who} onWho={onWho} />
              </div>
            )}
          </div>
        )
      })}
    </div>
  )
}

const LogRow = memo(function LogRow({
  item,
  selected,
  chosen,
  onWho,
}: {
  item: LogItem
  selected: boolean
  chosen: Who
  onWho: (who: Who) => void
}) {
  const e = item.entry
  const Icon = item.icon
  return (
    <ItemRow
      id={item.id}
      glyph={
        <RowTile>
          <Icon className={TONE_TEXT[item.tone]} />
        </RowTile>
      }
      title={item.label}
      meta={
        <>
          {item.actor && item.actor.kind !== "system" ? (
            <ActorChip actor={item.actor} chosen={chosen} onWho={onWho} />
          ) : item.actor ? (
            <span>Automatic</span>
          ) : e.ip ? (
            <span className="font-mono text-[11.5px]">{e.ip}</span>
          ) : null}
          {item.target && (
            <>
              <MetaDot />
              <span>{item.target}</span>
            </>
          )}
        </>
      }
      status={
        <time
          dateTime={new Date(e.ts * 1000).toISOString()}
          title={fmtAbs(e.ts)}
          className="font-figure text-[12px] whitespace-nowrap text-muted-foreground tabular-nums"
        >
          {clockTime(e.ts)}
        </time>
      }
      selected={selected}
      onOpen={() => navigate({ page: "activity", id: item.id })}
      openLabel={`${item.label}${item.actor ? `, ${actorPhrase(item.actor)}` : ""}, ${fmtAbs(e.ts)}`}
    />
  )
})

/**
 * Who acted, as a small button: one press shows only what they did, a
 * second press shows everyone again. It sits above the row's own button.
 */
function ActorChip({ actor, chosen, onWho }: { actor: ActorInfo; chosen: Who; onWho: (who: Who) => void }) {
  const who = actorWho(actor)
  const on = chosen === who
  const Icon = KIND_ICON[actor.kind] ?? UserRoundIcon
  return (
    <button
      type="button"
      onClick={() => onWho(on ? "all" : who)}
      aria-pressed={on}
      title={on ? "Show everyone" : `Show only ${actor.label}`}
      className={cn(
        "relative z-10 -mx-1 inline-flex max-w-[16rem] min-w-0 items-center gap-1 rounded-md px-1 py-px outline-none transition-colors",
        "hover:bg-wash-strong hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring/50",
        on && "bg-brand/10 text-brand hover:bg-brand/15 hover:text-brand",
        !actor.live && !on && "text-muted-foreground/80"
      )}
    >
      <Icon aria-hidden className="size-3 shrink-0" />
      <span className="truncate">{actorPhrase(actor)}</span>
    </button>
  )
}
