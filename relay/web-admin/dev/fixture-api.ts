// A stand-in relay API for `npm run dev:fixtures`: serves /api/admin/*, the
// /proxy/devices/* endpoints the admin UI reads, and /control/devices/* from
// the invented state in fixture-data.ts. Mutations change that in-memory
// state, so flows can be walked end to end; a restart resets everything.
//
// The plugin applies to `vite serve` only and is added to the config only in
// the `fixtures` mode, so `vite build` never sees it.

import type { IncomingMessage, ServerResponse } from 'node:http'
import type { Plugin } from 'vite'
import { arrivingDevice, createFixtureState, DEVICE_TARGET, hex, relayStatus, token, type FixtureState } from './fixture-data'
import type { ControllerScope } from '../src/types'
import type { GuestPermission } from '../src/lib/guestPermissions.generated'

const COOKIE = 'rctl_fixture_session'
// Typing this secret on the sign-in screen shows the rejected state.
const REJECTED_SECRET = 'wrong'

type Handler = (ctx: Ctx) => unknown | Promise<unknown>
interface Ctx {
  req: IncomingMessage
  res: ServerResponse
  params: Record<string, string>
  query: URLSearchParams
  body: Record<string, unknown>
  state: FixtureState
  session: string | null
}

class HttpError extends Error {
  status: number
  constructor(status: number, message: string) {
    super(message)
    this.status = status
  }
}

const now = () => Math.floor(Date.now() / 1000)
// Set through /__fixture/fail?match=update-rollback.
let failNextUpdate = false
// Set through /__fixture/fail?match=update-vanish: the next device update's
// job file disappears mid-install, so the device answers idle with no last word.
let vanishNextUpdate = false
const ok = { ok: true }

function readBody(req: IncomingMessage): Promise<Record<string, unknown>> {
  return new Promise((resolve) => {
    let raw = ''
    req.on('data', (chunk) => (raw += chunk))
    req.on('end', () => {
      try {
        resolve(raw ? (JSON.parse(raw) as Record<string, unknown>) : {})
      } catch {
        resolve({})
      }
    })
  })
}

function cookie(req: IncomingMessage, name: string): string | null {
  const header = req.headers.cookie || ''
  for (const part of header.split(';')) {
    const [k, ...v] = part.trim().split('=')
    if (k === name) return decodeURIComponent(v.join('='))
  }
  return null
}

function find<T extends { id: string }>(items: T[], id: string, what: string): T {
  const item = items.find((i) => i.id === id)
  if (!item) throw new HttpError(404, `${what}_not_found`)
  return item
}

function record(state: FixtureState, ctx: Ctx, event: string, detail?: Record<string, unknown>) {
  const session = state.sessions.find((s) => s.id === ctx.session)
  const nextId = (state.audit[0]?.id ?? 0) + 1
  state.audit.unshift({
    id: nextId,
    ts: now(),
    event,
    ip: session?.ip || '127.0.0.1',
    session_id: session?.id,
    method: ctx.req.method || 'POST',
    path: (ctx.req.url || '').split('?')[0],
    detail: detail ? JSON.stringify(detail) : undefined,
    actor_kind: 'admin',
    actor_id: session?.id,
    actor_ua: session?.user_agent,
    actor_touch: session?.touch_points,
  })
}

const routes: Array<{ method: string; pattern: string; auth?: false; handler: Handler }> = []
const route = (method: string, pattern: string, handler: Handler, auth?: false) =>
  routes.push({ method, pattern, handler, auth })

function match(pattern: string, path: string): Record<string, string> | null {
  const a = pattern.split('/')
  const b = path.split('/')
  if (a.length !== b.length) return null
  const params: Record<string, string> = {}
  for (let i = 0; i < a.length; i++) {
    if (a[i].startsWith(':')) params[a[i].slice(1)] = decodeURIComponent(b[i])
    else if (a[i] !== b[i]) return null
  }
  return params
}

// ── Auth ─────────────────────────────────────────────────────────────────────

route(
  'POST',
  '/api/admin/login',
  ({ body, req, res, state }) => {
    const secret = typeof body.secret === 'string' ? body.secret : ''
    if (!secret || secret === REJECTED_SECRET) throw new HttpError(401, 'invalid_secret')
    const id = hex(32)
    const t = now()
    state.sessions.unshift({
      id,
      current: true,
      created_at: t,
      expires_at: t + 30 * 86400,
      last_seen_at: t,
      ip: '127.0.0.1',
      user_agent: String(req.headers['user-agent'] || ''),
      client_hints: req.headers['sec-ch-ua'] ? String(req.headers['sec-ch-ua']) : undefined,
      touch_points: Number(req.headers['x-rctl-touch'] || 0),
    })
    res.setHeader('Set-Cookie', `${COOKIE}=${id}; Path=/; HttpOnly; SameSite=Strict`)
    return ok
  },
  false,
)

route('POST', '/api/admin/logout', ({ res, state, session }) => {
  state.sessions = state.sessions.filter((s) => s.id !== session)
  res.setHeader('Set-Cookie', `${COOKIE}=; Path=/; Max-Age=0`)
  return ok
})

// ── Relay ────────────────────────────────────────────────────────────────────

route('GET', '/api/admin/status', ({ state }) => relayStatus(state))

route('GET', '/api/admin/updates', ({ state }) => state.hostUpdates)
route('POST', '/api/admin/updates/check', ({ state }) => {
  state.hostUpdates = { ...state.hostUpdates, checked_at: now(), phase: 'idle' }
  return state.hostUpdates
})
route('POST', '/api/admin/updates/policy', ({ state, body }) => {
  const automatic = typeof body.automatic === 'boolean' ? body.automatic : state.hostUpdates.policy.automatic
  const hour = typeof body.hour_utc === 'number' ? body.hour_utc : state.hostUpdates.policy.hour_utc
  state.hostUpdates = { ...state.hostUpdates, policy: { automatic, hour_utc: hour } }
  return state.hostUpdates
})
route('POST', '/api/admin/updates/install', ({ state, body }) => {
  const target = String(body.version || state.hostUpdates.latest || '')
  const started = now()
  state.hostUpdates = { ...state.hostUpdates, phase: 'downloading', target, job: { target, phase: 'downloading', started_at: started } }
  // Walk the phases the real updater reports, then settle on success.
  const phases = ['installing', 'succeeded'] as const
  phases.forEach((phase, i) =>
    setTimeout(() => {
      const done = phase === 'succeeded'
      state.hostUpdates = {
        ...state.hostUpdates,
        phase: done ? 'idle' : phase,
        installed: done ? target : state.hostUpdates.installed,
        available: done ? false : state.hostUpdates.available,
        job: { target, phase, started_at: started, completed_at: done ? now() : undefined },
      }
    }, 4000 * (i + 1)),
  )
  return state.hostUpdates
})

// Switches for the activity page (see fixtureApi). The relay on main
// ignores before_id, so paging is off unless ADMIN_FIXTURE_AUDIT_PAGING=1 or
// /__fixture/audit?paging=1 turns it on; `fail` makes the audit answer 500.
const auditSwitch = { paging: process.env.ADMIN_FIXTURE_AUDIT_PAGING === '1', fail: false }

route('GET', '/api/admin/audit', ({ state, query }) => {
  if (auditSwitch.fail) throw new HttpError(500, 'audit_list_failed')
  const limit = Math.max(1, Math.min(Number(query.get('limit')) || 100, 20000))
  // Optional paging: rows older than before_id (only with the switch on).
  const raw = query.get('before_id')
  if (raw && auditSwitch.paging) {
    const before = Number(raw)
    if (!Number.isSafeInteger(before) || before < 1) throw new HttpError(400, 'invalid_before_id')
    return { audit: state.audit.filter((e) => e.id < before).slice(0, limit) }
  }
  return { audit: state.audit.slice(0, limit) }
})

// ── Devices ──────────────────────────────────────────────────────────────────

// A device restarts on its new package near the end of an install: it drops
// off the relay for a few seconds, as a real one does.
const RESTART_FROM = 12
const RESTART_UNTIL = 22
function restarting(state: FixtureState, id: string): boolean {
  const job = state.updateJobs.get(id)
  if (!job || job.fail) return false
  const elapsed = now() - job.started
  return elapsed >= RESTART_FROM && elapsed < RESTART_UNTIL
}

route('GET', '/api/admin/devices', ({ state }) => ({
  devices: state.devices
    .map(({ local_access: _local, info: _info, ...d }) => (restarting(state, d.id) ? { ...d, online: false } : d))
    .sort((a, b) => b.updated_at - a.updated_at),
}))

route('POST', '/api/admin/devices/:id/approve', (ctx) => {
  const d = find(ctx.state.devices, ctx.params.id, 'device')
  if (d.status !== 'pending') throw new HttpError(409, 'device_not_pending')
  Object.assign(d, { status: 'approved', approved_at: now(), updated_at: now() })
  record(ctx.state, ctx, 'admin_device_approved', { device_id: d.id })
  return ok
})
route('POST', '/api/admin/devices/:id/revoke', (ctx) => {
  const d = find(ctx.state.devices, ctx.params.id, 'device')
  Object.assign(d, { status: 'revoked', online: false, revoked_at: now(), updated_at: now(), update_available: false })
  record(ctx.state, ctx, 'admin_device_revoked', { device_id: d.id })
  return ok
})
route('POST', '/api/admin/devices/:id/delete', (ctx) => {
  find(ctx.state.devices, ctx.params.id, 'device')
  ctx.state.devices = ctx.state.devices.filter((d) => d.id !== ctx.params.id)
  record(ctx.state, ctx, 'admin_device_deleted', { device_id: ctx.params.id })
  return ok
})
route('POST', '/api/admin/devices/:id/update', (ctx) => {
  const d = find(ctx.state.devices, ctx.params.id, 'device')
  if (!d.online) throw new HttpError(409, 'device_offline')
  const job_id = hex(32)
  // ?fail on the fixture switch makes the next job fail verification and roll back.
  ctx.state.updateJobs.set(d.id, {
    job_id,
    started: now(),
    from: d.package_version || '',
    to: DEVICE_TARGET,
    fail: failNextUpdate,
    vanish: vanishNextUpdate,
  })
  failNextUpdate = false
  vanishNextUpdate = false
  record(ctx.state, ctx, 'admin_device_update_started', { device_id: d.id, target: DEVICE_TARGET })
  ctx.res.statusCode = 202
  return { accepted: true, job_id }
})

// The device-side endpoints the admin UI reaches through the relay tunnel.
route('GET', '/proxy/devices/:id/v1/deviceinfo', ({ state, params }) => {
  const d = find(state.devices, params.id, 'device')
  if (!d.online) throw new HttpError(502, 'device_offline')
  return {
    name: d.name,
    model: d.info.model,
    model_id: d.info.model_id,
    ios: d.info.ios,
    build: d.info.build,
    battery: `${40 + (d.name.length * 7) % 60}%`,
    battery_state: 'charging',
    brightness: 0.62,
    cpu: 'arm64',
    memory: '3.0 GB',
    storage: '41.2 GB free of 64 GB',
    uptime: '6d 4h',
    udid: '00008020-000A1B2C3D4E5F60',
    serial: 'FXAMPLE0001',
  }
})
route('GET', '/proxy/devices/:id/v1/diagnostics', ({ state, params }) => {
  const d = find(state.devices, params.id, 'device')
  if (!d.online) throw new HttpError(502, 'device_offline')
  return {
    categories: [
      {
        title: 'Runtime',
        fields: [
          { label: 'Daemon', value: d.daemon_version || 'unknown' },
          { label: 'Package scheme', value: d.features.includes('update.transactional.rootless') ? 'rootless' : 'rootful' },
          { label: 'Capture', value: 'SpringBoard · H.264' },
        ],
      },
      {
        title: 'Network',
        fields: [
          { label: 'Local access', value: d.local_access ? 'LAN + relay' : 'Relay only' },
          { label: 'Relay link', value: 'connected · 38 ms' },
          { label: 'Wi-Fi', value: 'Home network' },
        ],
      },
    ],
  }
})
route('GET', '/proxy/devices/:id/v1/local_access', ({ state, params }) => {
  const d = find(state.devices, params.id, 'device')
  return { enabled: d.local_access, mode: d.local_access ? 'lan' : 'relay-only', listen: d.local_access ? '0.0.0.0:8080' : '127.0.0.1:8080', restarting: false }
})
route('POST', '/proxy/devices/:id/v1/confirmation', () => ({ token: hex(24) }))
route('POST', '/proxy/devices/:id/v1/local_access', ({ state, params, body }) => {
  const d = find(state.devices, params.id, 'device')
  d.local_access = body.enabled === true
  return { enabled: d.local_access, mode: d.local_access ? 'lan' : 'relay-only', listen: d.local_access ? '0.0.0.0:8080' : '127.0.0.1:8080', restarting: true }
})
route('POST', '/proxy/devices/:id/v1/respring', () => ok)
route('GET', '/proxy/devices/:id/v1/update_status', ({ state, params }) => {
  const d = find(state.devices, params.id, 'device')
  const job = state.updateJobs.get(d.id)
  if (!job) return { phase: 'idle', terminal: true }
  const elapsed = now() - job.started
  if (job.vanish && elapsed >= 9) {
    state.updateJobs.delete(d.id)
    return { phase: 'idle', terminal: true }
  }
  if (restarting(state, d.id)) throw new HttpError(502, 'device_offline')
  // The updater's own phases (updater/main.mm), with its messages.
  const steps: [number, string, string][] = [
    [2, 'downloading_manifest', 'Downloading signed release catalog'],
    [6, 'downloading_artifacts', `Downloading ${job.to}`],
    [12, 'installing', 'Installing verified package'],
    [26, 'verifying', 'Checking daemon, SpringBoard IPC, and relay'],
  ]
  const step = steps.find(([until]) => elapsed < until)
  if (!step && job.fail) {
    const rolling = elapsed < 29
    return {
      job_id: job.job_id,
      phase: rolling ? 'rolling_back' : 'rolled_back',
      message: rolling ? 'Verification failed; restoring the previous package' : 'Verification failed; previous package restored',
      from_version: job.from,
      to_version: job.to,
      terminal: !rolling,
      updated_at: now(),
    }
  }
  if (!step && d.package_version !== job.to) {
    Object.assign(d, { package_version: job.to, daemon_version: job.to, update_available: false })
  }
  const [, phase, message] = step ?? [0, 'complete', 'Update verified']
  return { job_id: job.job_id, phase, message, from_version: job.from, to_version: job.to, terminal: !step, updated_at: now() }
})

// ── Enrollment ───────────────────────────────────────────────────────────────

// A new token or package is "installed" a few seconds later: the device
// checks in and waits for approval, as a real one would.
const ARRIVAL_MS = 6000
function arriveLater(state: FixtureState, enrollmentId: string, name: string, rootless: boolean) {
  setTimeout(() => {
    const e = state.enrollments.find((x) => x.id === enrollmentId)
    if (!e || e.status !== 'active') return
    Object.assign(e, { status: 'used', used_at: now() })
    state.devices.push(arrivingDevice(now(), name || 'New iPad', rootless))
  }, ARRIVAL_MS)
}

route('GET', '/api/admin/enrollments', ({ state }) => ({ enrollments: state.enrollments }))
route('POST', '/api/admin/enrollments', (ctx) => {
  const ttl = Number(ctx.body.ttl_seconds) || 86400
  const t = now()
  const expires = ttl < 0 ? 4102444800 : t + ttl
  const enrollmentId = token('enr')
  ctx.state.enrollments.unshift({ id: enrollmentId, label: String(ctx.body.label || ''), status: 'active', created_at: t, expires_at: expires })
  record(ctx.state, ctx, 'admin_enrollment_created', { label: ctx.body.label || '' })
  arriveLater(ctx.state, enrollmentId, String(ctx.body.label || ''), false)
  ctx.res.statusCode = 201
  return {
    token: `${token('enr')}.${hex(40)}`,
    expires_at: new Date(expires * 1000).toISOString().replace(/\.\d+Z$/, 'Z'),
    relay_url: `ws://${ctx.req.headers.host}/device`,
  }
})
route('POST', '/api/admin/enrollments/:id/revoke', (ctx) => {
  const e = find(ctx.state.enrollments, ctx.params.id, 'enrollment')
  Object.assign(e, { status: 'revoked', revoked_at: now() })
  record(ctx.state, ctx, 'admin_enrollment_revoked', { enrollment_id: e.id })
  return ok
})
route('POST', '/api/admin/enrollments/:id/delete', (ctx) => {
  ctx.state.enrollments = ctx.state.enrollments.filter((e) => e.id !== ctx.params.id)
  record(ctx.state, ctx, 'admin_enrollment_deleted', { enrollment_id: ctx.params.id })
  return ok
})
route('POST', '/api/admin/enrollments/clear-history', (ctx) => {
  const before = ctx.state.enrollments.length
  ctx.state.enrollments = ctx.state.enrollments.filter((e) => e.status === 'active')
  const deleted = before - ctx.state.enrollments.length
  record(ctx.state, ctx, 'admin_enrollment_history_cleared', { deleted })
  return { ok: true, deleted }
})
route('POST', '/api/admin/device-package', (ctx) => {
  const name = String(ctx.body.device_name || 'device')
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, '-')
    .replace(/^-|-$/g, '')
  const arch = ctx.body.architecture === 'iphoneos-arm64' ? 'iphoneos-arm64' : 'iphoneos-arm'
  const ttl = Number(ctx.body.ttl_seconds) || 86400
  const enrollmentId = token('enr')
  ctx.state.enrollments.unshift({ id: enrollmentId, label: String(ctx.body.label || ''), status: 'active', created_at: now(), expires_at: ttl < 0 ? 4102444800 : now() + ttl })
  arriveLater(ctx.state, enrollmentId, String(ctx.body.device_name || ''), arch === 'iphoneos-arm64')
  record(ctx.state, ctx, 'admin_device_package_created', { device_name: ctx.body.device_name, architecture: arch })
  ctx.res.setHeader('Content-Type', 'application/octet-stream')
  ctx.res.setHeader('Content-Disposition', `attachment; filename="rctl-relay-${name || 'device'}-fixture_${arch}.deb"`)
  return Buffer.from('Fixture package. Not installable.\n')
})

// ── Sessions ─────────────────────────────────────────────────────────────────

route('GET', '/api/admin/sessions', ({ state, session }) => ({
  sessions: state.sessions
    .map((s) => ({ ...s, current: s.id === session, last_seen_at: s.id === session ? now() : s.last_seen_at }))
    .sort((a, b) => b.last_seen_at - a.last_seen_at),
}))
route('POST', '/api/admin/sessions/:id/revoke', (ctx) => {
  find(ctx.state.sessions, ctx.params.id, 'session')
  ctx.state.sessions = ctx.state.sessions.filter((s) => s.id !== ctx.params.id)
  record(ctx.state, ctx, 'admin_session_revoked', { session_id: ctx.params.id })
  return { ok: true, current_revoked: ctx.params.id === ctx.session }
})
route('POST', '/api/admin/sessions/revoke-others', (ctx) => {
  const revoked = ctx.state.sessions.filter((s) => s.id !== ctx.session).length
  ctx.state.sessions = ctx.state.sessions.filter((s) => s.id === ctx.session)
  record(ctx.state, ctx, 'admin_other_sessions_revoked', { revoked })
  return { ok: true, revoked }
})
route('POST', '/api/admin/sessions/revoke-all', (ctx) => {
  const revoked = ctx.state.sessions.length
  ctx.state.sessions = []
  return { ok: true, revoked, current_revoked: true }
})

// ── Controllers ──────────────────────────────────────────────────────────────

route('GET', '/api/admin/controllers', ({ state }) => ({ controllers: state.controllers }))
route('POST', '/api/admin/controller-pairings', (ctx) => {
  const ttl = Number(ctx.body.ttl_seconds) || 300
  if (ttl < 60 || ttl > 600) throw new HttpError(400, 'invalid_ttl')
  const scopes = (Array.isArray(ctx.body.scopes) ? ctx.body.scopes : []) as ControllerScope[]
  if (!scopes.length) throw new HttpError(400, 'invalid_scopes')
  const id = token('pair')
  const name = String(ctx.body.name || '').trim() || 'My controller'
  pairings.set(id, { name, scopes, expiresAt: now() + ttl })
  record(ctx.state, ctx, 'controller_pairing_created', { pairing_id: id, name, scopes })
  ctx.res.statusCode = 201
  return {
    pairing: {
      v: 1,
      origin: `http://${ctx.req.headers.host}`,
      pairing_id: id,
      secret: hex(43),
      expires_at: now() + ttl,
      protocol_major: 1,
      relay_id: RELAY_ID,
    },
  }
})
route('POST', '/api/admin/controller-pairings/:id/revoke', (ctx) => {
  const p = pairings.get(ctx.params.id)
  if (!p || p.expiresAt <= now()) throw new HttpError(404, 'pairing_not_found')
  pairings.delete(ctx.params.id)
  record(ctx.state, ctx, 'controller_pairing_revoked', { pairing_id: ctx.params.id })
  return ok
})
route('POST', '/api/admin/controllers/:id/rename', (ctx) => {
  const c = find(ctx.state.controllers, ctx.params.id, 'controller')
  const name = String(ctx.body.name || '').trim()
  if (!name) throw new HttpError(400, 'invalid_name')
  c.name = name
  record(ctx.state, ctx, 'controller_renamed', { controller_id: c.id, name })
  return { ok: true, name }
})
route('POST', '/api/admin/controllers/:id/permissions', (ctx) => {
  const c = find(ctx.state.controllers, ctx.params.id, 'controller')
  if (c.status !== 'active') throw new HttpError(409, 'controller_revoked')
  if (drift) {
    // Someone else saved first.
    drift = false
    driftPermissions(ctx.state, c)
  }
  if (Number(ctx.body.expected_revision) !== (c.authorization_revision ?? 0))
    throw new HttpError(409, 'controller_permissions_changed')
  const scopes = (Array.isArray(ctx.body.scopes) ? ctx.body.scopes : []) as ControllerScope[]
  if (!scopes.length) throw new HttpError(400, 'invalid_scopes')
  const changed = [...scopes].sort().join() !== [...c.scopes].sort().join()
  if (changed) {
    const previous = c.scopes
    c.scopes = scopes
    c.authorization_revision = (c.authorization_revision ?? 0) + 1
    c.open_sessions = 0
    record(ctx.state, ctx, 'controller_permissions_changed', {
      controller_id: c.id,
      previous_scopes: previous,
      scopes,
      authorization_revision: c.authorization_revision,
    })
  }
  return { ok: true, scopes: c.scopes, authorization_revision: c.authorization_revision, changed, disconnect_confirmed: !ctx.state.unconfirmed }
})
route('POST', '/api/admin/controllers/:id/revoke', (ctx) => {
  const c = find(ctx.state.controllers, ctx.params.id, 'controller')
  Object.assign(c, { status: 'revoked', revoked_at: now(), presence: 'offline', open_sessions: 0 })
  record(ctx.state, ctx, 'controller_revoked', { controller_id: c.id })
  return { ok: true, disconnect_confirmed: !ctx.state.unconfirmed }
})
route('POST', '/api/admin/controllers/:id/delete', (ctx) => {
  if (find(ctx.state.controllers, ctx.params.id, 'controller').status === 'active')
    throw new HttpError(409, 'controller_active')
  ctx.state.controllers = ctx.state.controllers.filter((c) => c.id !== ctx.params.id)
  record(ctx.state, ctx, 'controller_deleted', { controller_id: ctx.params.id })
  return ok
})
route('POST', '/api/admin/controllers/clear-history', (ctx) => {
  const before = ctx.state.controllers.length
  ctx.state.controllers = ctx.state.controllers.filter((c) => c.status === 'active')
  const deleted = before - ctx.state.controllers.length
  record(ctx.state, ctx, 'controller_history_cleared', { deleted })
  return { ok: true, deleted }
})

// Pairing codes issued and not yet used, revoked or claimed.
const pairings = new Map<string, { name: string; scopes: ControllerScope[]; expiresAt: number }>()
const RELAY_ID = token('relay')
// Set by /__fixture/drift: the next permission save loses a race.
let drift = false

/**
 * Someone else's save: another browser admin, or with the relay-admin
 * scenario a phone with relay administration.
 */
function driftPermissions(state: FixtureState, c: FixtureState['controllers'][number]) {
  const has = c.scopes.includes('audio.listen')
  c.scopes = has ? c.scopes.filter((s) => s !== 'audio.listen') : [...c.scopes, 'audio.listen']
  c.authorization_revision = (c.authorization_revision ?? 0) + 1
  const phone = state.controllers.find((x) => x.status === 'active' && x.scopes.includes('relay.admin') && x.id !== c.id)
  const nextId = (state.audit[0]?.id ?? 0) + 1
  state.audit.unshift({
    id: nextId,
    ts: now(),
    event: 'controller_permissions_changed',
    ip: phone?.last_ip || '198.51.100.23',
    method: 'POST',
    path: phone ? `/api/controller/admin/controllers/${c.id}/permissions` : `/api/admin/controllers/${c.id}/permissions`,
    detail: JSON.stringify({ controller_id: c.id, scopes: c.scopes, authorization_revision: c.authorization_revision }),
    ...(phone ? { actor_kind: 'controller' as const, actor_id: phone.id, actor_label: phone.name } : { actor_kind: 'admin' as const }),
  })
}

/** The newest unexpired pairing code, claimed by an invented phone. */
function claimPairing(state: FixtureState): string | null {
  const t = now()
  const open = [...pairings].filter(([, p]) => p.expiresAt > t)
  const last = open[open.length - 1]
  if (!last) return null
  const [pairingId, p] = last
  pairings.delete(pairingId)
  const id = token('ctl')
  state.controllers.push({
    id,
    name: p.name,
    platform: 'ios',
    status: 'active',
    scopes: p.scopes,
    authorization_revision: 1,
    created_at: t,
    last_seen_at: t,
    presence: 'online',
    heartbeat_at: t,
    open_sessions: 0,
    key_fingerprint: `SHA256:${hex(43)}`,
    paired_ip: '192.0.2.88',
    last_ip: '192.0.2.88',
    client: { model: 'iPhone17,3', model_name: 'iPhone 16', idiom: 'phone', system_name: 'iOS', system_version: '18.3', app_version: '1.6.0', app_build: '214' },
    client_updated_at: t,
    telemetry: { battery_level: 81, battery_state: 'unplugged', network: 'wifi', thermal: 'nominal' },
    telemetry_updated_at: t,
  })
  state.audit.unshift({
    id: (state.audit[0]?.id ?? 0) + 1,
    ts: t,
    event: 'controller_paired',
    ip: '192.0.2.88',
    method: 'POST',
    path: '/api/controller/pair',
    detail: JSON.stringify({ pairing_id: pairingId, controller_id: id, controller_name: p.name, platform: 'ios' }),
    actor_kind: 'controller',
    actor_id: id,
    actor_label: p.name,
  })
  return id
}

// ── Guest access ─────────────────────────────────────────────────────────────

route('GET', '/api/admin/guest-grants', ({ state }) => ({
  grants: state.grants,
  permissions: [...new Set(state.grants.flatMap((g) => g.permissions))],
}))
route('POST', '/api/admin/guest-grants', (ctx) => {
  const d = find(ctx.state.devices, String(ctx.body.device_id || ''), 'device')
  // The relay's own checks, in its order.
  if (d.status !== 'approved') throw new HttpError(403, 'device_not_approved')
  if (!d.online) throw new HttpError(409, 'device_offline')
  if (!d.features.includes('guest.scoped_sessions_v1')) throw new HttpError(409, 'device_guest_access_not_supported')
  const basic = ['screen.view', 'input.touch', 'input.keyboard', 'input.button.home', 'input.button.lock', 'input.button.volume', 'input.button.system_ui']
  const asked = (ctx.body.permissions || []) as string[]
  if ((!asked.includes('screen.view') || asked.some((p) => !basic.includes(p))) && !d.features.includes('guest.operations_v1'))
    throw new HttpError(409, 'device_guest_operations_not_supported')
  const id = token('gst')
  const t = now()
  const ttl = Number(ctx.body.ttl_seconds) || 3600
  ctx.state.grants.unshift({
    id,
    device_id: d.id,
    device_name: d.name,
    label: String(ctx.body.label || ''),
    permissions: (ctx.body.permissions || []) as GuestPermission[],
    authorization_revision: 1,
    expires_at: t + ttl,
    created_at: t,
    claim_deadline: t + 15 * 60,
    status: 'invited',
    connections: 0,
    allow_direct: ctx.body.allow_direct === true,
  })
  record(ctx.state, ctx, 'guest_grant_created', { grant_id: id, device_id: d.id })
  ctx.res.statusCode = 201
  return {
    id,
    invitation_url: `http://${ctx.req.headers.host}/share/${id}#${hex(43)}`,
    expires_at: t + ttl,
    claim_deadline: t + 15 * 60,
    authorization_revision: 1,
  }
})
route('POST', '/api/admin/guest-grants/:id/permissions', (ctx) => {
  const g = find(ctx.state.grants, ctx.params.id, 'guest_grant')
  if (Number(ctx.body.expected_revision) !== g.authorization_revision)
    throw new HttpError(409, 'guest_permissions_changed')
  const permissions = (ctx.body.permissions || []) as GuestPermission[]
  const changed = permissions.join() !== g.permissions.join()
  if (changed) {
    g.permissions = permissions
    g.authorization_revision += 1
    record(ctx.state, ctx, 'guest_permissions_changed', { grant_id: g.id })
  }
  return { ok: true, changed, authorization_revision: g.authorization_revision, permissions, disconnect_confirmed: !ctx.state.unconfirmed }
})
route('POST', '/api/admin/guest-grants/revoke-all', (ctx) => {
  for (const g of ctx.state.grants)
    if (g.status === 'active' || g.status === 'invited') Object.assign(g, { status: 'revoked', connections: 0 })
  record(ctx.state, ctx, 'guest_access_revoked', { all: true })
  return { ok: true, disconnect_confirmed: !ctx.state.unconfirmed }
})
route('POST', '/api/admin/guest-grants/:id/revoke', (ctx) => {
  const g = find(ctx.state.grants, ctx.params.id, 'guest_grant')
  Object.assign(g, { status: 'revoked', connections: 0, authorization_revision: g.authorization_revision + 1 })
  record(ctx.state, ctx, 'guest_access_revoked', { grant_id: g.id })
  return { ok: true, disconnect_confirmed: !ctx.state.unconfirmed }
})
route('POST', '/api/admin/guest-grants/:id/delete', (ctx) => {
  ctx.state.grants = ctx.state.grants.filter((g) => g.id !== ctx.params.id)
  record(ctx.state, ctx, 'guest_grant_deleted', { grant_id: ctx.params.id })
  return ok
})

// ── Plugin ───────────────────────────────────────────────────────────────────

const CONTROL_PAGE = `<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width">
<title>Fixture device</title>
<body style="font:15px system-ui;display:grid;place-items:center;min-height:90vh;color:#555">
<p>Fixture mode has no device to control.</p>`

/*
 * Scenarios for screenshots and edge states:
 *   ADMIN_FIXTURE_SCENARIO=empty   a relay with no devices, guests or tokens
 *   POST /__fixture/outage?on=1    every API call answers 503 until ?on=0,
 *                                  as a relay that stopped answering would
 *   /__fixture/latency?ms=4000     every answer takes about that long (no
 *                                  ms: back to 160); ADMIN_FIXTURE_LATENCY
 *                                  sets it at start
 *   ADMIN_FIXTURE_AUDIT=12000      a history that long (past what the
 *                                  console polls, so "Load older" shows)
 *   ADMIN_FIXTURE_AUDIT_PAGING=1   the audit pages with before_id (a relay
 *                                  that supports it; main ignores it)
 *   /__fixture/audit?paging=1|0    turns that on or off while running
 *   /__fixture/audit?fail=1        the audit answers 500
 *   /__fixture/audit?clear=1       the audit has no rows (until a restart)
 *   /__fixture/claim               a phone scans the newest pairing code
 *   /__fixture/drift?on=1          the next controller permission save loses
 *                                  a race: someone saved first, so it gets 409
 *   ADMIN_FIXTURE_RELAY_ADMIN=1    a relay with relay administration from a
 *                                  phone (controller.relay_admin_v1): a phone
 *                                  holding relay.admin and its activity. Off
 *                                  by default, as on the current relay
 *   /__fixture/fail-next?status=500  the next change (any POST) fails so
 *   /__fixture/fail?match=<path part>&status=409&error=<code>&times=1
 *                                  the next matching calls fail that way;
 *                                  match=update-rollback fails the next
 *                                  device update's verification;
 *                                  match=update-vanish makes its job file
 *                                  vanish mid-install (idle, no last word);
 *                                  no match clears pending failures
 *   /__fixture/unconfirmed?on=1    guest and controller revoke and permission
 *                                  changes report a disconnect the device
 *                                  did not confirm
 */
export function fixtureApi(options: { latency?: number } = {}): Plugin {
  const state = createFixtureState()
  if (process.env.ADMIN_FIXTURE_SCENARIO === 'empty') {
    state.devices = []
    state.grants = []
    state.enrollments = []
    state.audit = state.audit.filter((e) => e.actor_kind === 'admin' && e.event.startsWith('admin_log'))
  }
  let outage = false
  let failNext = 0
  const failures: { match: string; status: number; error: string; left: number }[] = []
  // Round-trip time of every API answer; /__fixture/latency?ms= changes it
  // (a slow relay, to race a poll against a sign-out or an action).
  // A fixed set of delays: the dev server never holds a request open for a
  // time taken from the request itself; a requested value snaps to the
  // nearest step at or above it (the longest step past that).
  const LATENCY_STEPS = [0, 160, 500, 1000, 1500, 2500, 4000, 6000, 10_000] as const
  const clampLatency = (ms: number) =>
    LATENCY_STEPS.find((step) => step >= ms) ?? LATENCY_STEPS[LATENCY_STEPS.length - 1]
  let latency = clampLatency(Number(process.env.ADMIN_FIXTURE_LATENCY) || options.latency || 160)
  return {
    name: 'rctl-admin-fixture-api',
    apply: 'serve',
    configureServer(server) {
      server.middlewares.use(async (req, res, next) => {
        const url = new URL(req.url || '/', 'http://fixture.invalid')
        const path = url.pathname
        if (path.startsWith('/control/devices/')) {
          res.setHeader('Content-Type', 'text/html; charset=utf-8')
          res.end(CONTROL_PAGE)
          return
        }
        if (path === '/__fixture/audit') {
          for (const key of ['paging', 'fail'] as const) {
            const v = url.searchParams.get(key)
            if (v !== null) auditSwitch[key] = v === '1'
          }
          // Forget the history (the empty log); a restart brings it back.
          if (url.searchParams.get('clear') === '1') state.audit = []
          res.end(JSON.stringify(auditSwitch))
          return
        }
        if (path === '/__fixture/fail') {
          // One-shot failures: the next `times` requests whose path contains
          // `match` answer `status` with `error`; `match=update-rollback`
          // makes the next device update fail and roll back instead.
          const match = url.searchParams.get('match') || url.searchParams.get('path') || ''
          if (match === 'update-rollback') failNextUpdate = true
          else if (match === 'update-vanish') vanishNextUpdate = true
          else if (match)
            failures.push({
              match,
              status: Number(url.searchParams.get('status')) || 500,
              error: url.searchParams.get('error') || 'fixture_failure',
              left: Number(url.searchParams.get('times')) || 1,
            })
          else failures.length = 0
          res.end(JSON.stringify({ failures: failures.length, failNextUpdate, vanishNextUpdate }))
          return
        }
        if (path === '/__fixture/latency') {
          latency = clampLatency(Number(url.searchParams.get('ms')) || 160)
          res.end(JSON.stringify({ latency }))
          return
        }
        if (path === '/__fixture/outage') {
          outage = url.searchParams.get('on') === '1'
          res.end(JSON.stringify({ outage }))
          return
        }
        if (path === '/__fixture/claim') {
          res.end(JSON.stringify({ controller_id: claimPairing(state) }))
          return
        }
        if (path === '/__fixture/drift') {
          drift = url.searchParams.get('on') !== '0'
          res.end(JSON.stringify({ drift }))
          return
        }
        if (path === '/__fixture/fail-next') {
          failNext = Number(url.searchParams.get('status')) || 500
          res.end(JSON.stringify({ failNext }))
          return
        }
        if (path === '/__fixture/unconfirmed') {
          state.unconfirmed = url.searchParams.get('on') === '1'
          res.end(JSON.stringify({ unconfirmed: state.unconfirmed }))
          return
        }
        if (!path.startsWith('/api/') && !path.startsWith('/proxy/')) return next()
        if (outage) {
          res.statusCode = 503
          res.end('{"error":"unavailable"}')
          return
        }
        const failure = failures.find((f) => f.left > 0 && path.includes(f.match))
        if (failure) {
          failure.left--
          await new Promise((r) => setTimeout(r, latency))
          res.statusCode = failure.status
          res.setHeader('Content-Type', 'application/json')
          res.end(JSON.stringify({ error: failure.error }))
          return
        }

        const method = req.method || 'GET'
        let entry: (typeof routes)[number] | undefined
        let params: Record<string, string> | null = null
        for (const r of routes) {
          if (r.method !== method) continue
          params = match(r.pattern, path)
          if (params) {
            entry = r
            break
          }
        }
        const send = (status: number, body: unknown) => {
          res.statusCode = status
          if (Buffer.isBuffer(body)) {
            res.end(body)
            return
          }
          res.setHeader('Content-Type', 'application/json')
          res.end(JSON.stringify(body))
        }
        // The session is checked as the request arrives, as the relay does;
        // the answer then takes the latency to come back. A poll sent just
        // before a sign-out still succeeds and lands after it.
        const raw = cookie(req, COOKIE)
        const session = raw && state.sessions.some((s) => s.id === raw) ? raw : null
        await new Promise((r) => setTimeout(r, latency * (0.6 + Math.random() * 0.8)))
        if (!entry || !params) return send(404, { error: 'not_found' })

        if (entry.auth !== false && !session) return send(401, { error: 'unauthorized' })
        if (failNext && method === 'POST') {
          const status = failNext
          failNext = 0
          return send(status, { error: status === 409 ? 'conflict' : 'fixture_failure' })
        }

        try {
          const body = method === 'GET' ? {} : await readBody(req)
          res.statusCode = 200
          const result = await entry.handler({ req, res, params, query: url.searchParams, body, state, session })
          send(res.statusCode, result)
        } catch (err) {
          if (err instanceof HttpError) send(err.status, { error: err.message })
          else send(500, { error: err instanceof Error ? err.message : 'fixture_error' })
        }
      })
    },
  }
}
