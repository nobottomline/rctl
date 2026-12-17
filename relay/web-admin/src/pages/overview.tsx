import { useMemo } from "react"
import {
  ArrowRightIcon,
  DownloadIcon,
  MonitorSmartphoneIcon,
  ShieldQuestionIcon,
  TriangleAlertIcon,
} from "lucide-react"
import { ListRow, MetaDot, RowTile } from "@/components/app/list"
import { PageSkeleton, RuledList, Section, Stat, StatRow } from "@/components/app/page"
import { Silk } from "@/components/app/silk"
import { DeviceStatusPill, Presence, StatusPill } from "@/components/app/status"
import { Button } from "@/components/ui/button"
import { useHostUpdates } from "@/features/relay/host-updates"
import { actorContext, describeActor } from "@/lib/actors"
import { useAdminData } from "@/lib/admin-data"
import { auditMeta, type Tone } from "@/lib/audit"
import { fmtRel, fmtUptime } from "@/lib/format"
import { Link, navigate } from "@/lib/router"
import { cn } from "@/lib/utils"
import type { Device } from "@/types"

const RECENT_DEVICES = 6
const RECENT_EVENTS = 8

const TONE_TILE: Record<Tone, string> = {
  online: "text-positive",
  danger: "text-destructive",
  signal: "text-brand",
  muted: "text-muted-foreground",
}

/** Online first, then the most recently seen. */
function byPresence(a: Device, b: Device) {
  if (a.online !== b.online) return a.online ? -1 : 1
  return (b.last_seen_at ?? 0) - (a.last_seen_at ?? 0)
}

export function OverviewPage() {
  const { devices, controllers, grants, sessions, audit, status, loading } = useAdminData()
  const host = useHostUpdates()

  const counts = useMemo(() => {
    const approved = devices.filter((d) => d.status !== "revoked")
    return {
      enrolled: approved.length,
      online: devices.filter((d) => d.online).length,
      pending: devices.filter((d) => d.status === "pending").length,
      incompatible: devices.filter((d) => !d.compatible).length,
      updates: devices.filter((d) => d.update_available).length,
      controllers: controllers.filter((c) => c.status === "active").length,
      controllersOnline: controllers.filter((c) => c.status === "active" && c.presence === "online").length,
      guests: grants.filter((g) => g.status === "active" || g.status === "invited").length,
      guestsConnected: grants.reduce((n, g) => n + (g.status === "active" ? g.connections : 0), 0),
    }
  }, [devices, controllers, grants])

  const recentDevices = useMemo(
    () => devices.filter((d) => d.status !== "revoked").sort(byPresence).slice(0, RECENT_DEVICES),
    [devices]
  )
  const actors = useMemo(() => actorContext(sessions, controllers), [sessions, controllers])

  if (loading && !status) return <PageSkeleton />

  const relayUpdate = host.status?.available && host.status.latest ? host.status.latest : null

  return (
    <div className="flex flex-col gap-8 md:gap-10">
      {/* The summary: the one place with the signature visual. */}
      <section className="relative -mr-[max(1rem,env(safe-area-inset-right))] -ml-[max(1rem,env(safe-area-inset-left))] overflow-hidden border-b md:mx-0 md:rounded-2xl md:border">
        <Silk />
        <div className="relative pt-6 pr-[max(1.25rem,env(safe-area-inset-right))] pb-5 pl-[max(1.25rem,env(safe-area-inset-left))] md:px-8 md:pt-8 md:pb-7">
          <h1 className="text-[13px] font-medium text-text-2">Devices online</h1>
          <div className="mt-1.5 flex items-baseline gap-2.5 font-display leading-none">
            <span className="text-[44px] md:text-[56px]">{counts.online}</span>
            <span className="text-[20px] text-muted-foreground md:text-[24px]">of {counts.enrolled}</span>
          </div>
          <div className="mt-3 flex flex-wrap items-center gap-x-3 gap-y-1.5 text-[13px] text-muted-foreground">
            {counts.pending > 0 && <StatusPill tone="warning">{counts.pending} waiting for approval</StatusPill>}
            {counts.incompatible > 0 && (
              <StatusPill tone="negative">{counts.incompatible} incompatible</StatusPill>
            )}
            {counts.updates > 0 && (
              <StatusPill tone="brand">
                {counts.updates} update{counts.updates === 1 ? "" : "s"} available
              </StatusPill>
            )}
            <span>
              {counts.controllersOnline} of {counts.controllers} controller{counts.controllers === 1 ? "" : "s"} online
            </span>
          </div>
          <StatRow className="mt-6 max-w-2xl gap-x-6 border-t pt-5">
            <Stat label="Controllers">{counts.controllers}</Stat>
            <Stat label="Guest links open" hint={`${counts.guestsConnected} connected now`}>
              {counts.guests}
            </Stat>
            <Stat label="Admin sessions">{sessions.length}</Stat>
            <Stat label="Relay running for" hint={status ? `Version ${status.version}` : undefined}>
              {status ? fmtUptime(status.uptime_seconds) : "—"}
            </Stat>
          </StatRow>
        </div>
      </section>

      {(counts.pending > 0 || relayUpdate) && (
        <div className="-mt-4 flex flex-col gap-2 md:-mt-6">
          {counts.pending > 0 && (
            <Notice
              tone="warning"
              icon={<ShieldQuestionIcon />}
              action={<Link to={{ page: "devices" }}>Review</Link>}
            >
              {counts.pending === 1
                ? "A device is waiting for approval. It cannot be used until you approve it."
                : `${counts.pending} devices are waiting for approval.`}
            </Notice>
          )}
          {relayUpdate && (
            <Notice
              tone="brand"
              icon={<DownloadIcon />}
              action={<Link to={{ page: "settings", section: "updates" }}>Update</Link>}
            >
              Relay {relayUpdate} is available. This relay runs {host.status?.installed}.
            </Notice>
          )}
        </div>
      )}

      {/* minmax(0, …): long names truncate instead of widening the column. */}
      <div className="grid grid-cols-1 gap-8 lg:grid-cols-[minmax(0,1fr)_minmax(0,1fr)] lg:gap-10">
        <Section
          title="Devices"
          action={<SectionLink to={{ page: "devices" }}>All devices</SectionLink>}
        >
          {recentDevices.length === 0 ? (
            <div className="flex flex-col items-center gap-3 border-y py-10 text-center">
              <p className="text-[13px] text-muted-foreground">No devices yet.</p>
              <Button variant="outline" render={<Link to={{ page: "enroll" }} />} nativeButton={false}>
                Add device
              </Button>
            </div>
          ) : (
            <RuledList>
              {recentDevices.map((d) => (
                <li key={d.id}>
                  <ListRow
                    leading={
                      <RowTile>
                        <MonitorSmartphoneIcon />
                      </RowTile>
                    }
                    title={d.name}
                    badges={
                      <>
                        <DeviceStatusPill status={d.status} />
                        {!d.compatible && (
                          <TriangleAlertIcon aria-label="Incompatible protocol" className="size-3.5 shrink-0 text-destructive" />
                        )}
                      </>
                    }
                    meta={
                      <>
                        <span className="font-figure">{d.package_version || d.daemon_version || "unknown version"}</span>
                        <MetaDot />
                        <span>{d.online ? "connected" : `seen ${fmtRel(d.last_seen_at)}`}</span>
                      </>
                    }
                    trailing={<Presence online={d.online} />}
                    onOpen={() => navigate({ page: "devices" })}
                    openLabel={`${d.name}, open devices`}
                  />
                </li>
              ))}
            </RuledList>
          )}
        </Section>

        <Section
          title="Recent activity"
          action={<SectionLink to={{ page: "activity" }}>All activity</SectionLink>}
        >
          {audit.length === 0 ? (
            <p className="border-y py-10 text-center text-[13px] text-muted-foreground">No activity yet.</p>
          ) : (
            <RuledList>
              {audit.slice(0, RECENT_EVENTS).map((e) => {
                const meta = auditMeta(e.event)
                const actor = describeActor(e, actors)
                return (
                  <li key={e.id}>
                    <ListRow
                      leading={
                        <RowTile className={TONE_TILE[meta.tone]}>
                          <meta.icon />
                        </RowTile>
                      }
                      title={meta.label}
                      meta={
                        <>
                          {actor && <span className="truncate">{actor.label}</span>}
                          {actor && <MetaDot />}
                          <span className="whitespace-nowrap">{fmtRel(e.ts)}</span>
                        </>
                      }
                    />
                  </li>
                )
              })}
            </RuledList>
          )}
        </Section>
      </div>
    </div>
  )
}

function SectionLink({ to, children }: { to: Parameters<typeof Link>[0]["to"]; children: string }) {
  return (
    <Link
      to={to}
      className="inline-flex items-center gap-1 rounded-full text-[13px] text-muted-foreground transition-colors outline-none hover:text-foreground focus-visible:ring-3 focus-visible:ring-ring/40"
    >
      {children}
      <ArrowRightIcon className="size-3.5" />
    </Link>
  )
}

function Notice({
  tone,
  icon,
  action,
  children,
}: {
  tone: "warning" | "brand"
  icon: React.ReactNode
  action?: React.ReactNode
  children: React.ReactNode
}) {
  return (
    <div
      className={cn(
        "flex items-start gap-2.5 rounded-2xl border px-4 py-3 text-[13px] [&>svg]:mt-0.5 [&>svg]:size-4 [&>svg]:shrink-0",
        tone === "warning" ? "border-warning/30 bg-warning/8 [&>svg]:text-warning" : "border-brand/25 bg-brand/6 [&>svg]:text-brand"
      )}
    >
      {icon}
      <span className="min-w-0 flex-1">{children}</span>
      {action && (
        <span className="shrink-0 font-medium underline-offset-4 [&_a]:outline-none [&_a]:hover:underline [&_a]:focus-visible:underline">
          {action}
        </span>
      )}
    </div>
  )
}
