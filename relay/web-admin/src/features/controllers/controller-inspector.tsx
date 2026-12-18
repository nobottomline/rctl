import { useMemo } from "react"
import { MoreHorizontalIcon, PencilIcon, Trash2Icon } from "lucide-react"
import { DropdownActionItems } from "@/components/app/action-menu"
import { CopyButton } from "@/components/app/copy-button"
import { DetailGroup, DetailRow } from "@/components/app/detail"
import {
  InspectorBody,
  InspectorHeader,
  InspectorMissing,
  type InspectorContentProps,
} from "@/components/app/inspector"
import { RowTile } from "@/components/app/item-row"
import { StatusDot, StatusPill } from "@/components/app/status"
import { Ago, compactAgo, useNow } from "@/components/app/time"
import { Button } from "@/components/ui/button"
import { DropdownMenu, DropdownMenuContent, DropdownMenuTrigger } from "@/components/ui/dropdown-menu"
import { askController, controllerMenu } from "@/features/controllers/controller-actions"
import { appLine, ControllerIcon, isActive, modelName, presenceOf, systemLine } from "@/features/controllers/look"
import { PermissionEditor } from "@/features/controllers/permission-editor"
import { concernsController, describeActor, actorContext } from "@/lib/actors"
import { useAdminData } from "@/lib/admin-data"
import { auditMeta, TONE_TEXT } from "@/lib/audit"
import { fmtAbs, fmtBytes, fmtUptime, shortId } from "@/lib/format"
import { navigate } from "@/lib/router"
import { holdsRelayAdmin } from "@/lib/scopes"
import { cn } from "@/lib/utils"
import type { AuditEntry, Controller } from "@/types"

/*
 * One controller in the inspector: who it is, what it may do (edited in
 * place), how its phone is doing, and what it did lately. It reads the
 * controller from the 10 s poll, so presence and telemetry follow live and
 * nothing is fetched per opening.
 */
export default function ControllerInspector({ id }: InspectorContentProps) {
  const { controllers } = useAdminData()
  const c = controllers.find((x) => x.id === id)
  if (!c) return <InspectorMissing title="No longer paired" description="It was deleted from the relay’s history." />
  return <ControllerDetail controller={c} />
}

/** Telemetry older than this is shown as last known, not current. */
const FRESH_S = 90

function ControllerDetail({ controller: c }: { controller: Controller }) {
  const nowMs = useNow()
  const active = isActive(c)
  const p = presenceOf(c)
  const t = c.telemetry
  const cl = c.client
  const fresh = active && c.presence === "online" && !!c.telemetry_updated_at && nowMs / 1000 - c.telemetry_updated_at <= FRESH_S

  return (
    <>
      <InspectorHeader
        leading={
          <RowTile className="size-11 rounded-xl [&>svg]:size-5">
            <ControllerIcon controller={c} />
          </RowTile>
        }
        title={c.name}
        subtitle={
          <>
            <StatusDot tone={p.tone} pulse={p.pulse} className="text-[13px]">
              {p.label}
            </StatusDot>
            {holdsRelayAdmin(c.scopes) && active && (
              <StatusPill tone="warning" title="Can administer the relay">
                Relay admin
              </StatusPill>
            )}
          </>
        }
        actions={
          active ? (
            <>
              <Button variant="secondary" onClick={() => askController({ kind: "rename", controller: c })}>
                <PencilIcon />
                Rename
              </Button>
              <DropdownMenu>
                <DropdownMenuTrigger render={<Button variant="secondary" size="icon" aria-label="More actions" />}>
                  <MoreHorizontalIcon />
                </DropdownMenuTrigger>
                <DropdownMenuContent align="start" className="w-56">
                  <DropdownActionItems actions={controllerMenu(c, { rename: false })} />
                </DropdownMenuContent>
              </DropdownMenu>
            </>
          ) : (
            <Button variant="secondary" onClick={() => askController({ kind: "delete", controller: c })}>
              <Trash2Icon />
              Delete from history
            </Button>
          )
        }
      />
      <InspectorBody className="flex flex-col gap-7">
        <PermissionEditor controller={c} />

        {t && (
          <DetailGroup
            title={fresh ? "Condition" : "Last reported condition"}
            className="mt-0"
            action={
              <span className="inline-flex items-center gap-1 text-[12px] text-muted-foreground">
                {fresh ? "Live" : <Reported ts={c.telemetry_updated_at} />}
              </span>
            }
          >
            <DetailRow label="Battery">{batteryLine(c)}</DetailRow>
            {t.low_power !== undefined && <DetailRow label="Low Power Mode">{t.low_power ? "On" : "Off"}</DetailRow>}
            <DetailRow label="Network">{networkLine(c)}</DetailRow>
            {t.thermal && <DetailRow label="Thermal state">{cap(t.thermal)}</DetailRow>}
            {t.memory_available_bytes !== undefined && (
              <DetailRow label="Memory free">{fmtBytes(t.memory_available_bytes)}</DetailRow>
            )}
            {t.disk_free_bytes !== undefined && <DetailRow label="Storage free">{fmtBytes(t.disk_free_bytes)}</DetailRow>}
            {t.uptime_seconds !== undefined && <DetailRow label="Up for">{fmtUptime(t.uptime_seconds)}</DetailRow>}
          </DetailGroup>
        )}

        <DetailGroup
          title={cl ? "Phone" : "Phone (not reported yet)"}
          className="mt-0"
          action={
            cl && c.client_updated_at ? (
              <span className="text-[12px] text-muted-foreground">
                <Reported ts={c.client_updated_at} />
              </span>
            ) : undefined
          }
        >
          <DetailRow label="Model">{modelName(c)}</DetailRow>
          {cl?.model && cl.model_name && <DetailRow label="Identifier" mono>{cl.model}</DetailRow>}
          <DetailRow label="System">{systemLine(c)}</DetailRow>
          <DetailRow label="App">{appLine(c)}</DetailRow>
          {cl?.device_name && <DetailRow label="Device name">{cl.device_name}</DetailRow>}
          {(cl?.locale || cl?.timezone) && (
            <DetailRow label="Region">{[cl?.locale, cl?.timezone].filter(Boolean).join(" · ")}</DetailRow>
          )}
          {cl?.screen && <DetailRow label="Screen" mono>{cl.screen}</DetailRow>}
          {/* Total memory of 0 is a phone that did not report it. */}
          {!!cl?.memory_bytes && (
            <DetailRow label="Memory">
              {fmtBytes(cl.memory_bytes)}
              {cl.cpu_count ? `, ${cl.cpu_count} cores` : ""}
            </DetailRow>
          )}
          {cl?.protocol_major !== undefined && (
            <DetailRow label="Protocol" mono>{`${cl.protocol_major}.${cl.protocol_minor ?? 0}`}</DetailRow>
          )}
          {!!cl?.capabilities?.length && (
            <DetailRow label="Supports" wrap>
              <span className="font-mono text-[12px]">{cl.capabilities.join(", ")}</span>
            </DetailRow>
          )}
        </DetailGroup>

        <DetailGroup title="Access" className="mt-0">
          <DetailRow label="Paired">{fmtAbs(c.created_at)}</DetailRow>
          {active ? (
            <>
              <DetailRow label="Last request">{c.last_seen_at ? <AgoLong ts={c.last_seen_at} /> : "Never"}</DetailRow>
              <DetailRow label="Heartbeat">{c.heartbeat_at ? <AgoLong ts={c.heartbeat_at} /> : "Not yet"}</DetailRow>
              <DetailRow label="Open sessions">
                <span className="tabular-nums">{c.open_sessions ?? 0}</span>
              </DetailRow>
            </>
          ) : (
            <DetailRow label="Revoked">{fmtAbs(c.revoked_at)}</DetailRow>
          )}
        </DetailGroup>

        <DetailGroup title="Network" className="mt-0">
          <DetailRow label="Paired from" mono>{c.paired_ip}</DetailRow>
          <DetailRow label="Last address" mono>{c.last_ip}</DetailRow>
          {t?.lan_ip && <DetailRow label="Local address" mono>{t.lan_ip}</DetailRow>}
        </DetailGroup>

        <DetailGroup title="Identity" className="mt-0">
          <DetailRow label="Controller ID">
            <IdValue value={c.id} label="Copy controller ID" />
          </DetailRow>
          <DetailRow label="Key">
            {c.key_fingerprint ? <IdValue value={c.key_fingerprint} label="Copy key fingerprint" short={[14, 6]} /> : undefined}
          </DetailRow>
        </DetailGroup>

        <RecentActivity controller={c} />
      </InspectorBody>
    </>
  )
}

function IdValue({ value, label, short = [8, 4] }: { value: string; label: string; short?: [number, number] }) {
  return (
    <span className="inline-flex max-w-full items-center justify-end gap-1">
      <span className="truncate font-mono text-[12.5px]" title={value}>
        {shortId(value, short[0], short[1])}
      </span>
      <CopyButton value={value} label={label} size="icon-sm" className="-my-1 shrink-0" />
    </span>
  )
}

/** "Reported 4m ago" */
function Reported({ ts }: { ts?: number }) {
  if (!ts) return null
  return (
    <>
      Reported <AgoLong ts={ts} lower />
    </>
  )
}

/** "4m ago" or "Just now", in tabular figures, with the exact time on hover. */
function AgoLong({ ts, lower = false }: { ts: number; lower?: boolean }) {
  const nowMs = useNow()
  const text = compactAgo(ts, nowMs)
  return (
    <time dateTime={new Date(ts * 1000).toISOString()} title={fmtAbs(ts)} className="tabular-nums">
      {text === "now" ? (lower ? "just now" : "Just now") : /^\d+[mhd]$/.test(text) ? `${text} ago` : text}
    </time>
  )
}

const RECENT = 8

function RecentActivity({ controller }: { controller: Controller }) {
  const { audit, sessions, controllers } = useAdminData()
  const entries = useMemo(
    () => audit.filter((e) => concernsController(e, controller.id)).slice(0, RECENT),
    [audit, controller.id]
  )
  const ctx = useMemo(() => actorContext(sessions, controllers), [sessions, controllers])
  if (!entries.length) return null
  return (
    <section aria-labelledby={`recent-${controller.id}`}>
      <h3 id={`recent-${controller.id}`} className="mb-1 flex min-h-7 items-center text-[12px] font-medium text-muted-foreground">
        Recent activity
      </h3>
      <ul className="divide-y divide-foreground/8 border-y border-foreground/8">
        {entries.map((e) => (
          <ActivityLine key={e.id} entry={e} by={byLine(e, controller, ctx)} />
        ))}
      </ul>
    </section>
  )
}

/**
 * Who did it, when it was not this controller itself: "by admin" for a
 * browser session, "by <name>" for another controller (a phone with relay
 * administration).
 */
function byLine(e: AuditEntry, self: Controller, ctx: ReturnType<typeof actorContext>): string | null {
  if (e.actor_kind === "controller" && e.actor_id === self.id) return null
  if (e.actor_kind === "controller") {
    const actor = describeActor(e, ctx)
    return actor ? `by ${actor.label}` : null
  }
  if (e.actor_kind === "admin" || (!e.actor_kind && e.session_id)) return "by admin"
  if (e.actor_kind === "system") return "by the relay"
  return null
}

function ActivityLine({ entry, by }: { entry: AuditEntry; by: string | null }) {
  const meta = auditMeta(entry.event)
  const Icon = meta.icon
  return (
    <li>
      <button
        type="button"
        onClick={() => navigate({ page: "activity", id: String(entry.id) })}
        className="-mx-2 grid w-[calc(100%+1rem)] grid-cols-[auto_minmax(0,1fr)_auto] items-center gap-2.5 rounded-lg px-2 py-2 text-left text-[13px] outline-none transition-colors hover:bg-wash focus-visible:ring-3 focus-visible:ring-ring/40"
      >
        <Icon className={cn("size-3.5", TONE_TEXT[meta.tone])} aria-hidden />
        <span className="flex min-w-0 items-baseline gap-1.5">
          <span className="truncate">{meta.label}</span>
          {by && <span className="truncate text-[12px] text-muted-foreground">{by}</span>}
        </span>
        <Ago ts={entry.ts} />
      </button>
    </li>
  )
}

function batteryLine(c: Controller): string | undefined {
  const t = c.telemetry
  if (t?.battery_level === undefined) return undefined
  const state = t.battery_state === "charging" ? ", charging" : t.battery_state === "full" ? ", full" : ""
  return `${Math.round(t.battery_level)}%${state}`
}

const NETWORK: Record<string, string> = { wifi: "Wi‑Fi", cellular: "Cellular", wired: "Wired", none: "None" }

function networkLine(c: Controller): string | undefined {
  const t = c.telemetry
  if (!t?.network) return undefined
  const flags = [t.network_expensive && "metered", t.network_constrained && "Low Data Mode"].filter(Boolean)
  const name = NETWORK[t.network] ?? cap(t.network)
  return flags.length ? `${name}, ${flags.join(", ")}` : name
}

function cap(s: string): string {
  return s ? s[0].toUpperCase() + s.slice(1) : s
}
