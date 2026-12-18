import { useState } from "react"
import { GlobeIcon, LogOutIcon } from "lucide-react"
import { ConfirmDialog } from "@/components/app/confirm-dialog"
import { ItemList, ItemListEntry, ItemRow, MetaDot, rowColumns } from "@/components/app/item-row"
import { StatusPill } from "@/components/app/status"
import { Ago } from "@/components/app/time"
import { Button } from "@/components/ui/button"
import { useAdminData } from "@/lib/admin-data"
import { describeClient, fmtUntil } from "@/lib/format"
import type { Session } from "@/types"

/** Browsers signed in to this console, each of which can be signed out. */
export function SessionsSection() {
  const { sessions, revokeSession, revokeOtherSessions } = useAdminData()
  const [asking, setAsking] = useState<Session | "others" | null>(null)
  const [pending, setPending] = useState(false)
  const others = sessions.filter((s) => !s.current).length
  const ordered = [...sessions].sort((a, b) => Number(b.current) - Number(a.current) || b.created_at - a.created_at)

  async function confirm() {
    if (!asking) return
    setPending(true)
    try {
      if (asking === "others") await revokeOtherSessions()
      else await revokeSession(asking.id)
      setAsking(null)
    } finally {
      setPending(false)
    }
  }

  const target = asking && asking !== "others" ? asking : null
  return (
    <div className="flex flex-col gap-4">
      <div className="flex min-h-8 flex-wrap items-center justify-between gap-2">
        <p className="text-[13px] text-muted-foreground">
          {sessions.length} signed in. Sessions end on their own when they expire.
        </p>
        {others > 0 && (
          <Button variant="secondary" size="sm" onClick={() => setAsking("others")}>
            <LogOutIcon />
            Sign out {others === 1 ? "the other" : `${others} others`}
          </Button>
        )}
      </div>

      <ItemList label="Admin sessions" style={rowColumns({ status: "3.25rem", action: "5.5rem" })}>
        {ordered.map((s) => {
          const client = describeClient(s.user_agent, s.client_hints, s.touch_points)
          return (
            <ItemListEntry key={s.id}>
              <ItemRow
                id={s.id}
                glyph={
                  <span data-slot="row-icon" className="grid size-9 place-items-center rounded-xl bg-wash text-muted-foreground">
                    <GlobeIcon className="size-[17px]" />
                  </span>
                }
                title={client}
                badges={s.current ? <StatusPill tone="positive">This browser</StatusPill> : undefined}
                meta={
                  <>
                    <span className="font-mono text-[11.5px]">{s.ip}</span>
                    <MetaDot />
                    <span>expires {fmtUntil(s.expires_at)}</span>
                    <span className="sr-only">, active</span>
                  </>
                }
                status={<Ago ts={s.last_seen_at} prefix="Active" />}
                action={
                  <Button variant="ghost" size="sm" onClick={() => setAsking(s)}>
                    {s.current ? "Sign out" : "Revoke"}
                  </Button>
                }
                onOpen={() => setAsking(s)}
                openLabel={`${client}, sign out`}
              />
            </ItemListEntry>
          )
        })}
      </ItemList>

      <ConfirmDialog
        open={!!asking}
        onOpenChange={(open) => !open && setAsking(null)}
        pending={pending}
        destructive
        icon={<LogOutIcon />}
        title={
          asking === "others"
            ? "Sign out every other browser?"
            : target?.current
              ? "Sign out of this browser?"
              : "Sign out that browser?"
        }
        description={
          asking === "others"
            ? "They will need the admin secret to sign in again. This browser stays signed in."
            : target?.current
              ? "You will need the admin secret to sign in again."
              : "It will need the admin secret to sign in again."
        }
        confirmLabel={asking === "others" ? "Sign out others" : "Sign out"}
        onConfirm={confirm}
      />
    </div>
  )
}
