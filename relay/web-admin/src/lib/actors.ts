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
  const sessionMap = new Map<string, Session>()
  for (let i = 0; i < sessions.length; i++) sessionMap.set(sessions[i].id, sessions[i])
  const controllerMap = new Map<string, Controller>()
  for (let i = 0; i < controllers.length; i++) controllerMap.set(controllers[i].id, controllers[i])
  const deviceMap = new Map<string, Device>()
  for (let i = 0; i < devices.length; i++) deviceMap.set(devices[i].id, devices[i])
  const grantMap = new Map<string, GuestGrant>()
  for (let i = 0; i < grants.length; i++) grantMap.set(grants[i].id, grants[i])
  return {
    sessions: sessionMap,
    controllers: controllerMap,
    devices: deviceMap,
    grants: grantMap,
  }
}

/** The kind of actor an entry names; rows older than the snapshot fall back to the session. */
export function actorKind(e: AuditEntry): AuditActorKind | '' {
  return e.actor_kind ?? (e.session_id ? 'admin' : '')
}

const detailObjectCache = new WeakMap<AuditEntry, { detail: string; parsed: Record<string, unknown> | null }>()

function parseDetailObject(e: AuditEntry): Record<string, unknown> | null {
  const raw = e.detail
  if (!raw) return null
  const cached = detailObjectCache.get(e)
  if (cached && cached.detail === raw) return cached.parsed
  let parsed: Record<string, unknown> | null = null
  try {
    const val = JSON.parse(raw) as unknown
    if (val && typeof val === 'object' && !Array.isArray(val)) {
      parsed = val as Record<string, unknown>
    }
  } catch {
    parsed = null
  }
  detailObjectCache.set(e, { detail: raw, parsed })
  return parsed
}

/** One string field of an entry's JSON detail, if it has it. */
export function detailField(e: AuditEntry, key: string): string | undefined {
  const raw = e.detail
  if (!raw || (!raw.includes(`"${key}"`) && !raw.includes('\\u'))) return undefined
  const obj = parseDetailObject(e)
  if (!obj) return undefined
  const value = obj[key]
  return typeof value === 'string' && value ? value : undefined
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
    const label = ua ? describeClient(ua, e.actor_hints || session?.client_hints, e.actor_touch ?? session?.touch_points) : 'Admin session'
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
  const raw = e.detail
  if (!raw || (!raw.includes('controller_id') && !raw.includes('\\u'))) return false
  const obj = parseDetailObject(e)
  return obj?.controller_id === controllerID
}
