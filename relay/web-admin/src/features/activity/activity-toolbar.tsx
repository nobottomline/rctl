import { useMemo, type ReactNode } from "react"
import { CalendarClockIcon, ShapesIcon, UserRoundIcon } from "lucide-react"
import { ListToolbar, SearchField } from "@/components/app/list"
import {
  Select,
  SelectContent,
  SelectGroup,
  SelectItem,
  SelectLabel,
  SelectSeparator,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select"
import {
  ACTOR_KINDS,
  actorWho,
  EVENT_GROUPS,
  WHEN_OPTIONS,
  type EventGroup,
  type Filters,
  type LogItem,
  type When,
  type Who,
} from "@/features/activity/model"
import { cn } from "@/lib/utils"
import type { AuditActorKind } from "@/types"

/*
 * Search and three facets above the log: who acted (a kind of actor, or
 * one of them), what kind of event, and when. Counts are over the whole
 * loaded log, so they do not jump while the other facets change.
 */

type ActorOption = { who: Who; label: string; sub: string; live: boolean; count: number }

export function ActivityToolbar({
  items,
  filters,
  onChange,
}: {
  items: LogItem[]
  filters: Filters
  onChange: (patch: Partial<Filters>) => void
}) {
  const facets = useMemo(() => {
    const kinds = new Map<string, number>()
    const groups = new Map<string, number>()
    const actors = new Map<AuditActorKind, Map<Who, ActorOption>>()
    for (const item of items) {
      if (item.kind) kinds.set(item.kind, (kinds.get(item.kind) ?? 0) + 1)
      groups.set(item.group, (groups.get(item.group) ?? 0) + 1)
      const a = item.actor
      if (!a || !a.kind || a.kind === "system") continue
      let bucket = actors.get(a.kind)
      if (!bucket) actors.set(a.kind, (bucket = new Map()))
      const who = actorWho(a)
      const seen = bucket.get(who)
      if (seen) seen.count++
      else bucket.set(who, { who, label: a.label, sub: a.sub, live: a.live, count: 1 })
    }
    const sorted = new Map<AuditActorKind, ActorOption[]>()
    for (const [kind, bucket] of actors)
      sorted.set(
        kind,
        [...bucket.values()].sort(
          (x, y) => Number(y.live) - Number(x.live) || x.label.localeCompare(y.label) || x.who.localeCompare(y.who)
        )
      )
    return { kinds, groups, actors: sorted }
  }, [items])

  // The chosen actor stays nameable even when filters hide its entries.
  const whoLabel = (who: Who): string => {
    if (who === "all") return "Anyone"
    if (who.startsWith("kind:")) return ACTOR_KINDS.find((k) => `kind:${k.value}` === who)?.plural ?? "Anyone"
    for (const options of facets.actors.values()) {
      const hit = options.find((o) => o.who === who)
      if (hit) return hit.label
    }
    return "One actor"
  }

  return (
    <ListToolbar>
      <SearchField
        value={filters.query}
        onChange={(query) => onChange({ query })}
        placeholder="Search activity"
        className="@xl/main:max-w-sm"
      />
      <div className="grid grid-cols-3 gap-2 @xl/main:ml-auto @xl/main:flex">
        <Facet
          label="Who acted"
          icon={<UserRoundIcon />}
          value={filters.who}
          onChange={(who) => onChange({ who })}
          display={whoLabel}
          active={filters.who !== "all"}
        >
          <SelectItem value="all">Anyone</SelectItem>
          {ACTOR_KINDS.map((k) => {
            const n = facets.kinds.get(k.value) ?? 0
            if (!n && filters.who !== `kind:${k.value}`) return null
            return (
              <SelectItem key={k.value} value={`kind:${k.value}`}>
                <span className="flex-1">{k.value === "system" ? "Relay (automatic)" : `All ${k.plural.toLowerCase()}`}</span>
                <Count n={n} />
              </SelectItem>
            )
          })}
          {ACTOR_KINDS.filter((k) => facets.actors.get(k.value)?.length).map((k) => (
            <SelectGroup key={k.value}>
              <SelectSeparator />
              <SelectLabel>{k.plural}</SelectLabel>
              {facets.actors.get(k.value)!.map((o) => (
                <SelectItem key={o.who} value={o.who}>
                  <span className={cn("flex-1 truncate", !o.live && "text-muted-foreground")}>
                    {o.label}
                    {!o.live && k.value === "admin" && " · signed out"}
                    {!o.live && (k.value === "controller" || k.value === "device") && " · removed"}
                  </span>
                  <Count n={o.count} />
                </SelectItem>
              ))}
            </SelectGroup>
          ))}
        </Facet>
        <Facet
          label="Kind of event"
          icon={<ShapesIcon />}
          value={filters.what}
          onChange={(what) => onChange({ what })}
          display={(v) => (v === "all" ? "All events" : (EVENT_GROUPS.find((g) => g.value === v)?.label ?? "All events"))}
          active={filters.what !== "all"}
        >
          <SelectItem value="all">All events</SelectItem>
          <SelectSeparator />
          {EVENT_GROUPS.map((g) => (
            <SelectItem key={g.value} value={g.value}>
              <span className="flex-1">{g.label}</span>
              <Count n={facets.groups.get(g.value) ?? 0} />
            </SelectItem>
          ))}
        </Facet>
        <Facet
          label="When"
          icon={<CalendarClockIcon />}
          value={filters.when}
          onChange={(when) => onChange({ when })}
          display={(v) => WHEN_OPTIONS.find((o) => o.value === v)?.label ?? "Any time"}
          active={filters.when !== "all"}
        >
          {WHEN_OPTIONS.map((o) => (
            <SelectItem key={o.value} value={o.value}>
              {o.label}
            </SelectItem>
          ))}
        </Facet>
      </div>
    </ListToolbar>
  )
}

function Count({ n }: { n: number }) {
  return <span className="ml-4 font-figure text-[12px] text-muted-foreground tabular-nums">{n.toLocaleString()}</span>
}

function Facet<T extends Who | EventGroup | "all" | When>({
  label,
  icon,
  value,
  onChange,
  display,
  active,
  children,
}: {
  label: string
  icon: ReactNode
  value: T
  onChange: (value: T) => void
  display: (value: T) => string
  active: boolean
  children: ReactNode
}) {
  return (
    <Select value={value} onValueChange={(v) => v != null && onChange(v as T)}>
      <SelectTrigger
        aria-label={label}
        title={label}
        className={cn(
          "h-10! w-full min-w-0 rounded-xl @xl/main:w-auto @xl/main:max-w-56",
          // Three across a 320 px phone: the label needs the chevron's room.
          "@max-[22rem]/main:pr-2.5 @max-[22rem]/main:[&>svg:last-child]:hidden",
          active && "border-brand/40 bg-brand/8 text-brand dark:bg-brand/12 [&_svg]:text-brand"
        )}
      >
        <span aria-hidden className="hidden text-muted-foreground sm:inline-flex [&_svg]:size-4">
          {icon}
        </span>
        <SelectValue className="min-w-0 truncate">{(v: T) => display(v)}</SelectValue>
      </SelectTrigger>
      <SelectContent align="end" className="max-h-[min(28rem,var(--available-height))]">
        {children}
      </SelectContent>
    </Select>
  )
}
