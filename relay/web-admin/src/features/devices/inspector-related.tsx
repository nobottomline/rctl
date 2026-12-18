import { useMemo, type ReactNode } from "react"
import { ArrowRightIcon, Link2Icon } from "lucide-react"
import { ItemList, ItemListEntry, ItemRow, RowTile, rowColumns } from "@/components/app/item-row"
import { StatusDot } from "@/components/app/status"
import { Ago } from "@/components/app/time"
import { actorContext, describeActor } from "@/lib/actors"
import { useAdminData } from "@/lib/admin-data"
import { auditMeta, TONE_TEXT } from "@/lib/audit"
import { fmtUntil } from "@/lib/format"
import { Link, navigate, type Route } from "@/lib/router"
import { byGuest } from "@/lib/sort"
import { cn } from "@/lib/utils"
import type { Device } from "@/types"
import { guestPhase, isOpenGrant, phaseLook } from "@/features/guests/guest-state"
import { useNow } from "@/components/app/time"
import { deviceActivity } from "./facts"

/*
 * What else concerns this device: its guest links and its recent
 * activity, each row opening that record in its own inspector.
 */

const GUESTS_SHOWN = 5
const EVENTS_SHOWN = 6

function Related({
  title,
  more,
  children,
}: {
  title: string
  more?: { to: Route; label: string }
  children: ReactNode
}) {
  return (
    <section className="mt-6">
      <div className="mb-1 flex min-h-7 items-center justify-between gap-3">
        <h3 className="text-[12px] font-medium text-muted-foreground">{title}</h3>
        {more && (
          <Link
            to={more.to}
            className="inline-flex items-center gap-1 rounded-full text-[12px] text-muted-foreground transition-colors outline-none hover:text-foreground focus-visible:ring-3 focus-visible:ring-ring/40"
          >
            {more.label}
            <ArrowRightIcon className="size-3" />
          </Link>
        )}
      </div>
      {children}
    </section>
  )
}

const Quiet = ({ children }: { children: ReactNode }) => (
  <p className="border-y border-foreground/8 py-2.5 text-[13px] text-muted-foreground">{children}</p>
)

/** Guest links to this device: open ones first, then finished ones. */
export function DeviceGuestLinks({ device }: { device: Device }) {
  const { grants } = useAdminData()
  const links = useMemo(() => grants.filter((g) => g.device_id === device.id).sort(byGuest), [grants, device.id])
  const open = links.filter(isOpenGrant).length
  const now = useNow()
  const shown = links.slice(0, GUESTS_SHOWN)
  return (
    <Related
      title={open ? `Guest links · ${open} open` : "Guest links"}
      more={links.length > GUESTS_SHOWN ? { to: { page: "guests" }, label: `All ${links.length}` } : undefined}
    >
      {shown.length === 0 ? (
        <Quiet>No guest links for this device.</Quiet>
      ) : (
        <ItemList label={`Guest links to ${device.name}`} style={rowColumns({ status: "5.5rem" })} className="border-foreground/8">
          {shown.map((g) => {
            const state = phaseLook(guestPhase(g, now))
            const live = isOpenGrant(g)
            const title = g.label || "Guest link"
            return (
              <ItemListEntry key={g.id}>
                <ItemRow
                  id={`guest-${g.id}`}
                  className="min-h-13"
                  glyph={
                    <RowTile className="size-8">
                      <Link2Icon />
                    </RowTile>
                  }
                  title={title}
                  meta={<span>{live ? `Ends ${fmtUntil(g.expires_at)}` : "Finished"}</span>}
                  status={
                    <StatusDot tone={state.tone} className="text-[12px]">
                      {state.label}
                    </StatusDot>
                  }
                  muted={!live}
                  onOpen={() => navigate({ page: "guests", id: g.id })}
                  openLabel={`${title}, guest link details`}
                />
              </ItemListEntry>
            )
          })}
        </ItemList>
      )}
    </Related>
  )
}

/** The latest events this device raised or was named in. */
export function DeviceActivity({ device }: { device: Device }) {
  const { audit, sessions, controllers } = useAdminData()
  const events = useMemo(() => deviceActivity(audit, device.id, EVENTS_SHOWN), [audit, device.id])
  const actors = useMemo(() => actorContext(sessions, controllers), [sessions, controllers])
  return (
    <Related title="Recent activity" more={events.length ? { to: { page: "activity" }, label: "All activity" } : undefined}>
      {events.length === 0 ? (
        <Quiet>Nothing recorded for this device yet.</Quiet>
      ) : (
        <ItemList label={`Recent activity on ${device.name}`} style={rowColumns({ status: "3.25rem" })} className="border-foreground/8">
          {events.map((e) => {
            const m = auditMeta(e.event)
            const actor = describeActor(e, actors)
            return (
              <ItemListEntry key={e.id}>
                <ItemRow
                  id={`device-event-${e.id}`}
                  className="min-h-13"
                  glyph={
                    <RowTile className="size-8">
                      <m.icon className={cn("size-4", TONE_TEXT[m.tone])} />
                    </RowTile>
                  }
                  title={m.label}
                  meta={
                    actor && actor.kind !== "device" ? (
                      <span>{actor.kind === "controller" ? `by ${actor.label}` : actor.label}</span>
                    ) : e.ip ? (
                      <span className="font-figure">{e.ip}</span>
                    ) : undefined
                  }
                  status={<Ago ts={e.ts} />}
                  onOpen={() => navigate({ page: "activity", id: String(e.id) })}
                  openLabel={`${m.label}, details`}
                />
              </ItemListEntry>
            )
          })}
        </ItemList>
      )}
    </Related>
  )
}
