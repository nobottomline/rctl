import { Fragment, useMemo, type ReactNode } from "react"
import { ArrowUpRightIcon, ListFilterIcon } from "lucide-react"
import { CopyButton } from "@/components/app/copy-button"
import { DetailGroup, DetailRow } from "@/components/app/detail"
import {
  InspectorBody,
  InspectorHeader,
  InspectorMissing,
  InspectorSkeleton,
  type InspectorContentProps,
} from "@/components/app/inspector"
import { RowTile } from "@/components/app/item-row"
import { compactAgo, useNow } from "@/components/app/time"
import { Button } from "@/components/ui/button"
import { KIND_ICON } from "@/features/activity/actor-icon"
import { useActivityFilters, useActivityLog, useAuditEntry } from "@/features/activity/history"
import {
  ACTOR_KINDS,
  actorWho,
  entryControllerId,
  entryDetail,
  entryDeviceId,
  entryGrantId,
} from "@/features/activity/model"
import { facts, summarize } from "@/features/activity/summary"
import { actorContext, describeActor, type ActorInfo } from "@/lib/actors"
import { useAdminData } from "@/lib/admin-data"
import { auditEntryMeta, TONE_TEXT } from "@/lib/audit"
import { navigate } from "@/lib/router"
import type { AuditEntry } from "@/types"

/*
 * One activity entry: what happened in a sentence, who did it (from the
 * snapshot the relay took then, refined by what is still enrolled), what
 * it touched with links into those inspectors, and the raw payload.
 */
export default function ActivityInspector({ id }: InspectorContentProps) {
  const { sessions, controllers, devices, grants } = useAdminData()
  const { entries } = useActivityLog()
  const { entry, pending, failed } = useAuditEntry(id, entries)
  const ctx = useMemo(() => actorContext(sessions, controllers, devices, grants), [sessions, controllers, devices, grants])
  if (pending) return <InspectorSkeleton />
  if (!entry && failed)
    return <InspectorMissing title="Could not load this entry" description="The relay did not answer with its history." />
  if (!entry)
    return (
      <InspectorMissing
        title="Not in the relay’s history"
        description="The relay keeps a limited history and clears the oldest entries."
      />
    )
  return <EntryView entry={entry} ctx={ctx} />
}

function EntryView({ entry, ctx }: { entry: AuditEntry; ctx: ReturnType<typeof actorContext> }) {
  const [filters, setFilters] = useActivityFilters()
  const nowMs = useNow()
  const meta = auditEntryMeta(entry)
  const actor = describeActor(entry, ctx)
  const detail = entryDetail(entry)

  const deviceId = entryDeviceId(entry)
  const device = deviceId ? ctx.devices.get(deviceId) : undefined
  const controllerId = entryControllerId(entry)
  const controller = controllerId ? ctx.controllers.get(controllerId) : undefined
  const grantId = entryGrantId(entry)
  const grant = grantId ? ctx.grants.get(grantId) : undefined

  const links: ReactNode[] = []
  if (device)
    links.push(
      <InspectLink key="device" onClick={() => navigate({ page: "devices", id: device.id })}>
        Inspect device
      </InspectLink>
    )
  if (controller)
    links.push(
      <InspectLink key="controller" onClick={() => navigate({ page: "controllers", id: controller.id })}>
        Inspect controller
      </InspectLink>
    )
  if (grant)
    links.push(
      <InspectLink key="guest" onClick={() => navigate({ page: "guests", id: grant.id })}>
        Inspect guest
      </InspectLink>
    )

  const who = actor && actor.kind && actor.kind !== "system" ? actorWho(actor) : null
  const payload = detail ? JSON.stringify(detail, null, 2) : entry.detail || ""
  const exact = new Date(entry.ts * 1000).toLocaleString(undefined, {
    weekday: "short",
    month: "short",
    day: "numeric",
    year: new Date(entry.ts * 1000).getFullYear() === new Date(nowMs).getFullYear() ? undefined : "numeric",
    hour: "numeric",
    minute: "2-digit",
    second: "2-digit",
  })
  const ago = compactAgo(entry.ts, nowMs)

  return (
    <>
      <InspectorHeader
        leading={
          <RowTile className="size-11 rounded-xl [&>svg]:size-5">
            <meta.icon className={TONE_TEXT[meta.tone]} />
          </RowTile>
        }
        title={meta.label}
        subtitle={
          <time dateTime={new Date(entry.ts * 1000).toISOString()} className="truncate tabular-nums">
            {exact}
            {ago === "now" ? " · just now" : /^\d+[mhd]$/.test(ago) ? ` · ${ago} ago` : ""}
          </time>
        }
        actions={links.length ? links : undefined}
      />
      <InspectorBody>
        <p className="mb-6 text-[14px] leading-relaxed text-pretty">{summarize(entry, actor, ctx)}</p>

        <DetailGroup
          title="Who"
          action={
            who && (
              <Button
                variant="ghost"
                size="sm"
                className="-mr-2 h-7 text-muted-foreground"
                aria-pressed={filters.who === who}
                onClick={() => setFilters({ who: filters.who === who ? "all" : who })}
              >
                <ListFilterIcon />
                {filters.who === who ? "Showing only them" : "Show only them"}
              </Button>
            )
          }
        >
          <DetailRow label="Actor" wrap>{actor ? <ActorValue actor={actor} /> : entry.ip ? "Not signed in" : undefined}</DetailRow>
          {actor?.kind === "admin" && <DetailRow label="Session">{actor.live ? "Still signed in" : "Signed out"}</DetailRow>}
          {actor?.kind === "controller" && !actor.live && <DetailRow label="Controller">Removed from the relay</DetailRow>}
          <DetailRow label="Address" mono>
            {entry.ip || undefined}
          </DetailRow>
          {entry.actor_ua && (
            <DetailRow label="Browser" mono wrap>
              <span className="text-[11.5px] leading-snug text-muted-foreground">{entry.actor_ua}</span>
            </DetailRow>
          )}
        </DetailGroup>

        <DetailGroup title="What">
          {facts(entry, ctx).map((f) => (
            <DetailRow key={f.label} label={f.label} mono={f.mono} wrap>
              {f.value}
            </DetailRow>
          ))}
          <DetailRow label="Request" mono wrap>
            {entry.method ? `${entry.method} ${entry.path}` : undefined}
          </DetailRow>
          <DetailRow label="Event" mono wrap>
            {entry.event}
          </DetailRow>
          <DetailRow label="Entry" mono>
            {`#${entry.id}`}
          </DetailRow>
        </DetailGroup>

        {payload && (
          <section className="mt-6">
            <div className="mb-1 flex min-h-7 items-center justify-between gap-3">
              <h3 className="text-[12px] font-medium text-muted-foreground">Payload</h3>
              <CopyButton value={payload} label="Copy payload" size="sm" variant="ghost" className="-mr-2 h-7 text-muted-foreground">
                Copy
              </CopyButton>
            </div>
            <pre className="max-h-[28rem] overflow-auto rounded-xl bg-wash px-3.5 py-3 font-mono text-[12px] leading-relaxed whitespace-pre-wrap break-all">
              {detail ? <Json text={payload} /> : payload}
            </pre>
          </section>
        )}
      </InspectorBody>
    </>
  )
}

function InspectLink({ onClick, children }: { onClick: () => void; children: ReactNode }) {
  return (
    <Button variant="secondary" onClick={onClick}>
      {children}
      <ArrowUpRightIcon data-icon="inline-end" className="text-muted-foreground" />
    </Button>
  )
}

function ActorValue({ actor }: { actor: ActorInfo }) {
  const Icon = KIND_ICON[actor.kind] ?? KIND_ICON.admin
  const kind = ACTOR_KINDS.find((k) => k.value === actor.kind)?.label
  return (
    <>
      <Icon aria-hidden className="mr-1.5 inline size-3.5 -translate-y-px text-muted-foreground" />
      {actor.label}
      {kind && actor.kind !== "system" && <span className="text-muted-foreground"> · {kind.toLowerCase()}</span>}
    </>
  )
}

// Keys, strings and literals of formatted JSON in three quiet tones.
const TOKEN = /("(?:\\.|[^"\\])*")(\s*:)?|\b(true|false|null)\b|(-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)/g

function Json({ text }: { text: string }) {
  const parts: ReactNode[] = []
  let last = 0
  for (const m of text.matchAll(TOKEN)) {
    const at = m.index ?? 0
    if (at > last) parts.push(text.slice(last, at))
    const [whole, str, colon, literal, num] = m
    if (str && colon)
      parts.push(
        <Fragment key={at}>
          <span className="text-muted-foreground">{str}</span>
          {colon}
        </Fragment>
      )
    else if (str) parts.push(<span key={at}>{str}</span>)
    else if (literal || num) parts.push(<span key={at} className="text-brand">{whole}</span>)
    last = at + whole.length
  }
  if (last < text.length) parts.push(text.slice(last))
  return <>{parts}</>
}
