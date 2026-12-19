import { useEffect, useRef, useState } from "react"
import { RotateCwIcon, ShieldAlertIcon } from "lucide-react"
import { ConfirmDialog } from "@/components/app/confirm-dialog"
import { Button } from "@/components/ui/button"
import { Spinner } from "@/components/ui/spinner"
import { ScopePicker } from "@/features/controllers/scope-picker"
import { useAdminData } from "@/lib/admin-data"
import { api, ApiError } from "@/lib/api"
import { reportDisconnect } from "@/lib/disconnect"
import { errorText } from "@/lib/errors"
import { holdsRelayAdmin, RELAY_ADMIN_SCOPE, relayAdminOffered, sameScopes, scopeElevated, scopeLabel } from "@/lib/scopes"
import { toast } from "@/lib/toast"
import { cn } from "@/lib/utils"
import type { Controller, ControllerScope } from "@/types"

/*
 * A controller's permissions, edited in place in its inspector.
 *
 * Every save names the authorization revision the edit started from; the
 * relay refuses it (409) when the permissions changed meanwhile, from
 * another browser (or, on a relay that supports it, a phone with relay
 * administration). Changes seen
 * before saving are caught too: when the poll brings a newer revision, an
 * untouched editor follows it, and an edited one says so and offers
 * Reload permissions instead of overwriting what someone else saved.
 */

type Base = { scopes: ControllerScope[]; revision: number }

export function PermissionEditor({ controller }: { controller: Controller }) {
  if (controller.status !== "active") return <HeldScopes controller={controller} note="It had these before it was revoked." />
  if (!controller.authorization_revision)
    return <HeldScopes controller={controller} note="This relay cannot change permissions. Update the relay first." />
  return <Editor key={controller.id} controller={controller} />
}

function Editor({ controller }: { controller: Controller }) {
  const { status, loadedAt, reload, reloadAudit, handleError } = useAdminData()
  const live: Base = { scopes: controller.scopes, revision: controller.authorization_revision ?? 0 }
  const [base, setBase] = useState<Base>(live)
  const [draft, setDraft] = useState<ControllerScope[]>(controller.scopes)
  const [saving, setSaving] = useState(false)
  // The relay refused a save as stale; set until the newer state is loaded.
  const [conflict, setConflict] = useState(false)
  // When the relay refused it. Any live load after that (the reload below,
  // or a poll) is the relay's current word, even when it brings no newer
  // revision, so Reload permissions is offered then instead of spinning.
  const [conflictAt, setConflictAt] = useState(0)
  const [error, setError] = useState("")
  const [confirmAdmin, setConfirmAdmin] = useState(false)

  const dirty = !sameScopes(draft, base.scopes)
  // Revisions only grow, so an older poll answer never counts as a change.
  const newer = live.revision > base.revision
  if (newer && !dirty && !saving) {
    // Nothing edited here: just follow the relay.
    setBase(live)
    setDraft(live.scopes)
    setConflict(false)
    setError("")
  }
  const stale = conflict || (newer && dirty)
  const canReload = newer || (conflict && loadedAt !== null && loadedAt > conflictAt)
  const grantsAdmin = holdsRelayAdmin(draft) && !holdsRelayAdmin(base.scopes)

  // A notice that appears while the person edits higher up is brought into view.
  const notice = useRef<HTMLDivElement>(null)
  const noticeShown = stale || !!error
  useEffect(() => {
    if (!noticeShown) return
    const still = matchMedia("(prefers-reduced-motion: reduce)").matches
    notice.current?.scrollIntoView({ block: "nearest", behavior: still ? "auto" : "smooth" })
  }, [noticeShown])

  function reloadPermissions() {
    setBase(live)
    setDraft(live.scopes)
    setConflict(false)
    setError("")
  }

  async function save() {
    setConfirmAdmin(false)
    if (saving || stale || !dirty || !draft.length) return
    setSaving(true)
    setError("")
    try {
      const res = await api.updateControllerPermissions(controller.id, draft, base.revision)
      const next = { scopes: res.scopes ?? draft, revision: res.authorization_revision ?? base.revision + 1 }
      setBase(next)
      setDraft(next.scopes)
      if (res.changed === false) toast.success("Nothing changed")
      else reportDisconnect(res, "Permissions saved")
    } catch (err) {
      if (err instanceof ApiError && err.status === 401) handleError(err)
      else if (err instanceof ApiError && err.code === "controller_permissions_changed") {
        setConflict(true)
        setConflictAt(Date.now())
        setError("Someone changed these permissions meanwhile. Reload them, then make your change again.")
      } else if (err instanceof ApiError && err.code === "controller_revoked") {
        setError("This controller was revoked meanwhile.")
      } else {
        // A refusal in words when the relay named it; otherwise the outcome
        // is unknown, and the reload below shows what the relay has.
        const unknown = !(err instanceof ApiError) || err.status >= 500
        setError(unknown ? "Could not confirm the save. Check the permissions, then try again." : errorText(err))
      }
    } finally {
      setSaving(false)
      void reload({ silent: true })
      reloadAudit()
    }
  }

  return (
    <section aria-labelledby={`perm-${controller.id}`}>
      <SectionTitle id={`perm-${controller.id}`}>Permissions</SectionTitle>
      <form
        onSubmit={(e) => {
          e.preventDefault()
          if (grantsAdmin) setConfirmAdmin(true)
          else void save()
        }}
      >
        <ScopePicker
          value={draft}
          onChange={(next) => {
            setDraft(next)
            if (!conflict) setError("")
          }}
          offerRelayAdmin={relayAdminOffered(status, base.scopes)}
          disabled={saving || stale}
        />
        {noticeShown && (
          <div
            ref={notice}
            role="alert"
            className={cn(
              "mt-4 flex flex-col gap-2.5 rounded-xl px-3.5 py-3 text-[13px] leading-snug",
              stale ? "bg-warning/10" : "bg-destructive/8 text-destructive"
            )}
          >
            <p>{error || "These permissions changed elsewhere since you started editing. Reload them to see the current ones; your edits are not saved."}</p>
            {stale && (
              <Button
                type="button"
                variant="secondary"
                size="sm"
                className="self-start"
                disabled={!canReload}
                onClick={reloadPermissions}
              >
                {canReload ? <RotateCwIcon /> : <Spinner />}
                Reload permissions
              </Button>
            )}
          </div>
        )}
        {!draft.length && (
          <p role="alert" className="mt-3 text-[12.5px] text-destructive">
            Choose at least one permission. To take all access away, revoke the controller.
          </p>
        )}
        <div className="mt-4 flex flex-wrap items-center justify-end gap-x-3 gap-y-2 border-t border-foreground/8 pt-3">
          <span className={cn("mr-auto text-[12.5px] text-muted-foreground", !dirty && "invisible")}>
            Saving ends its open sessions.
          </span>
          <Button
            type="button"
            variant="ghost"
            size="sm"
            disabled={!dirty || saving || stale}
            onClick={() => {
              setDraft(base.scopes)
              setError("")
            }}
          >
            Reset
          </Button>
          <Button type="submit" size="sm" disabled={!dirty || saving || stale || !draft.length}>
            {saving && <Spinner />}
            {saving ? "Saving…" : "Save permissions"}
          </Button>
        </div>
      </form>
      <ConfirmDialog
        open={confirmAdmin}
        onOpenChange={setConfirmAdmin}
        pending={saving}
        title={`Let ${controller.name} administer the relay?`}
        description={RELAY_ADMIN_SCOPE.warning}
        icon={<ShieldAlertIcon />}
        confirmLabel="Save permissions"
        onConfirm={save}
      />
    </section>
  )
}

function SectionTitle({ id, children }: { id: string; children: string }) {
  return (
    <h3 id={id} className="mb-2 flex min-h-7 items-center text-[12px] font-medium text-muted-foreground">
      {children}
    </h3>
  )
}

/** Permissions shown, not edited: a revoked controller, or an older relay. */
function HeldScopes({ controller, note }: { controller: Controller; note: string }) {
  return (
    <section aria-labelledby={`perm-${controller.id}`}>
      <SectionTitle id={`perm-${controller.id}`}>Permissions</SectionTitle>
      {controller.scopes.length ? (
        <ul className="flex flex-wrap gap-1.5">
          {controller.scopes.map((s) => (
            <li
              key={s}
              className={cn(
                "rounded-full px-2.5 py-1 text-[12.5px]",
                scopeElevated(s) ? "bg-warning/10 text-foreground" : "bg-wash text-muted-foreground"
              )}
            >
              {scopeLabel(s)}
            </li>
          ))}
        </ul>
      ) : (
        <p className="text-[13px] text-muted-foreground">None.</p>
      )}
      <p className="mt-2.5 text-[12.5px] text-muted-foreground">{note}</p>
    </section>
  )
}
