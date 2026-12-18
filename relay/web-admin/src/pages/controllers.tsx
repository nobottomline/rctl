import { useMemo, useState } from "react"
import { BanIcon, SmartphoneIcon, Trash2Icon } from "lucide-react"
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
import { Presence, StatusDot } from "@/components/app/status"
import { useListStepping } from "@/hooks/use-list-stepping"
import { useAdminData } from "@/lib/admin-data"
import { api } from "@/lib/api"
import { navigate, useRoute } from "@/lib/router"
import { byController } from "@/lib/sort"
import { toast } from "@/lib/toast"
import type { Controller } from "@/types"

/*
 * Paired controller apps. Interim version on the shared list and inspector
 * frame; the Controllers owner adds pairing (+ Pair), the inline
 * permission editor and the rest (see README, ownership).
 */

type Filter = "active" | "revoked"

export function ControllersPage() {
  const { controllers, reload, reloadAudit, handleError } = useAdminData()
  const { id } = useRoute()
  const [query, setQuery] = useState("")
  const [filter, setFilter] = useState<Filter>("active")
  const [asking, setAsking] = useState<{ kind: "revoke" | "delete"; controller: Controller } | null>(null)
  const [pending, setPending] = useState(false)

  const active = controllers.filter((c) => c.status === "active")
  const online = active.filter((c) => c.presence === "online").length
  const shown = useMemo(() => {
    const q = query.trim().toLowerCase()
    return controllers
      .filter((c) => (filter === "active" ? c.status === "active" : c.status !== "active"))
      .filter((c) => !q || `${c.name} ${c.client?.model_name ?? ""}`.toLowerCase().includes(q))
      .sort(byController)
  }, [controllers, filter, query])

  useListStepping({
    ids: shown.map((c) => c.id),
    selectedId: id,
    onSelect: (next) => navigate({ page: "controllers", id: next }, { replace: true }),
  })

  const menu = (c: Controller): MenuAction[] =>
    c.status === "active"
      ? [{ label: "Revoke access…", icon: <BanIcon />, destructive: true, onSelect: () => setAsking({ kind: "revoke", controller: c }) }]
      : [{ label: "Delete from history…", icon: <Trash2Icon />, destructive: true, onSelect: () => setAsking({ kind: "delete", controller: c }) }]

  async function confirm() {
    if (!asking) return
    setPending(true)
    try {
      if (asking.kind === "revoke") await api.revokeController(asking.controller.id)
      else await api.deleteController(asking.controller.id)
      toast.success(asking.kind === "revoke" ? `${asking.controller.name} can no longer connect` : "Deleted from history")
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
      <PageHeader title="Controllers" subtitle={`${online} of ${active.length} online`} />
      <ListToolbar className="mb-3">
        <SearchField value={query} onChange={setQuery} placeholder="Search controllers" />
        <FilterChips
          label="Filter controllers"
          value={filter}
          onChange={setFilter}
          options={[
            { value: "active", label: "Active", count: active.length },
            { value: "revoked", label: "Revoked", count: controllers.length - active.length },
          ]}
        />
      </ListToolbar>
      {shown.length === 0 ? (
        <ListEmpty
          icon={<SmartphoneIcon />}
          title={filter === "active" ? "No controllers paired" : "No revoked controllers"}
          description={filter === "active" ? "Pair the rctl app on a phone to control devices from it." : undefined}
        />
      ) : (
        <ItemList label="Controllers" style={rowColumns({ status: "5.5rem" })}>
          {shown.map((c) => (
            <ItemListEntry key={c.id}>
              <ItemRow
                id={c.id}
                glyph={
                  <RowTile>
                    <SmartphoneIcon />
                  </RowTile>
                }
                title={c.name}
                meta={
                  <>
                    <span>{c.client?.model_name || c.platform.toUpperCase()}</span>
                    <MetaDot />
                    <span>
                      {c.scopes.length} permission{c.scopes.length === 1 ? "" : "s"}
                    </span>
                  </>
                }
                status={
                  c.status === "active" ? (
                    <Presence online={c.presence === "online"} className="text-[12.5px]" />
                  ) : (
                    <StatusDot tone="muted" className="text-[12.5px]">Revoked</StatusDot>
                  )
                }
                menu={menu(c)}
                selected={id === c.id}
                onOpen={() => navigate({ page: "controllers", id: c.id })}
                openLabel={`${c.name}, details`}
                muted={c.status !== "active"}
              />
            </ItemListEntry>
          ))}
        </ItemList>
      )}
      <ConfirmDialog
        open={!!asking}
        onOpenChange={(open) => !open && setAsking(null)}
        pending={pending}
        destructive
        icon={asking?.kind === "revoke" ? <BanIcon /> : <Trash2Icon />}
        title={asking?.kind === "revoke" ? `Revoke ${asking.controller.name}?` : "Delete from history?"}
        description={
          asking?.kind === "revoke"
            ? "Its sessions end now and it can no longer connect. Pairing it again needs a new code."
            : "Its record and identity are removed. Activity it took part in keeps its name."
        }
        confirmLabel={asking?.kind === "revoke" ? "Revoke access" : "Delete"}
        onConfirm={confirm}
      />
    </div>
  )
}
