import type { ComponentType } from "react"
import type { LucideProps } from "lucide-react"
import { actorKind, describeActor, type ActorContext, type ActorInfo } from "@/lib/actors"
import { auditEntryMeta, type Tone } from "@/lib/audit"
import { shortId } from "@/lib/format"
import type { AuditActorKind, AuditEntry } from "@/types"

/*
 * What the activity page derives from the audit log: each entry's label,
 * actor and target worked out once per poll (the list then only reads
 * them), the facets it filters by, and the days it is grouped into.
 */

// ── Facets ──────────────────────────────────────────────────────────────────

export type EventGroup =
  | "access"
  | "devices"
  | "enrollment"
  | "controllers"
  | "guests"
  | "sessions"
  | "relay"

export const EVENT_GROUPS: { value: EventGroup; label: string }[] = [
  { value: "access", label: "Sign-ins" },
  { value: "devices", label: "Devices" },
  { value: "enrollment", label: "Enrollment" },
  { value: "controllers", label: "Controllers" },
  { value: "guests", label: "Guest access" },
  { value: "sessions", label: "Remote sessions" },
  { value: "relay", label: "Relay" },
]

export function eventGroup(event: string): EventGroup {
  if (event === "webrtc_signal_open") return "sessions"
  if (event.endsWith("retention_applied") || event === "admin_host_update_request") return "relay"
  if (event.startsWith("admin_login") || event === "admin_logout" || /^admin_.*sessions?_revoked$/.test(event))
    return "access"
  if (event.startsWith("admin_enrollment") || event.startsWith("admin_device_package") || event === "device_enrollment_claimed")
    return "enrollment"
  if (event.startsWith("admin_device_") || event.startsWith("device_")) return "devices"
  if (event.startsWith("controller_")) return "controllers"
  if (event.startsWith("guest_")) return "guests"
  return "relay"
}

/** Who acted, as a facet: everyone, a kind of actor, or one actor. */
export type Who = "all" | `kind:${AuditActorKind}` | `actor:${string}`

export const ACTOR_KINDS: { value: AuditActorKind; label: string; plural: string }[] = [
  { value: "admin", label: "Admin", plural: "Admins" },
  { value: "controller", label: "Controller", plural: "Controllers" },
  { value: "guest", label: "Guest", plural: "Guests" },
  { value: "device", label: "Device", plural: "Devices" },
  { value: "system", label: "Relay", plural: "Relay" },
]

/** The facet value for one actor. Kinds keep the keys apart. */
export const actorWho = (actor: Pick<ActorInfo, "kind" | "key">): Who => `actor:${actor.kind}:${actor.key}`

export type When = "all" | "1h" | "24h" | "7d" | "30d"

export const WHEN_OPTIONS: { value: When; label: string; seconds: number }[] = [
  { value: "all", label: "Any time", seconds: 0 },
  { value: "1h", label: "Last hour", seconds: 3600 },
  { value: "24h", label: "Last 24 hours", seconds: 86_400 },
  { value: "7d", label: "Last 7 days", seconds: 604_800 },
  { value: "30d", label: "Last 30 days", seconds: 2_592_000 },
]

export type Filters = {
  query: string
  who: Who
  what: "all" | EventGroup
  when: When
}

export const NO_FILTERS: Filters = { query: "", who: "all", what: "all", when: "all" }

export const filtersOn = (f: Filters) =>
  f.query.trim() !== "" || f.who !== "all" || f.what !== "all" || f.when !== "all"

// ── Entries ─────────────────────────────────────────────────────────────────

/** One entry as the list draws it. */
export type LogItem = {
  entry: AuditEntry
  id: string
  label: string
  tone: Tone
  icon: ComponentType<LucideProps>
  group: EventGroup
  kind: AuditActorKind | ""
  actor: ActorInfo | null
  /** What the event was about, when that is not the actor itself. */
  target: string
  /** Everything search looks at, lower-cased. */
  text: string
  /** The local calendar day, "2026-12-18". */
  day: string
}

// One parse per entry object: a poll brings new objects, so the cache
// empties itself with them.
const parsed = new WeakMap<AuditEntry, Record<string, unknown> | null>()

/** An entry's JSON detail as an object, or null when it has none or it is not JSON. */
export function entryDetail(e: AuditEntry): Record<string, unknown> | null {
  if (parsed.has(e)) return parsed.get(e) ?? null
  let value: Record<string, unknown> | null = null
  if (e.detail) {
    try {
      const raw: unknown = JSON.parse(e.detail)
      if (raw && typeof raw === "object" && !Array.isArray(raw)) value = raw as Record<string, unknown>
    } catch {
      value = null
    }
  }
  parsed.set(e, value)
  return value
}

export const str = (v: unknown): string | undefined => (typeof v === "string" && v ? v : undefined)

/** The device an entry is about: the one acted on, or the device that acted. */
export function entryDeviceId(e: AuditEntry): string | undefined {
  const d = entryDetail(e)
  return str(d?.device_id) ?? str(d?.claimed_device_id) ?? (e.actor_kind === "device" ? e.actor_id : undefined)
}

export function entryControllerId(e: AuditEntry): string | undefined {
  return str(entryDetail(e)?.controller_id) ?? (e.actor_kind === "controller" ? e.actor_id : undefined)
}

export function entryGrantId(e: AuditEntry): string | undefined {
  return str(entryDetail(e)?.grant_id)
}

/** A device's name now, or what the entry remembers, or a short id. */
export function deviceName(id: string, e: AuditEntry, ctx: ActorContext): string {
  const live = ctx.devices.get(id)?.name
  if (live) return live
  if (e.actor_kind === "device" && e.actor_id === id && e.actor_label) return e.actor_label
  return str(entryDetail(e)?.name) ?? `device ${shortId(id, 8, 0)}`
}

export function controllerName(id: string, e: AuditEntry, ctx: ActorContext): string {
  const live = ctx.controllers.get(id)?.name
  if (live) return live
  const d = entryDetail(e)
  if (str(d?.controller_name)) return str(d?.controller_name)!
  if (e.actor_kind === "controller" && e.actor_id === id && e.actor_label) return e.actor_label
  return `controller ${shortId(id, 8, 0)}`
}

export function grantName(id: string, ctx: ActorContext): string {
  const grant = ctx.grants.get(id)
  return grant?.label || "a guest link"
}

function targetOf(e: AuditEntry, actor: ActorInfo | null, ctx: ActorContext): string {
  const d = entryDetail(e)
  const device = str(d?.device_id) ?? str(d?.claimed_device_id)
  if (device && !(actor?.kind === "device" && actor.key === device)) return deviceName(device, e, ctx)
  const controller = str(d?.controller_id)
  if (controller && !(actor?.kind === "controller" && actor.key === controller)) return controllerName(controller, e, ctx)
  const grant = str(d?.grant_id)
  if (grant && actor?.kind !== "guest") {
    const g = ctx.grants.get(grant)
    if (g) return g.label ? `${g.label} · ${g.device_name}` : g.device_name
  }
  return ""
}

const dayKeys = new Map<number, string>()
/** The local calendar day of a unix time, cached per quarter hour (every time zone turns its day on one). */
function dayOf(ts: number): string {
  const bucket = Math.floor(ts / 900)
  let key = dayKeys.get(bucket)
  if (key === undefined) {
    const d = new Date(ts * 1000)
    key = `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, "0")}-${String(d.getDate()).padStart(2, "0")}`
    if (dayKeys.size > 50_000) dayKeys.clear()
    dayKeys.set(bucket, key)
  }
  return key
}

/** The values in an entry's detail (ids, modes, names), without its keys: searching "permissions" should not find every entry that has the field. */
function detailValues(e: AuditEntry): string {
  const d = entryDetail(e)
  if (!d) return e.detail ?? ""
  const out: string[] = []
  for (const v of Object.values(d)) {
    if (typeof v === "string" || typeof v === "number") out.push(String(v))
    else if (Array.isArray(v)) for (const x of v) if (typeof x === "string") out.push(x)
  }
  return out.join("\n")
}

export function toItem(entry: AuditEntry, ctx: ActorContext): LogItem {
  const meta = auditEntryMeta(entry)
  const actor = describeActor(entry, ctx)
  const target = targetOf(entry, actor, ctx)
  return {
    entry,
    id: String(entry.id),
    label: meta.label,
    tone: meta.tone,
    icon: meta.icon,
    group: eventGroup(entry.event),
    kind: actor?.kind ?? actorKind(entry),
    actor,
    target,
    text: `${meta.label}\n${actor?.label ?? ""}\n${actor?.sub ?? ""}\n${target}\n${entry.ip}\n${entry.event}\n${detailValues(entry)}`.toLowerCase(),
    day: dayOf(entry.ts),
  }
}

export function matches(item: LogItem, f: Filters, cutoff: number, q: string): boolean {
  if (f.what !== "all" && item.group !== f.what) return false
  if (f.who !== "all") {
    if (f.who.startsWith("kind:")) {
      if (`kind:${item.kind}` !== f.who) return false
    } else if (!item.actor || actorWho(item.actor) !== f.who) return false
  }
  if (cutoff && item.entry.ts < cutoff) return false
  if (q && !item.text.includes(q)) return false
  return true
}

// ── Days ────────────────────────────────────────────────────────────────────

/** "Today", "Yesterday", "Monday", "Mon, Dec 7", "Dec 7, 2025". */
export function dayLabel(day: string, nowMs: number): string {
  const [y, m, d] = day.split("-").map(Number)
  const date = new Date(y, m - 1, d)
  const today = new Date(nowMs)
  today.setHours(0, 0, 0, 0)
  const days = Math.round((today.getTime() - date.getTime()) / 86_400_000)
  if (days === 0) return "Today"
  if (days === 1) return "Yesterday"
  if (days > 1 && days < 7) return date.toLocaleDateString(undefined, { weekday: "long" })
  if (y === today.getFullYear())
    return date.toLocaleDateString(undefined, { weekday: "short", month: "short", day: "numeric" })
  return date.toLocaleDateString(undefined, { month: "short", day: "numeric", year: "numeric" })
}

const clock = new Intl.DateTimeFormat(undefined, { hour: "numeric", minute: "2-digit" })
/** The time of day of a unix time, in the reader's format. */
export const clockTime = (ts: number) => clock.format(ts * 1000)
