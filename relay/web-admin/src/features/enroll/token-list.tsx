import { useState } from "react"
import { TicketIcon, Trash2Icon, BanIcon } from "lucide-react"
import { ConfirmDialog } from "@/components/app/confirm-dialog"
import { FilterChips, ListFootnote, RowTile } from "@/components/app/list"
import { StatusDot, type Tone } from "@/components/app/status"
import { useNow } from "@/components/app/time"
import { Button } from "@/components/ui/button"
import { useAdminData } from "@/lib/admin-data"
import { api } from "@/lib/api"
import { fmtDurationLong } from "@/lib/format"
import { toast } from "@/lib/toast"
import type { EnrollmentStatus, EnrollmentSummary } from "@/types"
import { agoText, dateText, momentText, NEVER, untilText } from "@/features/guests/when"

/*
 * Enrollment tokens: the active ones that could still enroll a device,
 * and the history (used, expired, revoked). Revoking stops a token at
 * once; deleting only tidies the history. Activity keeps both.
 */

type View = "active" | "history"
type Asking = { kind: "revoke" | "delete"; token: EnrollmentSummary } | { kind: "clear"; count: number }

const LOOK: Record<EnrollmentStatus, { label: string; tone: Tone }> = {
  active: { label: "Active", tone: "positive" },
  used: { label: "Used", tone: "muted" },
  expired: { label: "Expired", tone: "muted" },
  revoked: { label: "Revoked", tone: "muted" },
}

function whenText(e: EnrollmentSummary, now: number): string {
  if (e.status === "active") return e.expires_at >= NEVER ? "never expires" : `expires ${untilText(e.expires_at, now)}`
  if (e.status === "used") return `used ${agoText(e.used_at ?? e.created_at, now)}`
  if (e.status === "revoked") return `revoked ${agoText(e.revoked_at ?? e.created_at, now)}`
  return `expired ${dateText(e.expires_at)}`
}

export function TokenList() {
  const { enrollments, status, reload, reloadAudit, handleError } = useAdminData()
  const now = useNow()
  const active = enrollments.filter((e) => e.status === "active")
  const history = enrollments.filter((e) => e.status !== "active")
  const [view, setView] = useState<View>(() => (active.length || !history.length ? "active" : "history"))
  const [asking, setAsking] = useState<Asking | null>(null)
  const [pending, setPending] = useState(false)
  const shown = view === "active" ? active : history
  const retention = status?.history_retention_seconds ?? 0

  async function confirm() {
    if (!asking) return
    setPending(true)
    try {
      if (asking.kind === "revoke") {
        await api.revokeEnrollment(asking.token.id)
        toast.success("Token revoked")
      } else if (asking.kind === "delete") {
        await api.deleteEnrollment(asking.token.id)
        toast.success("Token deleted")
      } else {
        const r = await api.clearEnrollmentHistory()
        toast.success(`${r.deleted} token${r.deleted === 1 ? "" : "s"} cleared`)
      }
      setAsking(null)
      await reload({ silent: true })
      reloadAudit()
    } catch (err) {
      handleError(err)
      void reload({ silent: true })
    } finally {
      setPending(false)
    }
  }

  const name = (e: EnrollmentSummary) => e.label || "Unnamed token"

  return (
    <div>
      <div className="flex flex-wrap items-center justify-between gap-2">
        <FilterChips
          label="Show tokens"
          value={view}
          onChange={setView}
          className="ml-0!"
          options={[
            { value: "active", label: "Active", count: active.length },
            { value: "history", label: "History", count: history.length },
          ]}
        />
        {view === "history" && history.length > 0 && (
          <Button
            variant="ghost"
            size="sm"
            className="text-destructive hover:bg-destructive/10"
            onClick={() => setAsking({ kind: "clear", count: history.length })}
          >
            Clear history
          </Button>
        )}
      </div>

      {shown.length === 0 ? (
        <p className="mt-3 rounded-xl bg-wash px-4 py-6 text-center text-[13px] text-muted-foreground">
          {view === "active" ? "No token can enroll a device right now." : "No used, expired or revoked tokens."}
        </p>
      ) : (
        <ul aria-label={view === "active" ? "Active tokens" : "Token history"} className="mt-3 divide-y border-y">
          {shown.map((e) => {
            const look = LOOK[e.status]
            const exact = e.status === "active" && e.expires_at < NEVER ? `Expires ${momentText(e.expires_at)}` : undefined
            return (
              <li key={e.id} className="grid min-h-14 grid-cols-[auto_minmax(0,1fr)_auto] items-center gap-3 py-2">
                <RowTile className={e.status === "active" ? undefined : "opacity-55"}>
                  <TicketIcon />
                </RowTile>
                <div className="min-w-0">
                  <p className={`truncate text-[14px] font-medium ${e.status === "active" ? "" : "text-muted-foreground"}`}>
                    {name(e)}
                  </p>
                  <p className="mt-0.5 flex min-w-0 items-center gap-1.5 text-[12px] text-muted-foreground" title={exact}>
                    <StatusDot tone={look.tone} className="text-[12px]">
                      {look.label}
                    </StatusDot>
                    <span aria-hidden>·</span>
                    <span className="truncate tabular-nums">{whenText(e, now)}</span>
                  </p>
                </div>
                {e.status === "active" ? (
                  <Button
                    variant="ghost"
                    size="sm"
                    aria-label={`Revoke ${name(e)}`}
                    onClick={() => setAsking({ kind: "revoke", token: e })}
                  >
                    Revoke
                  </Button>
                ) : (
                  <Button
                    variant="ghost"
                    size="icon-sm"
                    aria-label={`Delete ${name(e)} from history`}
                    title="Delete from history"
                    className="text-muted-foreground"
                    onClick={() => setAsking({ kind: "delete", token: e })}
                  >
                    <Trash2Icon />
                  </Button>
                )}
              </li>
            )
          })}
        </ul>
      )}

      {view === "history" && history.length > 0 && (
        <ListFootnote>
          These can’t enroll a device.
          {retention > 0 ? ` The relay clears them after ${fmtDurationLong(retention)}.` : ""} Activity keeps its record either way.
        </ListFootnote>
      )}

      <ConfirmDialog
        open={!!asking}
        onOpenChange={(o) => !o && setAsking(null)}
        pending={pending}
        destructive
        icon={asking?.kind === "revoke" ? <BanIcon /> : <Trash2Icon />}
        title={
          asking?.kind === "revoke"
            ? `Revoke “${name(asking.token)}”?`
            : asking?.kind === "delete"
              ? `Delete “${name(asking.token)}”?`
              : "Clear token history?"
        }
        description={
          asking?.kind === "revoke"
            ? "No device can enroll with it any more, including from a package already downloaded."
            : asking?.kind === "delete"
              ? "It leaves the history. Activity keeps its record."
              : asking?.kind === "clear"
                ? `${asking.count} used, expired or revoked token${asking.count === 1 ? "" : "s"} leave this list. Active tokens stay.`
                : undefined
        }
        confirmLabel={asking?.kind === "revoke" ? "Revoke token" : asking?.kind === "delete" ? "Delete" : "Clear history"}
        onConfirm={confirm}
      />
    </div>
  )
}
