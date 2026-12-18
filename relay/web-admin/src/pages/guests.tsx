import { useMemo, useState } from "react"
import { BanIcon, Link2Icon, Trash2Icon } from "lucide-react"
import type { MenuAction } from "@/components/app/action-menu"
import { ConfirmDialog } from "@/components/app/confirm-dialog"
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
import { useListStepping } from "@/hooks/use-list-stepping"
import { useAdminData } from "@/lib/admin-data"
import { fmtUntil } from "@/lib/format"
import { guestState, isOpenGrant } from "@/features/guests/guest-state"
import { guestAPI, type GuestGrant } from "@/lib/guestAccess"
import { navigate, useRoute } from "@/lib/router"
import { byGuest } from "@/lib/sort"
import { toast } from "@/lib/toast"

/*
 * Guest links. Interim version on the shared list and inspector frame; the
 * Guests owner adds link creation (+ Create link, secret shown once) and
 * the grant editor (see README, ownership).
 */

type Filter = "open" | "ended"

export function GuestsPage() {
  const { grants, reload, reloadAudit, handleError } = useAdminData()
  const { id } = useRoute()
  const [query, setQuery] = useState("")
  const [filter, setFilter] = useState<Filter>("open")
  const [asking, setAsking] = useState<{ kind: "revoke" | "delete"; grant: GuestGrant } | null>(null)
  const [pending, setPending] = useState(false)

  const open = grants.filter(isOpenGrant)
  const shown = useMemo(() => {
    const q = query.trim().toLowerCase()
    return grants
      .filter((g) => (filter === "open" ? isOpenGrant(g) : !isOpenGrant(g)))
      .filter((g) => !q || `${g.label} ${g.device_name}`.toLowerCase().includes(q))
      .sort(byGuest)
  }, [grants, filter, query])

  useListStepping({
    ids: shown.map((g) => g.id),
    selectedId: id,
    onSelect: (next) => navigate({ page: "guests", id: next }, { replace: true }),
  })

  const menu = (g: GuestGrant): MenuAction[] =>
    isOpenGrant(g)
      ? [{ label: "Revoke access…", icon: <BanIcon />, destructive: true, onSelect: () => setAsking({ kind: "revoke", grant: g }) }]
      : [{ label: "Delete…", icon: <Trash2Icon />, destructive: true, onSelect: () => setAsking({ kind: "delete", grant: g }) }]

  async function confirm() {
    if (!asking) return
    setPending(true)
    try {
      if (asking.kind === "revoke") {
        const result = await guestAPI.revoke(asking.grant.id)
        // Honest about what the relay could confirm.
        if (result.disconnect_confirmed) toast.success("Guest access revoked")
        else toast.warning("Access blocked. The device has not confirmed the disconnect; its lease runs out within 20 seconds.")
      } else {
        await guestAPI.remove(asking.grant.id)
        toast.success("Guest link deleted")
      }
      setAsking(null)
      await reload({ silent: true })
      reloadAudit()
    } catch (err) {
      handleError(err)
    } finally {
      setPending(false)
    }
  }

  return (
    <div className="flex flex-col">
      <PageHeader title="Guests" subtitle={`${open.length} link${open.length === 1 ? "" : "s"} open`} />
      <ListToolbar className="mb-3">
        <SearchField value={query} onChange={setQuery} placeholder="Search guest links" />
        <FilterChips
          label="Filter guest links"
          value={filter}
          onChange={setFilter}
          options={[
            { value: "open", label: "Open", count: open.length },
            { value: "ended", label: "Ended", count: grants.length - open.length },
          ]}
        />
      </ListToolbar>
      {shown.length === 0 ? (
        <ListEmpty
          icon={<Link2Icon />}
          title={filter === "open" ? "No open guest links" : "No ended guest links"}
          description={filter === "open" ? "A guest link lets someone use one device in a browser, for a limited time." : undefined}
        />
      ) : (
        <ItemList label="Guest links" style={rowColumns({ status: "6.5rem" })}>
          {shown.map((g) => {
            const state = guestState(g)
            return (
              <ItemListEntry key={g.id}>
                <ItemRow
                  id={g.id}
                  glyph={
                    <RowTile>
                      <Link2Icon />
                    </RowTile>
                  }
                  title={g.label || `Guest on ${g.device_name}`}
                  meta={
                    <>
                      <span>{g.device_name}</span>
                      <MetaDot />
                      <span>{isOpenGrant(g) ? `ends ${fmtUntil(g.expires_at)}` : "finished"}</span>
                    </>
                  }
                  status={
                    <StatusDot tone={state.tone} pulse={state.label === "Connected"} className="text-[12.5px]">
                      {state.label}
                    </StatusDot>
                  }
                  menu={menu(g)}
                  selected={id === g.id}
                  onOpen={() => navigate({ page: "guests", id: g.id })}
                  openLabel={`${g.label || g.device_name}, details`}
                  muted={!isOpenGrant(g)}
                />
              </ItemListEntry>
            )
          })}
        </ItemList>
      )}
      <ConfirmDialog
        open={!!asking}
        onOpenChange={(o) => !o && setAsking(null)}
        pending={pending}
        destructive
        icon={asking?.kind === "revoke" ? <BanIcon /> : <Trash2Icon />}
        title={asking?.kind === "revoke" ? "Revoke this guest link?" : "Delete this guest link?"}
        description={
          asking?.kind === "revoke"
            ? "The link stops working and any open guest session closes."
            : "It is removed from the list. Activity keeps its record."
        }
        confirmLabel={asking?.kind === "revoke" ? "Revoke access" : "Delete"}
        onConfirm={confirm}
      />
    </div>
  )
}
