import { useEffect, useState, useSyncExternalStore } from "react"
import { BanIcon, PencilIcon, Trash2Icon } from "lucide-react"
import type { MenuAction } from "@/components/app/action-menu"
import { ConfirmDialog } from "@/components/app/confirm-dialog"
import { ResponsiveDialog } from "@/components/app/responsive-dialog"
import { Button } from "@/components/ui/button"
import { DialogFooter } from "@/components/ui/dialog"
import { Input } from "@/components/ui/input"
import { Label } from "@/components/ui/label"
import { Spinner } from "@/components/ui/spinner"
import { PairDialog } from "@/features/controllers/pair-dialog"
import { useAdminData } from "@/lib/admin-data"
import { api, ApiError } from "@/lib/api"
import { reportDisconnect } from "@/lib/disconnect"
import { fmtDurationLong } from "@/lib/format"
import { closeRecord, currentRouteNow } from "@/lib/router"
import { toast } from "@/lib/toast"
import type { Controller } from "@/types"

/*
 * What can be done to a controller, from its row's menus or its inspector:
 * pair a new one, rename, revoke, delete from history, clear the revoked
 * ones. One question is open at a time; the page renders the dialogs once
 * (<ControllerDialogs />), and the inspector, which the shell draws apart
 * from the page, asks through the same store.
 */

export type Ask =
  | { kind: "pair" }
  | { kind: "rename" | "revoke" | "delete"; controller: Controller }
  | { kind: "clear" }

let asked: Ask | null = null
const listeners = new Set<() => void>()

function set(next: Ask | null) {
  asked = next
  for (const l of listeners) l()
}

/** Opens one of the controller dialogs. */
export function askController(next: Ask) {
  set(next)
}

function useAsked(): Ask | null {
  return useSyncExternalStore(
    (l) => {
      listeners.add(l)
      return () => listeners.delete(l)
    },
    () => asked
  )
}

/** A controller's actions, as one list for its row's menus and its inspector. */
export function controllerMenu(c: Controller, { rename = true }: { rename?: boolean } = {}): MenuAction[] {
  if (c.status !== "active")
    return [
      {
        label: "Delete from history…",
        icon: <Trash2Icon />,
        destructive: true,
        onSelect: () => askController({ kind: "delete", controller: c }),
      },
    ]
  return [
    ...(rename
      ? ([
          { label: "Rename…", icon: <PencilIcon />, onSelect: () => askController({ kind: "rename", controller: c }) },
          "separator",
        ] satisfies MenuAction[])
      : []),
    {
      label: "Revoke access…",
      icon: <BanIcon />,
      destructive: true,
      onSelect: () => askController({ kind: "revoke", controller: c }),
    },
  ]
}

/** The controller dialogs. Rendered once, by the Controllers page. */
export function ControllerDialogs() {
  const ask = useAsked()
  // A question belongs to this visit of the page: leaving it (Back, another
  // tab, a sign-out) drops it, so it does not reopen on the way back.
  useEffect(() => () => set(null), [])
  const { controllers, status, reload, reloadAudit, handleError } = useAdminData()
  const [pending, setPending] = useState(false)
  const close = () => !pending && set(null)
  const revokedCount = controllers.filter((c) => c.status !== "active").length
  const retention = status?.history_retention_seconds ?? 0

  // `work` returns its success message, or nothing when it reported the
  // outcome itself.
  async function run(work: () => Promise<string | void>) {
    setPending(true)
    try {
      const message = await work()
      if (message) toast.success(message)
      set(null)
      void reload({ silent: true })
      reloadAudit()
    } catch (err) {
      handleError(err)
    } finally {
      setPending(false)
    }
  }

  // The controller asked about, kept while its dialog fades out.
  const asking = ask && "controller" in ask ? ask.controller : null
  const [target, setTarget] = useState<Controller | null>(asking)
  if (asking && asking !== target) setTarget(asking)

  return (
    <>
      <PairDialog open={ask?.kind === "pair"} onClose={() => set(null)} />
      <RenameDialog
        controller={ask?.kind === "rename" ? ask.controller : null}
        pending={pending}
        onClose={close}
        onSave={(c, name) =>
          run(async () => {
            await api.renameController(c.id, name)
            return "Renamed"
          })
        }
      />
      <ConfirmDialog
        open={ask?.kind === "revoke"}
        onOpenChange={(open) => !open && close()}
        pending={pending}
        destructive
        icon={<BanIcon />}
        title={target ? `Revoke ${target.name}?` : "Revoke access?"}
        description="Its sessions end now and it can no longer connect. It stays under Revoked until you delete it; pairing it again needs a new code."
        confirmLabel="Revoke access"
        onConfirm={async () => {
          if (!target) return
          await run(async () => {
            reportDisconnect(await api.revokeController(target.id), "Access revoked")
          })
        }}
      />
      <ConfirmDialog
        open={ask?.kind === "delete"}
        onOpenChange={(open) => !open && close()}
        pending={pending}
        destructive
        icon={<Trash2Icon />}
        title={target ? `Delete ${target.name} from history?` : "Delete from history?"}
        description="Its record and reported profile are removed. Activity it took part in keeps its name."
        confirmLabel="Delete"
        onConfirm={async () => {
          if (!target) return
          await run(async () => {
            try {
              await api.deleteController(target.id)
            } catch (err) {
              // Revoked elsewhere meanwhile is fine; still active is not.
              if (!(err instanceof ApiError && err.status === 404)) throw err
            }
            if (currentRouteNow().id === target.id) closeRecord()
            return "Deleted from history"
          })
        }}
      />
      <ConfirmDialog
        open={ask?.kind === "clear"}
        onOpenChange={(open) => !open && close()}
        pending={pending}
        destructive
        icon={<Trash2Icon />}
        title="Clear revoked controllers?"
        description={`${revokedCount} revoked controller${revokedCount === 1 ? " is" : "s are"} removed from this list${retention > 0 ? ` (they would go by themselves after ${fmtDurationLong(retention)})` : ""}. Active controllers and activity are not touched.`}
        confirmLabel="Clear history"
        onConfirm={() =>
          run(async () => {
            const open = controllers.find((c) => c.id === currentRouteNow().id)
            const result = await api.clearControllerHistory()
            if (open && open.status !== "active") closeRecord()
            return `Removed ${result.deleted} revoked controller${result.deleted === 1 ? "" : "s"}`
          })
        }
      />
    </>
  )
}

function RenameDialog({
  controller,
  pending,
  onClose,
  onSave,
}: {
  controller: Controller | null
  pending: boolean
  onClose: () => void
  onSave: (c: Controller, name: string) => void
}) {
  // The last controller asked about stays while the dialog fades out; each
  // opening starts the form afresh from its current name.
  const open = !!controller
  const [state, setState] = useState({ open, seq: 0, shown: controller })
  if (state.open !== open)
    setState({ open, seq: open ? state.seq + 1 : state.seq, shown: controller ?? state.shown })
  return (
    <ResponsiveDialog
      open={open}
      onOpenChange={(next) => !next && onClose()}
      title="Rename controller"
      description="The name shows here and in activity. The phone keeps its own name."
    >
      {state.shown && (
        <RenameForm key={state.seq} controller={state.shown} pending={pending} onClose={onClose} onSave={onSave} />
      )}
    </ResponsiveDialog>
  )
}

function RenameForm({
  controller,
  pending,
  onClose,
  onSave,
}: {
  controller: Controller
  pending: boolean
  onClose: () => void
  onSave: (c: Controller, name: string) => void
}) {
  const [name, setName] = useState(controller.name)
  const trimmed = name.trim()
  const unchanged = trimmed === controller.name
  return (
    <form
      onSubmit={(e) => {
        e.preventDefault()
        if (trimmed && !unchanged) onSave(controller, trimmed)
      }}
      className="flex flex-col gap-4"
    >
      <div className="flex flex-col gap-1.5">
        <Label htmlFor="controller-rename">Name</Label>
        <Input
          id="controller-rename"
          value={name}
          maxLength={80}
          autoFocus
          autoComplete="off"
          onFocus={(e) => e.currentTarget.select()}
          onChange={(e) => setName(e.target.value)}
        />
      </div>
      <DialogFooter>
        <Button type="button" variant="secondary" disabled={pending} onClick={onClose}>
          Cancel
        </Button>
        <Button type="submit" disabled={pending || !trimmed || unchanged}>
          {pending && <Spinner />}
          Rename
        </Button>
      </DialogFooter>
    </form>
  )
}
