import { describeClient, shortId } from './format'
import type { GuestGrant } from './guestAccess'
import type { AuditActorKind, AuditEntry, Controller, Device, Session } from '../types'

// Who performed an audit event, rendered from the snapshot the relay took when
// the event was written. Live objects (a still-open session, a still-listed
// controller, a device, a guest link) refine the label; their absence never
// degrades it to a raw id.
export interface ActorInfo {
  key: string
  kind: AuditActorKind | ''
  label: string
  sub: string // secondary text: IP for admins, platform for controllers
  live: boolean
}

export interface ActorContext {
  sessions: Map<string, Session>
  controllers: Map<string, Controller>
  devices: Map<string, Device>
  grants: Map<string, GuestGrant>
}

export function actorContext(
  sessions: Session[] = [],
  controllers: Controller[] = [],
  devices: Device[] = [],
  grants: GuestGrant[] = [],
): ActorContext {
  return {
    sessions: new Map(sessions.map((s) => [s.id, s])),
    controllers: new Map(controllers.map((c) => [c.id, c])),
    devices: new Map(devices.map((d) => [d.id, d])),
    grants: new Map(grants.map((g) => [g.id, g])),
  }
}

/** The kind of actor an entry names; rows older than the snapshot fall back to the session. */
export function actorKind(e: AuditEntry): AuditActorKind | '' {
  return e.actor_kind ?? (e.session_id ? 'admin' : '')
}

// describeClient parses a User-Agent; a long history repeats a few of them.
const clients = new Map<string, string>()
function clientLabel(ua: string, hints?: string, touch?: number): string {
  const key = `${ua}\n${hints ?? ''}\n${touch ?? ''}`
  let label = clients.get(key)
  if (label === undefined) {
    label = describeClient(ua, hints, touch)
    if (clients.size > 500) clients.clear()
    clients.set(key, label)
  }
  return label
}

/** One string field of an entry's JSON detail, if it has it. */
export function detailField(e: AuditEntry, key: string): string | undefined {
  if (!e.detail || !e.detail.includes(`"${key}"`)) return undefined
  try {
    const value = (JSON.parse(e.detail) as Record<string, unknown>)[key]
    return typeof value === 'string' && value ? value : undefined
  } catch {
    return undefined
  }
}

export function describeActor(e: AuditEntry, ctx: ActorContext): ActorInfo | null {
  const kind = actorKind(e)
  const id = e.actor_id || e.session_id || ''
  if (kind === 'admin') {
    if (!id) return null
    const session = ctx.sessions.get(id)
    const ua = e.actor_ua || session?.user_agent
    // Rows older than the actor snapshot may have no browser fingerprint at all;
    // name them for what they are rather than "Unknown client".
    const label = ua ? clientLabel(ua, e.actor_hints || session?.client_hints, e.actor_touch ?? session?.touch_points) : 'Admin session'
    return { key: id, kind, label, sub: session?.ip || e.ip || '', live: !!session }
  }
  if (kind === 'controller') {
    if (!id) return null
    const controller = ctx.controllers.get(id)
    const label = controller?.name || e.actor_label || `Deleted controller ${shortId(id, 8, 0)}`
    const sub = controller ? controller.platform.toUpperCase() : e.actor_label ? 'deleted' : ''
    return { key: id, kind, label, sub, live: !!controller }
  }
  if (kind === 'guest') {
    // The actor id is the guest's session; the link it came through is the
    // grant named in the detail. Key by the link, so one guest is one actor.
    const grantId = detailField(e, 'grant_id')
    const grant = grantId ? ctx.grants.get(grantId) : undefined
    const snapshot = e.actor_label && e.actor_label !== 'Guest' ? e.actor_label : ''
    const label = grant?.label || snapshot || 'Guest'
    return { key: grantId || id || 'guest', kind, label, sub: grant?.device_name || '', live: !!grant }
  }
  if (kind === 'device') {
    if (!id) return null
    const device = ctx.devices.get(id)
    const label = device?.name || e.actor_label || detailField(e, 'name') || `Device ${shortId(id, 8, 0)}`
    return { key: id, kind, label, sub: '', live: !!device && device.status !== 'revoked' }
  }
  if (kind === 'system') return { key: 'system', kind, label: 'Relay', sub: 'automatic', live: true }
  return null
}

/**
 * How a list names who acted, in a few words: "by Kitchen iPhone" for a
 * controller (an admin action taken from a phone), "Safari · iPad" for a
 * browser admin, "Guest · Support call", a device by its name.
 */
export function actorPhrase(actor: ActorInfo): string {
  switch (actor.kind) {
    case 'controller':
      return `by ${actor.label}`
    case 'guest':
      return actor.label === 'Guest' ? 'Guest' : `Guest · ${actor.label}`
    default:
      return actor.label
  }
}

// Events that concern a controller, whether it acted or was acted upon.
export function concernsController(e: AuditEntry, controllerID: string): boolean {
  if (e.actor_kind === 'controller' && e.actor_id === controllerID) return true
  if (!e.detail) return false
  try {
    const detail = JSON.parse(e.detail) as { controller_id?: unknown }
    return detail.controller_id === controllerID
  } catch {
    return false
  }
}
