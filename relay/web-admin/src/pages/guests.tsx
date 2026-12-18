import { useMemo, useState } from "react"
import { BanIcon, Link2Icon, MoreHorizontalIcon, PlusIcon, Trash2Icon } from "lucide-react"
import { DropdownActionItems, type MenuAction } from "@/components/app/action-menu"
import {
  FilterChips,
  ItemList,
  ItemListEntry,
  ItemRow,
  ListEmpty,
  ListToolbar,
  MetaDot,
  RowTile,
  rowColumns,
  SearchField,
} from "@/components/app/list"
import { PageHeader } from "@/components/app/page"
import { StatusDot } from "@/components/app/status"
import { useNow } from "@/components/app/time"
import { Button } from "@/components/ui/button"
import { DropdownMenu, DropdownMenuContent, DropdownMenuTrigger } from "@/components/ui/dropdown-menu"
import { CreateLinkDialog } from "@/features/guests/create-link-dialog"
import { useGuestActions } from "@/features/guests/guest-actions"
import { grantTitle, guestPhase, isOpenGrant, isOpenPhase, phaseLook, phaseWhen } from "@/features/guests/guest-state"
import { useListStepping } from "@/hooks/use-list-stepping"
import { useAdminData } from "@/lib/admin-data"
import type { GuestGrant } from "@/lib/guestAccess"
import { closeRecord, navigate, useRoute } from "@/lib/router"
import { byGuest } from "@/lib/sort"

/*
 * Guest links: who can use which device from a browser, and until when.
 * Active links work now (opened or not yet); ended ones are kept for
 * reference until deleted. A row opens the link in the inspector, which
 * holds the permission editor.
 */

type Filter = "active" | "ended"

const RELAY_FEATURE = "browser.guest_sessions_v1"

export function GuestsPage() {
  const { grants, status } = useAdminData()
  const { id } = useRoute()
  const now = useNow()
  const [query, setQuery] = useState("")
  const [filter, setFilter] = useState<Filter>("active")
  const [creating, setCreating] = useState(false)
  const actions = useGuestActions({ onDeleted: (gone) => gone === id && closeRecord() })

  // Counts follow the relay's status, as the overview's do.
  const active = grants.filter(isOpenGrant)
  const connected = active.filter((g) => g.status === "active" && g.connections > 0).length
  const shown = useMemo(() => {
    const q = query.trim().toLowerCase()
    return grants
      .filter((g) => (filter === "active" ? isOpenGrant(g) : !isOpenGrant(g)))
      .filter((g) => !q || `${g.label} ${g.device_name}`.toLowerCase().includes(q))
      .sort(byGuest)
  }, [grants, filter, query])

  useListStepping({
    ids: shown.map((g) => g.id),
    selectedId: id,
    onSelect: (next) => navigate({ page: "guests", id: next }, { replace: true }),
  })

  const relaySupports = !status || status.features.includes(RELAY_FEATURE)

  const menu = (g: GuestGrant): MenuAction[] =>
    isOpenPhase(guestPhase(g, now))
      ? [{ label: "Revoke access…", icon: <BanIcon />, destructive: true, onSelect: () => actions.revoke(g) }]
      : [{ label: "Delete…", icon: <Trash2Icon />, destructive: true, onSelect: () => actions.remove(g) }]

  const subtitle =
    active.length === 0
      ? "No active links"
      : `${active.length} active link${active.length === 1 ? "" : "s"}${connected ? ` · ${connected} connected` : ""}`

  return (
    <div className="flex flex-col">
      <PageHeader
        title="Guests"
        subtitle={<span className="tabular-nums">{subtitle}</span>}
        actions={
          relaySupports && (
            <>
              <Button variant="secondary" onClick={() => setCreating(true)}>
                <PlusIcon />
                Create link
              </Button>
              {active.length > 0 && (
                <DropdownMenu>
                  <DropdownMenuTrigger
                    render={<Button variant="secondary" size="icon" aria-label="More guest link actions" />}
                  >
                    <MoreHorizontalIcon />
                  </DropdownMenuTrigger>
                  <DropdownMenuContent align="end" className="w-56">
                    <DropdownActionItems
                      actions={[
                        {
                          label: "Revoke all…",
                          icon: <BanIcon />,
                          destructive: true,
                          onSelect: () => actions.revokeAll(active.length),
                        },
                      ]}
                    />
                  </DropdownMenuContent>
                </DropdownMenu>
              )}
            </>
          )
        }
      />
      {!relaySupports ? (
        <ListEmpty
          icon={<Link2Icon />}
          title="This relay has no guest links"
          description="Update the relay to share a device for a while from a browser."
        />
      ) : (
        <>
          <ListToolbar className="mb-3">
            <SearchField value={query} onChange={setQuery} placeholder="Search guest links" />
            <FilterChips
              label="Filter guest links"
              value={filter}
              onChange={setFilter}
              options={[
                { value: "active", label: "Active", count: active.length },
                { value: "ended", label: "Ended", count: grants.length - active.length },
              ]}
            />
          </ListToolbar>
          {shown.length === 0 ? (
            query.trim() ? (
              <ListEmpty icon={<Link2Icon />} title="No links match" description={`Nothing ${filter} matches “${query.trim()}”.`} />
            ) : filter === "active" ? (
              <ListEmpty
                icon={<Link2Icon />}
                title="No active guest links"
                description="A guest link lets someone use one device from a browser, for as long as you choose."
                action={
                  <Button onClick={() => setCreating(true)}>
                    <PlusIcon />
                    Create link
                  </Button>
                }
              />
            ) : (
              <ListEmpty icon={<Link2Icon />} title="Nothing ended yet" description="Expired and revoked links show up here." />
            )
          ) : (
            <ItemList label="Guest links" style={rowColumns({ status: "7rem" })}>
              {shown.map((g) => {
                const phase = guestPhase(g, now)
                const look = phaseLook(phase)
                const open = isOpenPhase(phase)
                return (
                  <ItemListEntry key={g.id}>
                    <ItemRow
                      id={g.id}
                      glyph={
                        <RowTile>
                          <Link2Icon />
                        </RowTile>
                      }
                      title={grantTitle(g)}
                      meta={
                        <>
                          <span className="@[34rem]/list:hidden">{look.label}</span>
                          <span className="@[34rem]/list:hidden">
                            <MetaDot />
                          </span>
                          <span className="tabular-nums">{phaseWhen(g, phase, now)}</span>
                          {/* With the status folded into the meta line, the device gives way. */}
                          <span className="hidden @[34rem]/list:inline">
                            <MetaDot />
                          </span>
                          <span className="hidden @[34rem]/list:inline">{g.device_name}</span>
                        </>
                      }
                      status={
                        <StatusDot tone={look.tone} pulse={phase === "connected"} className="text-[12.5px]">
                          {look.label}
                        </StatusDot>
                      }
                      statusCollapses
                      menu={menu(g)}
                      selected={id === g.id}
                      onOpen={() => navigate({ page: "guests", id: g.id })}
                      openLabel={`${grantTitle(g)}, ${g.device_name}, ${look.label}`}
                      muted={!open}
                    />
                  </ItemListEntry>
                )
              })}
            </ItemList>
          )}
        </>
      )}
      <CreateLinkDialog open={creating} onClose={() => setCreating(false)} />
      {actions.dialog}
    </div>
  )
}
