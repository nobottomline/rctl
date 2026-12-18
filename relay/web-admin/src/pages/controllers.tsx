import { useMemo, useState } from "react"
import { PlusIcon, ShieldAlertIcon, SmartphoneIcon, Trash2Icon } from "lucide-react"
import {
  FilterChips,
  ItemList,
  ItemListEntry,
  ItemRow,
  ListEmpty,
  ListFootnote,
  ListSkeleton,
  ListToolbar,
  MetaDot,
  RowTile,
  rowColumns,
  SearchField,
} from "@/components/app/list"
import { PageHeader } from "@/components/app/page"
import { StatusDot, StatusPill } from "@/components/app/status"
import { compactAgo, useNow } from "@/components/app/time"
import { Button } from "@/components/ui/button"
import { askController, ControllerDialogs, controllerMenu } from "@/features/controllers/controller-actions"
import { ControllerIcon, isActive, isOnline, modelName, permissionCount, presenceOf } from "@/features/controllers/look"
import { useListStepping } from "@/hooks/use-list-stepping"
import { useAdminData } from "@/lib/admin-data"
import { fmtAbs, fmtDurationLong } from "@/lib/format"
import { navigate, useRoute } from "@/lib/router"
import { holdsRelayAdmin } from "@/lib/scopes"
import { byController } from "@/lib/sort"
import type { Controller } from "@/types"

/*
 * Paired controller apps: phones and iPads running rctl that connect
 * through this relay. A row opens the controller in the inspector, where
 * its permissions are edited; "Pair controller" issues a one-time code.
 */

type Filter = "all" | "online" | "revoked"

export function ControllersPage() {
  const { controllers, status, loading } = useAdminData()
  const { id } = useRoute()
  const [query, setQuery] = useState("")
  const [filter, setFilter] = useState<Filter>("all")

  const active = controllers.filter(isActive)
  const online = active.filter(isOnline).length
  const revoked = controllers.length - active.length
  const shown = useMemo(() => {
    const q = query.trim().toLowerCase()
    return controllers
      .filter((c) => {
        if (filter === "revoked" ? isActive(c) : !isActive(c)) return false
        if (filter === "online" && !isOnline(c)) return false
        return !q || `${c.name} ${modelName(c)} ${c.client?.device_name ?? ""} ${c.id}`.toLowerCase().includes(q)
      })
      .sort(byController)
  }, [controllers, filter, query])

  useListStepping({
    ids: shown.map((c) => c.id),
    selectedId: id,
    onSelect: (next) => navigate({ page: "controllers", id: next }, { replace: true }),
  })

  const retention = status?.history_retention_seconds ?? 0
  const pair = () => askController({ kind: "pair" })

  return (
    <div className="flex flex-col">
      <PageHeader
        title="Controllers"
        subtitle={
          active.length ? (
            <>
              <span className="tabular-nums">{online}</span> of <span className="tabular-nums">{active.length}</span> online
            </>
          ) : (
            "None paired"
          )
        }
        actions={
          <Button variant="secondary" onClick={pair}>
            <PlusIcon />
            Pair controller
          </Button>
        }
      />
      <ListToolbar className="mb-3">
        <SearchField value={query} onChange={setQuery} placeholder="Search controllers" />
        <FilterChips
          label="Filter controllers"
          value={filter}
          onChange={setFilter}
          options={[
            { value: "all", label: "All", count: active.length },
            { value: "online", label: "Online", count: online },
            { value: "revoked", label: "Revoked", count: revoked },
          ]}
        />
      </ListToolbar>

      {loading && controllers.length === 0 ? (
        <ListSkeleton rows={4} />
      ) : shown.length === 0 ? (
        <Empty filter={filter} searching={!!query.trim()} none={controllers.length === 0} onPair={pair} />
      ) : (
        <ItemList label="Controllers" style={rowColumns({ status: "6.5rem" })}>
          {shown.map((c) => (
            <ItemListEntry key={c.id}>
              <ControllerRow controller={c} selected={id === c.id} />
            </ItemListEntry>
          ))}
        </ItemList>
      )}

      {filter === "revoked" && revoked > 0 && (
        <div className="flex flex-wrap items-start justify-between gap-x-4">
          <ListFootnote>
            Revoked controllers have no access. They stay here for reference
            {retention > 0 ? ` and go by themselves after ${fmtDurationLong(retention)}` : ""}.
          </ListFootnote>
          <Button
            variant="ghost"
            size="sm"
            className="-mr-2 mt-2 text-destructive hover:bg-destructive/10 hover:text-destructive"
            onClick={() => askController({ kind: "clear" })}
          >
            <Trash2Icon />
            Clear history
          </Button>
        </div>
      )}

      <ControllerDialogs />
    </div>
  )
}

function ControllerRow({ controller: c, selected }: { controller: Controller; selected: boolean }) {
  const p = presenceOf(c)
  const active = isActive(c)
  return (
    <ItemRow
      id={c.id}
      glyph={
        <RowTile>
          <ControllerIcon controller={c} />
        </RowTile>
      }
      title={c.name}
      badges={active && holdsRelayAdmin(c.scopes) ? <RelayAdminBadge /> : undefined}
      meta={
        <>
          <span className="inline-flex items-center gap-x-1.5 @[34rem]/list:hidden">
            {p.label}
            <MetaDot />
          </span>
          <span>{modelName(c)}</span>
          {/* On a very narrow list the model is enough. */}
          <span className="inline-flex items-center gap-x-1.5 @max-[22rem]/list:hidden">
            <MetaDot />
            {active ? <span className="min-w-0 truncate">{permissionCount(c)}</span> : <RevokedWhen ts={c.revoked_at} />}
          </span>
        </>
      }
      status={
        <StatusDot tone={p.tone} pulse={p.pulse} className="text-[12.5px]">
          {p.label}
        </StatusDot>
      }
      statusCollapses
      menu={controllerMenu(c)}
      selected={selected}
      onOpen={() => navigate({ page: "controllers", id: c.id })}
      openLabel={`${c.name}, details`}
      muted={!active}
    />
  )
}

/** A pill on a roomy list, a glyph on a narrow one, so the name keeps its room. */
function RelayAdminBadge() {
  return (
    <>
      <StatusPill tone="warning" title="Can administer the relay" className="@max-[30rem]/list:hidden">
        Relay admin
      </StatusPill>
      <ShieldAlertIcon
        role="img"
        aria-label="Relay admin"
        className="size-3.5 shrink-0 text-warning @[30rem]/list:hidden"
      />
    </>
  )
}

/** "revoked 3d ago", "revoked Oct 21" */
function RevokedWhen({ ts }: { ts?: number }) {
  const nowMs = useNow()
  if (!ts) return <span>revoked</span>
  const text = compactAgo(ts, nowMs)
  const when = text === "now" ? "just now" : /^\d+[mhd]$/.test(text) ? `${text} ago` : text
  return (
    <time dateTime={new Date(ts * 1000).toISOString()} title={fmtAbs(ts)} className="tabular-nums">
      revoked {when}
    </time>
  )
}

function Empty({
  filter,
  searching,
  none,
  onPair,
}: {
  filter: Filter
  searching: boolean
  none: boolean
  onPair: () => void
}) {
  if (none)
    return (
      <ListEmpty
        icon={<SmartphoneIcon />}
        title="No controllers paired"
        description="Pair the rctl app on a phone or iPad to control devices from it."
        action={
          <Button onClick={onPair}>
            <PlusIcon />
            Pair controller
          </Button>
        }
      />
    )
  if (searching) return <ListEmpty icon={<SmartphoneIcon />} title="Nothing matches" description="Try another name or filter." />
  if (filter === "online")
    return (
      <ListEmpty
        icon={<SmartphoneIcon />}
        title="None online"
        description="A controller shows as online while the app is open on its phone."
      />
    )
  if (filter === "revoked") return <ListEmpty icon={<SmartphoneIcon />} title="No revoked controllers" />
  return (
    <ListEmpty
      icon={<SmartphoneIcon />}
      title="No active controllers"
      description="Revoked ones are under Revoked."
      action={
        <Button onClick={onPair}>
          <PlusIcon />
          Pair controller
        </Button>
      }
    />
  )
}
