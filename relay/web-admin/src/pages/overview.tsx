import { useMemo, useState, useSyncExternalStore, type ReactNode } from "react"
import { ArrowRightIcon, DownloadIcon, PlusIcon, ShieldQuestionIcon, TriangleAlertIcon } from "lucide-react"
import { DEVICE_ROW_COLUMNS, DeviceRow } from "@/components/app/device-row"
import { ItemList, ItemListEntry, ItemRow, rowColumns } from "@/components/app/item-row"
import { PageSkeleton } from "@/components/app/page"
import { Ago } from "@/components/app/time"
import { Button } from "@/components/ui/button"
import { RelayField, type FieldNode } from "@/features/relay/relay-field"
import { actorContext, describeActor } from "@/lib/actors"
import { useAdminData } from "@/lib/admin-data"
import { auditMeta, TONE_TEXT } from "@/lib/audit"
import { useDeviceActions } from "@/lib/device-actions"
import { lookOf } from "@/lib/device-look"
import { fmtUptime } from "@/lib/format"
import { attentionReason, isEnrolled, isOnline } from "@/lib/online"
import { useRelayUpdate } from "@/lib/relay-update"
import { Link, navigate, openAddDevice, openSettings, useRoute } from "@/lib/router"
import { byDevice, compareNames } from "@/lib/sort"
import { cn } from "@/lib/utils"
import type { Device } from "@/types"

/*
 * The landing place: one sentence for how the relay stands, what needs the
 * admin (each with the action that settles it), the relay field, then the
 * devices and the latest activity. A device opens in the inspector over
 * the overview (/admin/?device=<id>), so the field stays in view beside it.
 */

const RECENT_DEVICES = 6
const RECENT_EVENTS = 6

/** Wide and tall enough for the words beside the field; otherwise stacked. */
const SIDE_BY_SIDE = "(min-width: 64rem) and (min-height: 30rem)"

function useSideBySide() {
  return useSyncExternalStore(
    (onChange) => {
      const mql = window.matchMedia(SIDE_BY_SIDE)
      mql.addEventListener("change", onChange)
      return () => mql.removeEventListener("change", onChange)
    },
    () => window.matchMedia(SIDE_BY_SIDE).matches,
    () => true
  )
}

/** Attention first, then online, then offline; names alphabetical inside. */
const FIELD_ORDER = { attention: 0, online: 1, offline: 2 } as const

function fieldState(d: Device): FieldNode["state"] {
  if (attentionReason(d)) return "attention"
  return isOnline(d) ? "online" : "offline"
}

const openDevice = (id: string) => navigate({ page: "overview", id })

/** The words' column beside the field: w-[min(27rem,44%)] below. */
const wordsWidth = (w: number) => Math.min(27 * 16, w * 0.44)

export function OverviewPage() {
  const { devices, controllers, grants, sessions, audit, status, counts, loading } = useAdminData()
  const { id: openId } = useRoute()
  const side = useSideBySide()
  const [hovered, setHovered] = useState<string | null>(null)
  const highlight = hovered ?? openId ?? null
  const relayUpdate = useRelayUpdate()

  const enrolled = useMemo(() => devices.filter(isEnrolled).sort(byDevice), [devices])
  const liveIds = useMemo(
    () => new Set(grants.filter((g) => g.status === "active" && g.connections > 0).map((g) => g.device_id)),
    [grants]
  )
  const nodes = useMemo<FieldNode[]>(
    () =>
      enrolled
        .map((d) => ({
          id: d.id,
          name: d.name,
          state: fieldState(d),
          linked: isOnline(d),
          live: isOnline(d) && liveIds.has(d.id),
        }))
        .sort((a, b) => FIELD_ORDER[a.state] - FIELD_ORDER[b.state] || compareNames(a.name, b.name)),
    [enrolled, liveIds]
  )
  const actors = useMemo(() => actorContext(sessions, controllers), [sessions, controllers])

  if (loading && !status) return <PageSkeleton />

  const firstRun = counts.total === 0
  const controllersActive = controllers.filter((c) => c.status === "active")
  const controllersOnline = controllersActive.filter((c) => c.presence === "online").length
  const guestsOpen = grants.filter((g) => g.status === "active" || g.status === "invited").length
  const liveNames = nodes.filter((n) => n.live).map((n) => n.name)

  const headline = firstRun ? (
    "No devices yet"
  ) : (
    <>
      <span className="tabular-nums">{counts.online}</span> of{" "}
      <span className="tabular-nums">{counts.total}</span> device{counts.total === 1 ? "" : "s"} online
    </>
  )
  const meta = firstRun ? (
    <>Enroll an iPhone or iPad to reach it through this relay from anywhere.</>
  ) : (
    <>
      <span className="tabular-nums">{controllersOnline}</span> of{" "}
      <span className="tabular-nums">{controllersActive.length}</span> controller
      {controllersActive.length === 1 ? "" : "s"} online
      <span aria-hidden className="mx-1.5 text-muted-foreground/60">·</span>
      <span className="tabular-nums">{guestsOpen}</span> guest link{guestsOpen === 1 ? "" : "s"} open
      {counts.updates > 0 && (
        <>
          <span aria-hidden className="mx-1.5 text-muted-foreground/60">·</span>
          <span className="tabular-nums">{counts.updates}</span> update{counts.updates === 1 ? "" : "s"} ready
        </>
      )}
    </>
  )
  const relayLine = status && (
    <span className="flex min-w-0 items-center gap-2 text-[12.5px] text-muted-foreground">
      <span className="size-1.5 shrink-0 rounded-full bg-positive" aria-hidden />
      <span className="truncate">
        Relay {status.version}, up{" "}
        <span className="tabular-nums">{fmtUptime(status.uptime_seconds)}</span>
      </span>
    </span>
  )
  const fieldLabel = firstRun
    ? "The relay, with no devices yet"
    : `${counts.online} of ${counts.total} devices connected to the relay${
        liveNames.length ? `; in a session: ${liveNames.join(", ")}` : ""
      }`

  const field = (
    <RelayField
      nodes={nodes}
      highlight={highlight}
      onHighlight={setHovered}
      onOpen={openDevice}
      stacked={!side}
      reserve={wordsWidth}
      label={fieldLabel}
      className={cn(side ? "absolute inset-0" : "h-56 sm:h-72")}
    />
  )
  const cta = firstRun && (
    <Button size="lg" className="pointer-events-auto mt-6 w-fit" onClick={openAddDevice}>
      <PlusIcon />
      Add device
    </Button>
  )
  const tray = !firstRun && (
    <AttentionTray devices={enrolled} relayUpdate={relayUpdate} onHover={(id) => setHovered(id)} />
  )

  return (
    <div className="flex flex-col gap-6 md:gap-8">
      {side ? (
        <section className="relative h-[22rem] overflow-hidden rounded-[28px] card-surface">
          {field}
          <div className="pointer-events-none relative flex h-full w-[min(27rem,44%)] flex-col justify-between p-8">
            {relayLine}
            <div>
              <h1 className="font-display text-[38px] leading-[1.08] tracking-[-0.035em]">{headline}</h1>
              <p className="mt-3 text-[13.5px] text-text-2">{meta}</p>
              {cta}
            </div>
            {!firstRun && <Legend />}
          </div>
        </section>
      ) : (
        <>
          <section className="flex flex-col gap-2">
            {relayLine}
            <h1 className="font-display text-[30px] leading-[1.1] tracking-[-0.03em] sm:text-[34px]">{headline}</h1>
            <p className="text-[13.5px] text-text-2">{meta}</p>
            {cta}
          </section>
          {tray}
          <section className="relative overflow-hidden rounded-[24px] card-surface">
            {field}
            {!firstRun && (
              <div className="pointer-events-none absolute bottom-3 left-4">
                <Legend />
              </div>
            )}
          </section>
        </>
      )}

      {side && tray}

      <div
        className={cn(
          "grid grid-cols-1 gap-6 md:gap-8",
          !firstRun && "xl:grid-cols-[minmax(0,1.15fr)_minmax(0,0.85fr)]"
        )}
      >
        {!firstRun && (
          <Block title="Devices" more={{ to: { page: "devices" }, label: "All devices" }}>
            <ItemList label="Devices" style={rowColumns(DEVICE_ROW_COLUMNS)} className="border-0">
              {enrolled.slice(0, RECENT_DEVICES).map((d) => (
                <ItemListEntry key={d.id}>
                  <DeviceRow
                    device={d}
                    live={liveIds.has(d.id) && isOnline(d)}
                    selected={openId === d.id}
                    onOpen={() => openDevice(d.id)}
                    onHover={(on) => setHovered(on ? d.id : null)}
                  />
                </ItemListEntry>
              ))}
            </ItemList>
          </Block>
        )}

        <Block title="Recent activity" more={{ to: { page: "activity" }, label: "All activity" }}>
          {audit.length === 0 ? (
            <p className="py-10 text-center text-[13px] text-muted-foreground">Nothing has happened yet.</p>
          ) : (
            <ItemList label="Recent activity" style={rowColumns({ status: "3.25rem" })} className="border-0">
              {audit.slice(0, RECENT_EVENTS).map((e) => {
                const m = auditMeta(e.event)
                const actor = describeActor(e, actors)
                return (
                  <ItemListEntry key={e.id}>
                    <ItemRow
                      id={`event-${e.id}`}
                      glyph={
                        <span data-slot="row-icon" className="grid size-9 place-items-center rounded-xl bg-wash">
                          <m.icon className={cn("size-4", TONE_TEXT[m.tone])} />
                        </span>
                      }
                      title={m.label}
                      meta={actor ? <span>{actor.kind === "controller" ? `by ${actor.label}` : actor.label}</span> : undefined}
                      status={<Ago ts={e.ts} />}
                      onOpen={() => navigate({ page: "activity", id: String(e.id) })}
                      openLabel={`${m.label}, details`}
                    />
                  </ItemListEntry>
                )
              })}
            </ItemList>
          )}
        </Block>
      </div>
    </div>
  )
}

function Legend() {
  const item = "flex items-center gap-1.5 whitespace-nowrap"
  return (
    <div aria-hidden className="flex flex-wrap items-center gap-x-4 gap-y-1 text-[11.5px] text-muted-foreground">
      <span className={item}>
        <span className="size-2 rounded-full bg-positive" /> Online
      </span>
      <span className={item}>
        <span className="size-2 rounded-full bg-ember" /> Needs attention
      </span>
      <span className={item}>
        <span className="size-2 rounded-full border border-foreground/40" /> Offline
      </span>
    </div>
  )
}

function Block({
  title,
  more,
  children,
}: {
  title: string
  more: { to: Parameters<typeof Link>[0]["to"]; label: string }
  children: ReactNode
}) {
  return (
    <section className="min-w-0 rounded-[24px] card-surface px-4 pt-2 pb-2 md:px-5">
      <div className="flex h-11 items-center justify-between gap-3">
        <h2 className="text-[14px] font-semibold tracking-[-0.01em]">{title}</h2>
        <Link
          to={more.to}
          className="inline-flex items-center gap-1 rounded-full text-[12.5px] text-muted-foreground transition-colors outline-none hover:text-foreground focus-visible:ring-3 focus-visible:ring-ring/40"
        >
          {more.label}
          <ArrowRightIcon className="size-3.5" />
        </Link>
      </div>
      {children}
    </section>
  )
}

/**
 * What needs the admin, in one card: each row says what and offers the
 * action that settles it. Nothing here means nothing needs doing.
 */
function AttentionTray({
  devices,
  relayUpdate,
  onHover,
}: {
  devices: Device[]
  relayUpdate: { latest: string; installed: string } | null
  onHover: (id: string | null) => void
}) {
  const { status } = useAdminData()
  const { run, busyId } = useDeviceActions()
  const pending = devices.filter((d) => attentionReason(d) === "pending")
  const incompatible = devices.filter((d) => attentionReason(d) === "incompatible")
  const updates = devices.filter((d) => attentionReason(d) === "update")
  if (!pending.length && !incompatible.length && !updates.length && !relayUpdate) return null

  return (
    <section
      aria-label="Needs attention"
      className="flex flex-col rounded-[24px] card-surface p-1.5 [&>*+*]:before:absolute [&>*+*]:before:inset-x-3.5 [&>*+*]:before:top-0 [&>*+*]:before:h-px [&>*+*]:before:bg-foreground/6"
    >
      {pending.map((d) => (
        <Callout
          key={d.id}
          tone="ember"
          icon={<ShieldQuestionIcon />}
          title={`${d.name} is waiting for approval`}
          detail="It can’t be used until you approve it."
          onHover={(on) => onHover(on ? d.id : null)}
        >
          <Button size="sm" variant="ghost" onClick={() => openDevice(d.id)}>
            Details
          </Button>
          <Button size="sm" disabled={busyId === d.id} onClick={() => run("approve", d)}>
            Approve
          </Button>
        </Callout>
      ))}
      {incompatible.map((d) => (
        <Callout
          key={d.id}
          tone="negative"
          icon={<TriangleAlertIcon />}
          title={`${d.name} can’t be controlled`}
          detail={lookOf(d, status).note ?? ""}
          onHover={(on) => onHover(on ? d.id : null)}
        >
          <Button size="sm" variant="secondary" onClick={() => openDevice(d.id)}>
            Details
          </Button>
        </Callout>
      ))}
      {updates.length === 1 && (
        <Callout
          tone="ember"
          icon={<DownloadIcon />}
          title={`${updates[0].name} has an update`}
          detail={lookOf(updates[0], status).note ?? ""}
          onHover={(on) => onHover(on ? updates[0].id : null)}
        >
          <Button size="sm" variant="ghost" onClick={() => openDevice(updates[0].id)}>
            Details
          </Button>
          <Button
            size="sm"
            variant="secondary"
            disabled={busyId === updates[0].id || !updates[0].online}
            onClick={() => run("update", updates[0])}
          >
            Update
          </Button>
        </Callout>
      )}
      {updates.length > 1 && (
        <Callout
          tone="ember"
          icon={<DownloadIcon />}
          title={`${updates.length} devices have updates`}
          detail={updates.map((d) => d.name).join(", ")}
        >
          <Button size="sm" variant="secondary" onClick={() => navigate({ page: "devices" })}>
            Show
          </Button>
        </Callout>
      )}
      {relayUpdate && (
        <Callout
          tone="ember"
          icon={<DownloadIcon />}
          title={`Relay ${relayUpdate.latest} is available`}
          detail={`This relay runs ${relayUpdate.installed}.`}
        >
          <Button size="sm" variant="secondary" onClick={() => openSettings("updates")}>
            Review
          </Button>
        </Callout>
      )}
    </section>
  )
}

function Callout({
  tone,
  icon,
  title,
  detail,
  children,
  onHover,
}: {
  tone: "ember" | "negative"
  icon: ReactNode
  title: string
  detail: string
  children: ReactNode
  onHover?: (on: boolean) => void
}) {
  return (
    <div
      onPointerEnter={onHover && ((e) => e.pointerType === "mouse" && onHover(true))}
      onPointerLeave={onHover && (() => onHover(false))}
      className="relative grid grid-cols-[auto_minmax(0,1fr)] items-center gap-x-3 gap-y-2 rounded-[18px] py-2.5 pr-2 pl-2.5 sm:grid-cols-[auto_minmax(0,1fr)_auto]"
    >
      <span
        className={cn(
          "grid size-9 shrink-0 place-items-center rounded-xl [&>svg]:size-[18px]",
          tone === "ember" ? "bg-ember/12 text-ember" : "bg-destructive/10 text-destructive"
        )}
      >
        {icon}
      </span>
      <span className="min-w-0">
        <span className="block truncate text-[14px] font-medium">{title}</span>
        <span className="block truncate text-[12.5px] text-muted-foreground">{detail}</span>
      </span>
      <span className="col-start-2 flex items-center gap-1.5 sm:col-start-3 sm:justify-end">{children}</span>
    </div>
  )
}
