import { useMemo, useState } from "react"
import { MonitorSmartphoneIcon, PlusIcon } from "lucide-react"
import { DEVICE_ROW_COLUMNS, DeviceRow } from "@/components/app/device-row"
import { FilterChips, ItemList, ItemListEntry, ListEmpty, ListSkeleton, ListToolbar, rowColumns, SearchField } from "@/components/app/list"
import { PageHeader } from "@/components/app/page"
import { Button } from "@/components/ui/button"
import { deviceMenu } from "@/features/devices/device-menu"
import { useListStepping } from "@/hooks/use-list-stepping"
import { useAdminData } from "@/lib/admin-data"
import { useDeviceActions } from "@/lib/device-actions"
import { isEnrolled, isOnline, needsAttention, onlineSentence } from "@/lib/online"
import { navigate, openAddDevice, useRoute } from "@/lib/router"
import { byDevice } from "@/lib/sort"

/*
 * Every enrolled device. Interim version on the shared list and inspector
 * frame; the Devices owner builds it out (see README, ownership).
 */

type Filter = "all" | "online" | "attention" | "revoked"

export function DevicesPage() {
  const { devices, counts, grants, loading } = useAdminData()
  const { run } = useDeviceActions()
  const { id } = useRoute()
  const [query, setQuery] = useState("")
  const [filter, setFilter] = useState<Filter>("all")

  const liveIds = useMemo(
    () => new Set(grants.filter((g) => g.status === "active" && g.connections > 0).map((g) => g.device_id)),
    [grants]
  )
  const shown = useMemo(() => {
    const q = query.trim().toLowerCase()
    return devices
      .filter((d) => {
        if (filter === "revoked" ? d.status !== "revoked" : !isEnrolled(d)) return false
        if (filter === "online" && !isOnline(d)) return false
        if (filter === "attention" && !needsAttention(d)) return false
        return !q || `${d.name} ${d.id} ${d.package_version ?? ""}`.toLowerCase().includes(q)
      })
      .sort(byDevice)
  }, [devices, filter, query])

  useListStepping({
    ids: shown.map((d) => d.id),
    selectedId: id,
    onSelect: (next) => navigate({ page: "devices", id: next }, { replace: true }),
  })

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
            { value: "revoked", label: "Revoked", count: counts.revoked },
          ]}
        />
      </ListToolbar>
      {loading && devices.length === 0 ? (
        <ListSkeleton />
      ) : shown.length === 0 ? (
        <ListEmpty
          icon={<MonitorSmartphoneIcon />}
          title={devices.length === 0 ? "No devices yet" : "Nothing matches"}
          description={
            devices.length === 0
              ? "Enroll an iPhone or iPad to reach it through this relay."
              : "Try another search or filter."
          }
          action={
            devices.length === 0 && (
              <Button onClick={openAddDevice}>
                <PlusIcon />
                Add device
              </Button>
            )
          }
        />
      ) : (
        <ItemList label="Devices" style={rowColumns(DEVICE_ROW_COLUMNS)}>
          {shown.map((d) => (
            <ItemListEntry key={d.id}>
              <DeviceRow
                device={d}
                live={liveIds.has(d.id) && isOnline(d)}
                selected={id === d.id}
                onOpen={() => navigate({ page: "devices", id: d.id })}
                menu={deviceMenu(d, run)}
              />
            </ItemListEntry>
          ))}
        </ItemList>
      )}
    </div>
  )
}
