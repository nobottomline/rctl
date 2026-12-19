import { useState } from "react"
import { BanIcon, ChevronRightIcon, Link2Icon, Trash2Icon } from "lucide-react"
import { DetailGroup, DetailRow } from "@/components/app/detail"
import {
  InspectorBody,
  InspectorHeader,
  InspectorMissing,
  type InspectorContentProps,
} from "@/components/app/inspector"
import { RowTile } from "@/components/app/item-row"
import { StatusDot } from "@/components/app/status"
import { useNow } from "@/components/app/time"
import { Button } from "@/components/ui/button"
import { Spinner } from "@/components/ui/spinner"
import { useAdminData } from "@/lib/admin-data"
import { ApiError } from "@/lib/api"
import { reportDisconnect } from "@/lib/disconnect"
import { errorText } from "@/lib/errors"
import { guestAPI, type GuestGrant } from "@/lib/guestAccess"
import type { GuestPermission } from "@/lib/guestPermissions.generated"
import { navigate } from "@/lib/router"
import { toast } from "@/lib/toast"
import { useGuestActions } from "./guest-actions"
import { grantTitle, guestPhase, isOpenPhase, phaseLook, type GuestPhase } from "./guest-state"
import { OPERATIONS_FEATURE, PermissionEditor, PermissionSummary, sameSet } from "./permission-editor"
import { momentText, untilText } from "./when"

/*
 * One guest link: its live state (following the 10 s poll), the device,
 * when it ends, and what the guest may do. While the link works the
 * permissions are edited in place; saving is a compare-and-swap on the
 * link's revision, so a change made elsewhere is never overwritten
 * silently.
 */
export default function GuestInspector({ id, onClose }: InspectorContentProps) {
  const { grants, devices } = useAdminData()
  const now = useNow()
  const actions = useGuestActions({ onDeleted: onClose })
  const g = grants.find((x) => x.id === id)
  if (!g) return <InspectorMissing title="Guest link deleted" description="It is no longer on the relay." />

  const phase = guestPhase(g, now)
  const look = phaseLook(phase)
  const open = isOpenPhase(phase)
  const device = devices.find((d) => d.id === g.device_id)

  return (
    <>
      <InspectorHeader
        leading={
          <RowTile className="size-11 rounded-xl">
            <Link2Icon />
          </RowTile>
        }
        title={grantTitle(g)}
        subtitle={
          <StatusDot tone={look.tone} pulse={phase === "connected"} className="text-[13px]">
            {look.label}
          </StatusDot>
        }
        actions={
          open ? (
            <Button variant="destructive" onClick={() => actions.revoke(g)}>
              <BanIcon />
              Revoke access
            </Button>
          ) : (
            <Button variant="destructive" onClick={() => actions.remove(g)}>
              <Trash2Icon />
              Delete
            </Button>
          )
        }
      />
      <InspectorBody>
        <DetailGroup title="Access">
          <DetailRow label="Status">{statusLine(g, phase)}</DetailRow>
          <DetailRow label="Device">
            <button
              type="button"
              onClick={() => navigate({ page: "devices", id: g.device_id })}
              className="inline-flex max-w-full min-w-0 items-center gap-1 rounded-sm align-bottom outline-none hover:underline focus-visible:ring-3 focus-visible:ring-ring/40"
              aria-label={`${g.device_name}, show device`}
            >
              <span className="truncate">{g.device_name}</span>
              {device && !device.online && <span className="shrink-0 text-muted-foreground">· offline</span>}
              <ChevronRightIcon aria-hidden className="size-3.5 shrink-0 text-muted-foreground" />
            </button>
          </DetailRow>
          {phase === "invited" && (
            <DetailRow label="Link closes">
              <When sec={g.claim_deadline} now={now} />
            </DetailRow>
          )}
          <DetailRow label={open ? "Access ends" : "Access until"}>
            {open ? <When sec={g.expires_at} now={now} /> : momentText(g.expires_at)}
          </DetailRow>
          <DetailRow label="Connection">{g.allow_direct ? "Direct allowed" : "Through TURN only"}</DetailRow>
          <DetailRow label="Created">{momentText(g.created_at)}</DetailRow>
        </DetailGroup>

        {open ? (
          <GrantEditor key={g.id} grant={g} operations={!!device?.features.includes(OPERATIONS_FEATURE)} />
        ) : (
          <section className="mt-6">
            <h3 className="mb-1 flex min-h-7 items-center text-[12px] font-medium text-muted-foreground">Permissions</h3>
            <PermissionSummary value={g.permissions} />
          </section>
        )}
      </InspectorBody>
      {actions.dialog}
    </>
  )
}

function When({ sec, now }: { sec: number; now: number }) {
  return (
    <span className="tabular-nums">
      {untilText(sec, now)}
      <span className="text-muted-foreground"> · {momentText(sec)}</span>
    </span>
  )
}

function statusLine(g: GuestGrant, phase: GuestPhase): string {
  switch (phase) {
    case "connected":
      return `Connected, ${g.connections} browser${g.connections === 1 ? "" : "s"}`
    case "claimed":
      return "Opened, not connected now"
    case "invited":
      return "Not opened yet"
    case "expired":
      return "Expired"
    case "ended":
      return "Ended by the guest"
    case "revoked":
      return "Revoked"
  }
}

/** A draft of the permissions, and the revision it started from. */
type Edit = { perms: GuestPermission[]; base: number; basePerms: GuestPermission[] }

function GrantEditor({ grant, operations }: { grant: GuestGrant; operations: boolean }) {
  const { reload, reloadAudit, handleError } = useAdminData()
  const [edit, setEdit] = useState<Edit | null>(null)
  const [saving, setSaving] = useState(false)
  const [error, setError] = useState("")

  const rev = grant.authorization_revision
  const dirty = !!edit && !sameSet(edit.perms, edit.basePerms)
  // Saved here, but the list has not caught up with it yet.
  const behind = !!edit && rev < edit.base
  const draft = edit && (dirty || behind) ? edit.perms : grant.permissions
  // Changed elsewhere while this draft was open.
  const drift = dirty && rev > edit.base

  function change(next: GuestPermission[]) {
    setError("")
    setEdit((e) => {
      if (e && !sameSet(e.perms, e.basePerms)) return { ...e, perms: next }
      return { perms: next, base: Math.max(rev, e?.base ?? 0), basePerms: draft }
    })
  }

  async function save() {
    if (!edit || !dirty || drift || !edit.perms.length) return
    setSaving(true)
    setError("")
    try {
      const result = await guestAPI.permissions(grant.id, edit.perms, edit.base)
      if (result.changed) reportDisconnect(result, "Permissions saved")
      else toast("Nothing changed")
      setEdit({ perms: edit.perms, base: result.authorization_revision, basePerms: edit.perms })
      void reload({ silent: true })
      reloadAudit()
    } catch (err) {
      if (err instanceof ApiError && err.status === 401) handleError(err)
      else setError(errorText(err, "Could not save the permissions."))
      // Shows what the relay has now: a newer revision, or a link that ended.
      void reload({ silent: true })
    } finally {
      setSaving(false)
    }
  }

  return (
    <section className="mt-6">
      {drift && (
        <div role="status" className="mb-3 rounded-xl bg-warning/10 px-3.5 py-3 text-[13px] leading-relaxed">
          <p>These permissions were changed somewhere else while you were editing.</p>
          <div className="mt-2.5 flex flex-wrap gap-2">
            <Button
              size="sm"
              variant="outline"
              onClick={() => {
                setEdit(null)
                setError("")
              }}
            >
              Use theirs
            </Button>
            <Button
              size="sm"
              variant="outline"
              onClick={() => {
                setEdit((e) => e && { ...e, base: rev, basePerms: grant.permissions })
                setError("")
              }}
            >
              Keep mine
            </Button>
          </div>
        </div>
      )}
      <PermissionEditor value={draft} onChange={change} operations={operations} disabled={saving} />
      {error && (
        <p role="alert" className="mt-3 text-[13px] text-destructive">
          {error}
        </p>
      )}
      <div className="mt-4 flex flex-wrap items-center justify-between gap-x-4 gap-y-3 border-t border-foreground/8 pt-4">
        <p className="min-w-0 flex-1 basis-56 text-[12.5px] leading-relaxed text-muted-foreground">
          Saving ends any open guest connection. The guest reconnects with the new permissions.
        </p>
        <div className="flex gap-2">
          <Button variant="ghost" size="sm" disabled={!dirty || saving} onClick={() => setEdit(null)}>
            Reset
          </Button>
          <Button size="sm" disabled={!dirty || saving || drift || !draft.length} onClick={() => void save()}>
            {saving && <Spinner />}
            Save
          </Button>
        </div>
      </div>
    </section>
  )
}
