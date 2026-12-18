import { useCallback, useMemo, useState } from "react"
import { ActivityIcon } from "lucide-react"
import {
  FilterChips,
  ItemRow,
  ListEmpty,
  ListToolbar,
  rowColumns,
  SearchField,
  WindowList,
} from "@/components/app/list"
import { PageHeader } from "@/components/app/page"
import { Ago } from "@/components/app/time"
import { useListStepping } from "@/hooks/use-list-stepping"
import { actorContext, describeActor } from "@/lib/actors"
import { useAdminData } from "@/lib/admin-data"
import { auditMeta, TONE_TEXT } from "@/lib/audit"
import { navigate, useRoute } from "@/lib/router"
import { cn } from "@/lib/utils"
import type { AuditEntry } from "@/types"

/*
 * The audit log, newest first, virtualized. Interim version on the shared
 * list and inspector frame; the Activity owner adds the facet filters and
 * the rest (see README, ownership). Rows carry no actions.
 */

type Filter = "all" | "admin" | "controller" | "device" | "system"

export function ActivityPage() {
  const { audit, sessions, controllers } = useAdminData()
  const { id } = useRoute()
  const [query, setQuery] = useState("")
  const [filter, setFilter] = useState<Filter>("all")
  const actors = useMemo(() => actorContext(sessions, controllers), [sessions, controllers])

  const counts = useMemo(() => {
    const c: Record<Filter, number> = { all: audit.length, admin: 0, controller: 0, device: 0, system: 0 }
    for (const e of audit) {
      const kind = e.actor_kind ?? (e.session_id ? "admin" : "")
      if (kind && kind in c) c[kind as Filter]++
    }
    return c
  }, [audit])

  const shown = useMemo(() => {
    const q = query.trim().toLowerCase()
    return audit.filter((e) => {
      const kind = e.actor_kind ?? (e.session_id ? "admin" : "")
      if (filter !== "all" && kind !== filter) return false
      if (!q) return true
      const actor = describeActor(e, actors)
      return `${auditMeta(e.event).label} ${actor?.label ?? ""} ${e.ip} ${e.detail ?? ""}`.toLowerCase().includes(q)
    })
  }, [audit, filter, query, actors])

  const ids = useMemo(() => shown.map((e) => String(e.id)), [shown])
  useListStepping({
    ids,
    selectedId: id,
    onSelect: (next) => navigate({ page: "activity", id: next }, { replace: true }),
  })
  const pin = id ? ids.indexOf(id) : -1
  const getKey = useCallback((e: AuditEntry) => String(e.id), [])

  return (
    <div className="flex flex-col">
      <PageHeader title="Activity" subtitle="Who did what on the relay, newest first." />
      <ListToolbar className="mb-3">
        <SearchField value={query} onChange={setQuery} placeholder="Search activity" />
        <FilterChips
          label="Filter by who acted"
          value={filter}
          onChange={setFilter}
          options={[
            { value: "all", label: "All" },
            { value: "admin", label: "Admin", count: counts.admin },
            { value: "controller", label: "Controllers", count: counts.controller },
            { value: "device", label: "Devices", count: counts.device },
            { value: "system", label: "Relay", count: counts.system },
          ]}
        />
      </ListToolbar>
      {shown.length === 0 ? (
        <ListEmpty icon={<ActivityIcon />} title={audit.length ? "Nothing matches" : "Nothing has happened yet"} />
      ) : (
        <div style={rowColumns({ status: "3.25rem" })}>
          <WindowList
            items={shown}
            getKey={getKey}
            estimateSize={61}
            pin={pin >= 0 ? pin : null}
            className="border-t-0"
            renderRow={(e) => {
              const m = auditMeta(e.event)
              const actor = describeActor(e, actors)
              return (
                <ItemRow
                  id={String(e.id)}
                  glyph={
                    <span data-slot="row-icon" className="grid size-9 place-items-center rounded-xl bg-wash">
                      <m.icon className={cn("size-4", TONE_TEXT[m.tone])} />
                    </span>
                  }
                  title={m.label}
                  meta={
                    actor ? (
                      <span>{actor.kind === "controller" ? `by ${actor.label}` : actor.label}</span>
                    ) : e.ip ? (
                      <span className="font-mono text-[11.5px]">{e.ip}</span>
                    ) : undefined
                  }
                  status={<Ago ts={e.ts} />}
                  selected={id === String(e.id)}
                  onOpen={() => navigate({ page: "activity", id: String(e.id) })}
                  openLabel={`${m.label}, details`}
                />
              )
            }}
          />
        </div>
      )}
    </div>
  )
}
