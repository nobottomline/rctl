import { useMemo, useState } from "react"
import { ChevronRightIcon, MonitorSmartphoneIcon, PlusIcon } from "lucide-react"
import { FilterChips, ItemList, ItemListEntry, ListEmpty, ListSkeleton, ListToolbar, rowColumns, SearchField } from "@/components/app/list"
import { PageHeader } from "@/components/app/page"
import { Figure } from "@/components/app/time"
import { Button } from "@/components/ui/button"
import { DEVICE_LIST_COLUMNS, DeviceListRow } from "@/features/devices/device-list-row"
import { deviceMenu } from "@/features/devices/device-menu"
import { useListStepping } from "@/hooks/use-list-stepping"
import { useAdminData } from "@/lib/admin-data"
import { useDeviceActions } from "@/lib/device-actions"
import { isEnrolled, isOnline, needsAttention, onlineSentence } from "@/lib/online"
import { navigate, openAddDevice, useRoute } from "@/lib/router"
import { byDevice } from "@/lib/sort"
import { cn } from "@/lib/utils"
import type { Device } from "@/types"

/*
 * Every device the relay knows. Enrolled devices first, in the one order
 * (what needs the admin, then name); revoked ones are kept for history in
 * a quiet group at the bottom, closed until asked for. A row opens the
 * device in the inspector; its one inline action and the "…" menu act on
 * it in place.
 */

type Filter = "all" | "online" | "attention"

export function DevicesPage() {
  const { devices, counts, grants, loading } = useAdminData()
  const { run } = useDeviceActions()
  const { id } = useRoute()
  const [query, setQuery] = useState("")
  const [filter, setFilter] = useState<Filter>("all")
  const [revokedOpen, setRevokedOpen] = useState(false)

  const liveIds = useMemo(
    () => new Set(grants.filter((g) => g.status === "active" && g.connections > 0).map((g) => g.device_id)),
    [grants]
  )
  const { enrolled, revoked } = useMemo(() => {
    const q = query.trim().toLowerCase()
    const matches = (d: Device) => !q || `${d.name} ${d.id} ${d.package_version ?? ""}`.toLowerCase().includes(q)
    const enrolled = devices
      .filter((d) => {
        if (!isEnrolled(d) || !matches(d)) return false
        if (filter === "online") return isOnline(d)
        if (filter === "attention") return needsAttention(d)
        return true
      })
      .sort(byDevice)
    // Revoked devices are history: shown only with no filter narrowing to
    // live states, and searched like the rest.
    const revoked = filter === "all" ? devices.filter((d) => !isEnrolled(d) && matches(d)).sort(byDevice) : []
    return { enrolled, revoked }
  }, [devices, filter, query])

  // A link straight to a revoked device opens its group.
  const selectedRevoked = !!id && revoked.some((d) => d.id === id)
  const showRevoked = revokedOpen || selectedRevoked || (!!query.trim() && enrolled.length === 0)

  useListStepping({
    ids: [...enrolled, ...(showRevoked ? revoked : [])].map((d) => d.id),
    selectedId: id,
    onSelect: (next) => navigate({ page: "devices", id: next }, { replace: true }),
  })

  const row = (d: Device) => (
    <ItemListEntry key={d.id}>
      <DeviceListRow
        device={d}
        live={liveIds.has(d.id) && isOnline(d)}
        selected={id === d.id}
        onOpen={() => navigate({ page: "devices", id: d.id })}
        menu={deviceMenu(d, run)}
      />
    </ItemListEntry>
  )

  // "Needs attention" with nothing in it is good news, not a dead end.
  const calm = filter === "attention" && !query.trim()
  return (
    <div className="flex flex-col">
      <PageHeader
        title="Devices"
        subtitle={onlineSentence(counts)}
        actions={
          <Button variant="secondary" onClick={openAddDevice}>
            <PlusIcon />
            Add device
          </Button>
        }
      />
      <ListToolbar className="mb-3">
        <SearchField value={query} onChange={setQuery} placeholder="Search devices" />
        <FilterChips
          label="Filter devices"
          value={filter}
          onChange={setFilter}
          options={[
            { value: "all", label: "All", count: counts.total },
            { value: "online", label: "Online", count: counts.online },
            { value: "attention", label: "Needs attention", count: counts.attention },
          ]}
        />
      </ListToolbar>
      {loading && devices.length === 0 ? (
        <ListSkeleton />
      ) : enrolled.length > 0 ? (
        <ItemList label="Devices" style={rowColumns(DEVICE_LIST_COLUMNS)}>
          {enrolled.map(row)}
        </ItemList>
      ) : counts.total === 0 ? (
        <ListEmpty
          icon={<MonitorSmartphoneIcon />}
          title="No devices yet"
          description="Enroll an iPhone or iPad to reach it through this relay."
          action={
            <Button onClick={openAddDevice}>
              <PlusIcon />
              Add device
            </Button>
          }
        />
      ) : (
        <ListEmpty
          icon={<MonitorSmartphoneIcon />}
          title={calm ? "Nothing needs you" : "Nothing matches"}
          description={calm ? "Every device is approved and up to date." : "Try another search or filter."}
          action={
            !calm && (
              <Button
                variant="secondary"
                onClick={() => {
                  setQuery("")
                  setFilter("all")
                }}
              >
                Show all devices
              </Button>
            )
          }
        />
      )}
      {revoked.length > 0 && (
        <section className="mt-6">
          <button
            type="button"
            aria-expanded={showRevoked}
            aria-controls="revoked-devices"
            onClick={() => setRevokedOpen(!showRevoked)}
            className="-mx-2 flex h-9 items-center gap-1.5 rounded-lg px-2 text-[12.5px] font-medium text-muted-foreground transition-colors outline-none hover:text-foreground focus-visible:ring-3 focus-visible:ring-ring/40"
          >
            <ChevronRightIcon
              aria-hidden
              className={cn("size-3.5 transition-transform duration-200 ease-out", showRevoked && "rotate-90")}
            />
            Revoked
            <Figure value={revoked.length} digits={1} className="opacity-70" />
          </button>
          {showRevoked && (
            <div id="revoked-devices">
              <p className="mt-0.5 mb-2 text-[12.5px] text-muted-foreground">
                Kept for history. A revoked device can’t reconnect; enroll it again to use it.
              </p>
              <ItemList label="Revoked devices" style={rowColumns(DEVICE_LIST_COLUMNS)}>
                {revoked.map(row)}
              </ItemList>
            </div>
          )}
        </section>
      )}
    </div>
  )
}
