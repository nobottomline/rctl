// Invented relay state for `npm run dev:fixtures`. Every name, address and
// identifier here is made up. This module runs inside the Vite dev server only;
// nothing under dev/ is imported by src/, so it never reaches the production
// bundle.

import type {
  AuditEntry,
  Controller,
  ControllerScope,
  Device,
  EnrollmentSummary,
  HostUpdateStatus,
  RelayStatus,
  Session,
} from '../src/types'
import type { GuestGrant } from '../src/lib/guestAccess'
import type { GuestPermission } from '../src/lib/guestPermissions.generated'

// Deterministic randomness so every run shows the same relay.
function mulberry32(seed: number) {
  let a = seed >>> 0
  return () => {
    a = (a + 0x6d2b79f5) >>> 0
    let t = a
    t = Math.imul(t ^ (t >>> 15), t | 1)
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61)
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296
  }
}

const rand = mulberry32(0x5eed)
const pick = <T,>(items: readonly T[]): T => items[Math.floor(rand() * items.length)]
const hex = (n: number) => Array.from({ length: n }, () => Math.floor(rand() * 16).toString(16)).join('')
const uuid = () => `${hex(8)}-${hex(4)}-4${hex(3)}-${pick(['8', '9', 'a', 'b'])}${hex(3)}-${hex(12)}`
export const token = (prefix: string) => `${prefix}_${hex(16)}`

const MIN = 60
const HOUR = 3600
const DAY = 86400

/**
 * ADMIN_FIXTURE_RELAY_ADMIN=1: a relay that supports relay administration
 * from a phone (controller.relay_admin_v1), with a phone holding it and
 * the activity it took. Off by default, as on the current relay, which
 * rejects the scope.
 */
export const RELAY_ADMIN = process.env.ADMIN_FIXTURE_RELAY_ADMIN === '1'


export interface FixtureDevice extends Device {
  local_access: boolean
  info: {
    model: string
    model_id: string
    ios: string
    build: string
  }
}

export interface FixtureState {
  startedAt: number
  devices: FixtureDevice[]
  controllers: Controller[]
  sessions: Session[]
  enrollments: EnrollmentSummary[]
  grants: GuestGrant[]
  audit: AuditEntry[]
  hostUpdates: HostUpdateStatus
  updateJobs: Map<string, { job_id: string; started: number; from: string; to: string; fail?: boolean; vanish?: boolean }>
  /** Guest disconnects report as unconfirmed (/__fixture/unconfirmed). */
  unconfirmed?: boolean
}

const BASE_FEATURES = [
  'device.info',
  'device.diagnostics',
  'device.orientation',
  'device.brightness',
  'input.pointer',
  'input.text',
  'screen.snapshot',
  'audio.playback',
  'audio.microphone',
  'camera.live',
  'camera.snapshot',
  'media.browse',
  'media.preview',
  'system.respring',
  'system.inventory',
]

export const RELAY_VERSION = '0.4.5'
export const DEVICE_TARGET = '0.4.5'
export const ROOTLESS_TARGET = '0.4.5'

function device(
  now: number,
  partial: Partial<FixtureDevice> & Pick<FixtureDevice, 'name' | 'status' | 'online' | 'info'>,
  opts: { rootless?: boolean; localPolicy?: boolean; guestOps?: boolean; age: number; seen?: number },
): FixtureDevice {
  const features = [...BASE_FEATURES]
  if (partial.status !== 'revoked') features.push('update.transactional')
  if (opts.rootless) features.push('update.transactional.rootless')
  if (opts.localPolicy !== false) features.push('network.local_access_policy')
  // Guest links: every current device; one older build takes only the basic set.
  if (opts.localPolicy !== false) features.push('guest.scoped_sessions_v1')
  if (opts.localPolicy !== false && opts.guestOps !== false) features.push('guest.operations_v1')
  const created = now - opts.age
  const seen = opts.seen === undefined ? now - 20 : now - opts.seen
  return {
    id: uuid(),
    created_at: created,
    updated_at: seen,
    last_seen_at: seen,
    approved_at: partial.status === 'pending' ? undefined : created + 4 * MIN,
    daemon_version: '0.4.5',
    package_version: '0.4.5',
    browser_version: '0.4.5',
    protocol_major: 1,
    protocol_minor: 1,
    features,
    compatible: true,
    update_available: false,
    local_access: true,
    ...partial,
  }
}

/** A device that just installed a package or used a token: online, waiting for approval. */
export function arrivingDevice(now: number, name: string, rootless: boolean): FixtureDevice {
  return device(
    now,
    {
      name,
      status: 'pending',
      online: true,
      info: { model: 'iPad (9th generation)', model_id: 'iPad12,1', ios: '15.8', build: '19H370' },
    },
    { rootless, age: 0, seen: 0 },
  )
}

function buildDevices(now: number): FixtureDevice[] {
  return [
    device(
      now,
      {
        name: 'Studio iPad',
        status: 'approved',
        online: true,
        package_version: '0.4.3',
        daemon_version: '0.4.3',
        update_available: true,
        info: { model: 'iPad Pro (11-inch)', model_id: 'iPad8,1', ios: '14.8', build: '18H17' },
      },
      { age: 74 * DAY, seen: 12 },
    ),
    device(
      now,
      {
        name: 'Kitchen iPhone',
        status: 'approved',
        online: true,
        info: { model: 'iPhone 12 mini', model_id: 'iPhone13,1', ios: '16.6', build: '20G75' },
      },
      { rootless: true, age: 41 * DAY, seen: 4 },
    ),
    device(
      now,
      {
        name: 'Hallway Display',
        status: 'approved',
        online: true,
        local_access: false,
        info: { model: 'iPad (6th generation)', model_id: 'iPad7,5', ios: '14.4', build: '18D52' },
      },
      { age: 120 * DAY, seen: 30, guestOps: false },
    ),
    device(
      now,
      {
        name: 'Workshop iPad mini',
        status: 'approved',
        online: false,
        info: { model: 'iPad mini (5th generation)', model_id: 'iPad11,1', ios: '14.2', build: '18B92' },
      },
      { age: 200 * DAY, seen: 3 * DAY + 2 * HOUR },
    ),
    device(
      now,
      {
        name: 'Spare iPhone SE',
        status: 'pending',
        online: true,
        info: { model: 'iPhone SE (2nd generation)', model_id: 'iPhone12,8', ios: '15.7', build: '19H12' },
      },
      { rootless: true, age: 18 * MIN, seen: 40 },
    ),
    device(
      now,
      {
        name: 'Garage iPhone 8',
        status: 'approved',
        online: true,
        package_version: '0.3.9',
        daemon_version: '0.3.9',
        protocol_major: 2,
        protocol_minor: 0,
        compatible: false,
        compatibility_error: 'protocol_major_unsupported',
        info: { model: 'iPhone 8', model_id: 'iPhone10,1', ios: '14.3', build: '18C66' },
      },
      { age: 300 * DAY, seen: 90, localPolicy: false },
    ),
    device(
      now,
      {
        name: 'Loaner iPad Air',
        status: 'revoked',
        online: false,
        revoked_at: now - 9 * DAY,
        info: { model: 'iPad Air (3rd generation)', model_id: 'iPad11,3', ios: '14.6', build: '18F72' },
      },
      { age: 160 * DAY, seen: 9 * DAY },
    ),
    device(
      now,
      {
        name: 'Reading nook iPad Pro 12.9-inch on the second-floor landing by the window',
        status: 'approved',
        online: false,
        daemon_version: '',
        package_version: '',
        browser_version: '',
        features: [],
        legacy_protocol: true,
        info: { model: 'iPad Pro (12.9-inch)', model_id: 'iPad6,7', ios: '14.0', build: '18A373' },
      },
      { age: 400 * DAY, seen: 27 * DAY },
    ),
  ]
}

const ALL_SCOPES: ControllerScope[] = [
  'screen.view',
  'device.control',
  'audio.listen',
  'microphone.talk',
  'camera',
  'files.read',
  'files.write',
  'terminal',
  'device.update',
  'system.destructive',
]
const EVERYDAY: ControllerScope[] = ALL_SCOPES.slice(0, 7)

function buildControllers(now: number): Controller[] {
  return [
    {
      id: token('ctl'),
      name: "Ilsa's iPhone",
      platform: 'ios',
      status: 'active',
      scopes: RELAY_ADMIN ? [...ALL_SCOPES, 'relay.admin'] : [...ALL_SCOPES],
      authorization_revision: 3,
      created_at: now - 63 * DAY,
      last_seen_at: now - 25,
      presence: 'online',
      heartbeat_at: now - 25,
      open_sessions: 1,
      key_fingerprint: `SHA256:${hex(43)}`,
      paired_ip: '192.0.2.41',
      last_ip: '198.51.100.23',
      client: {
        schema_version: 1,
        protocol_major: 1,
        protocol_minor: 1,
        install_channel: 'testflight',
        capabilities: ['webrtc.video', 'webrtc.audio', 'input.pointer', 'files'],
        model: 'iPhone16,1',
        model_name: 'iPhone 15 Pro',
        idiom: 'phone',
        system_name: 'iOS',
        system_version: '18.2',
        app_version: '1.6.0',
        app_build: '214',
        bundle_id: 'dev.rctl.controller',
        device_name: "Ilsa's iPhone",
        locale: 'en_GB',
        timezone: 'Europe/Lisbon',
        screen: '1179x2556@3x',
        cpu_count: 6,
        memory_bytes: 8 * 1024 ** 3,
        disk_bytes: 256 * 1024 ** 3,
      },
      client_updated_at: now - 6 * DAY,
      telemetry: {
        battery_level: 64,
        battery_state: 'unplugged',
        low_power: false,
        thermal: 'nominal',
        network: 'cellular',
        network_expensive: true,
        lan_ip: '10.0.0.24',
        disk_free_bytes: 91 * 1024 ** 3,
        memory_available_bytes: 2.4 * 1024 ** 3,
        uptime_seconds: 4 * DAY + 3 * HOUR,
      },
      telemetry_updated_at: now - 25,
    },
    {
      id: token('ctl'),
      name: "Tomas's iPad",
      platform: 'ios',
      status: 'active',
      scopes: EVERYDAY,
      authorization_revision: 1,
      created_at: now - 22 * DAY,
      last_seen_at: now - 5 * HOUR,
      presence: 'offline',
      heartbeat_at: now - 5 * HOUR,
      open_sessions: 0,
      key_fingerprint: `SHA256:${hex(43)}`,
      paired_ip: '192.0.2.77',
      last_ip: '192.0.2.77',
      client: {
        model: 'iPad14,3',
        model_name: 'iPad Pro (11-inch, 4th generation)',
        idiom: 'pad',
        system_name: 'iPadOS',
        system_version: '17.7',
        app_version: '1.5.2',
        app_build: '198',
        install_channel: 'appstore',
      },
      client_updated_at: now - 20 * DAY,
      telemetry: { battery_level: 100, battery_state: 'full', network: 'wifi', thermal: 'nominal' },
      telemetry_updated_at: now - 5 * HOUR,
    },
    {
      id: token('ctl'),
      name: 'Workshop Pixel',
      platform: 'android',
      status: 'active',
      scopes: ['screen.view', 'device.control'],
      authorization_revision: 2,
      created_at: now - 9 * DAY,
      last_seen_at: now - 2 * DAY,
      presence: 'unknown',
      open_sessions: 0,
      key_fingerprint: `SHA256:${hex(43)}`,
      paired_ip: '203.0.113.9',
      last_ip: '203.0.113.14',
    },
    {
      id: token('ctl'),
      name: "Noor's iPhone",
      platform: 'ios',
      status: 'active',
      scopes: [...EVERYDAY, 'terminal'],
      authorization_revision: 4,
      created_at: now - 140 * DAY,
      last_seen_at: now - 3 * MIN,
      presence: 'online',
      heartbeat_at: now - 40,
      open_sessions: 2,
      key_fingerprint: `SHA256:${hex(43)}`,
      paired_ip: '192.0.2.18',
      last_ip: '198.51.100.140',
      client: {
        model: 'iPhone14,5',
        model_name: 'iPhone 13',
        idiom: 'phone',
        system_name: 'iOS',
        system_version: '18.1',
        app_version: '1.6.0',
        app_build: '214',
        install_channel: 'appstore',
      },
      telemetry: { battery_level: 18, battery_state: 'unplugged', low_power: true, network: 'wifi', thermal: 'fair' },
      telemetry_updated_at: now - 40,
    },
    {
      id: token('ctl'),
      name: 'Old test phone',
      platform: 'ios',
      status: 'revoked',
      scopes: ['screen.view'],
      authorization_revision: 1,
      created_at: now - 210 * DAY,
      last_seen_at: now - 60 * DAY,
      revoked_at: now - 58 * DAY,
      presence: 'offline',
      open_sessions: 0,
    },
  ]
}

const UA = {
  macSafari:
    'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.2 Safari/605.1.15',
  ipadSafari:
    'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Safari/605.1.15',
  winFirefox: 'Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:133.0) Gecko/20100101 Firefox/133.0',
  linuxChrome:
    'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36',
}

function buildSessions(now: number): Session[] {
  return [
    {
      id: hex(32),
      current: false,
      created_at: now - 6 * DAY,
      expires_at: now + 24 * DAY,
      last_seen_at: now - 2 * HOUR,
      ip: '198.51.100.23',
      user_agent: UA.ipadSafari,
      touch_points: 5,
    },
    {
      id: hex(32),
      current: false,
      created_at: now - 13 * DAY,
      expires_at: now + 17 * DAY,
      last_seen_at: now - 4 * DAY,
      ip: '203.0.113.50',
      user_agent: UA.winFirefox,
      touch_points: 0,
    },
    {
      id: hex(32),
      current: false,
      created_at: now - 2 * DAY,
      expires_at: now + 28 * DAY,
      last_seen_at: now - 9 * HOUR,
      ip: '192.0.2.10',
      user_agent: UA.linuxChrome,
      client_hints: '"Brave";v="131", "Chromium";v="131", "Not_A Brand";v="24"',
      touch_points: 0,
    },
  ]
}

function buildEnrollments(now: number): EnrollmentSummary[] {
  return [
    { id: token('enr'), label: 'Guest room iPad', status: 'active', created_at: now - 2 * HOUR, expires_at: now + 22 * HOUR },
    { id: token('enr'), label: 'Spare iPhone SE', status: 'used', created_at: now - 30 * MIN, expires_at: now + 23 * HOUR, used_at: now - 18 * MIN },
    { id: token('enr'), label: '', status: 'active', created_at: now - 3 * DAY, expires_at: 4102444800 },
    { id: token('enr'), label: 'Kitchen iPhone', status: 'used', created_at: now - 41 * DAY, expires_at: now - 40 * DAY, used_at: now - 41 * DAY + 600 },
    { id: token('enr'), label: 'Office spare', status: 'expired', created_at: now - 12 * DAY, expires_at: now - 11 * DAY },
    { id: token('enr'), label: 'Shared by mistake', status: 'revoked', created_at: now - 5 * DAY, expires_at: now + 2 * DAY, revoked_at: now - 5 * DAY + 120 },
  ]
}

function buildGrants(now: number, devices: FixtureDevice[]): GuestGrant[] {
  const [studio, kitchen, hallway] = devices
  const grant = (
    d: FixtureDevice,
    label: string,
    status: GuestGrant['status'],
    permissions: GuestPermission[],
    created: number,
    expires: number,
    connections = 0,
    allow_direct = false,
  ): GuestGrant => ({
    id: token('gst'),
    device_id: d.id,
    device_name: d.name,
    label,
    permissions,
    authorization_revision: 1,
    created_at: now - created,
    expires_at: now + expires,
    claim_deadline: now - created + 15 * MIN,
    status,
    connections,
    allow_direct,
  })
  return [
    grant(studio, 'Help with photo import', 'active', ['screen.view', 'input.touch', 'input.keyboard', 'screen.snapshot'], 25 * MIN, 35 * MIN, 1),
    grant(kitchen, 'Recipe app check', 'invited', ['screen.view'], 4 * MIN, 56 * MIN),
    grant(hallway, 'Calendar setup', 'expired', ['screen.view', 'input.touch'], 3 * DAY, -3 * DAY + HOUR),
    grant(studio, 'Support call', 'revoked', ['screen.view', 'input.touch', 'input.keyboard', 'input.button.home'], 6 * DAY, -6 * DAY + 2 * HOUR, 0, true),
    grant(kitchen, 'Weekend house-sitter', 'ended', ['screen.view', 'input.touch'], 9 * DAY, -8 * DAY),
  ]
}

function buildAudit(now: number, s: Omit<FixtureState, 'audit' | 'hostUpdates' | 'updateJobs' | 'startedAt'>): AuditEntry[] {
  const out: Omit<AuditEntry, 'id'>[] = []
  const admins = s.sessions
  const activeControllers = s.controllers.filter((c) => c.status === 'active')
  const named = s.devices.filter((d) => d.status === 'approved')
  const ips = ['198.51.100.23', '203.0.113.50', '192.0.2.10', '192.0.2.41', '203.0.113.9']

  const admin = (ts: number, event: string, detail?: Record<string, unknown>, path = '/api/admin') => {
    const session = pick(admins)
    out.push({
      ts,
      event,
      ip: session.ip,
      session_id: session.id,
      method: 'POST',
      path,
      detail: detail ? JSON.stringify(detail) : undefined,
      actor_kind: 'admin',
      actor_id: session.id,
      actor_ua: session.user_agent,
      actor_hints: session.client_hints,
      actor_touch: session.touch_points,
    })
  }
  const controller = (ts: number, event: string, detail?: Record<string, unknown>) => {
    const c = pick(activeControllers)
    out.push({
      ts,
      event,
      ip: c.last_ip || pick(ips),
      method: 'POST',
      path: '/api/controller',
      detail: JSON.stringify({ controller_id: c.id, controller_name: c.name, ...detail }),
      actor_kind: 'controller',
      actor_id: c.id,
      actor_label: c.name,
    })
  }
  const deviceEvent = (ts: number, event: string) => {
    const d = pick(named)
    out.push({
      ts,
      event,
      ip: pick(ips),
      method: 'GET',
      path: '/device',
      detail: JSON.stringify({ device_id: d.id, name: d.name }),
      actor_kind: 'device',
      actor_id: d.id,
      actor_label: d.name,
    })
  }

  for (let i = 0; i < 340; i++) {
    // Denser in the recent past, thinning out over a month.
    const ts = Math.floor(now - Math.pow(rand(), 2.2) * 30 * DAY)
    const r = rand()
    if (r < 0.28) deviceEvent(ts, rand() < 0.5 ? 'device_connected' : 'device_disconnected')
    else if (r < 0.4) controller(ts, 'webrtc_signal_open', { device_id: pick(named).id })
    else if (r < 0.48) controller(ts, 'controller_access_refreshed')
    else if (r < 0.56) admin(ts, 'admin_login_succeeded', undefined, '/api/admin/login')
    else if (r < 0.6)
      out.push({ ts, event: 'admin_login_failed', ip: pick(ips), method: 'POST', path: '/api/admin/login' })
    else if (r < 0.64) admin(ts, 'admin_logout', undefined, '/api/admin/logout')
    else if (r < 0.68) admin(ts, 'admin_enrollment_created', { enrollment_id: token('enr'), label: pick(['Guest room iPad', 'Office spare', '']) })
    else if (r < 0.71) {
      const d = pick(named)
      admin(ts, 'admin_device_update_started', { device_id: d.id, target: DEVICE_TARGET })
    } else if (r < 0.74) controller(ts, 'controller_client_updated')
    else if (r < 0.77) admin(ts, 'guest_grant_created', { grant_id: token('gst'), device_id: pick(named).id })
    else if (r < 0.8) admin(ts, 'guest_access_revoked', { grant_id: token('gst') })
    else if (r < 0.83)
      out.push({ ts, event: 'device_auth_failed', ip: pick(ips), method: 'GET', path: '/device', detail: JSON.stringify({ reason: 'unknown_device' }) })
    else if (r < 0.86) admin(ts, 'admin_device_approved', { device_id: pick(named).id })
    else if (r < 0.88) admin(ts, 'controller_pairing_created', { pairing_id: token('pair') })
    else if (r < 0.9) controller(ts, 'controller_paired')
    else if (r < 0.92) admin(ts, 'controller_permissions_changed', { controller_id: pick(activeControllers).id, revision: 2 })
    else if (r < 0.94) admin(ts, 'admin_session_revoked', { session_id: hex(32) })
    else if (r < 0.96)
      out.push({
        ts,
        event: 'history_retention_applied',
        ip: '',
        method: '',
        path: '',
        detail: JSON.stringify({ controllers: Math.floor(rand() * 3), enrollments: Math.floor(rand() * 5) }),
        actor_kind: 'system',
        actor_id: 'system',
      })
    else if (r < 0.97) admin(ts, 'admin_host_update_request', { action: pick(['check', 'install']) })
    else if (r < 0.98) {
      // Administered from a phone with relay.admin: the admin event carries
      // the controller as its actor. Without that scenario, an approval.
      const d = pick(named)
      const c = activeControllers[0]
      const event = rand() < 0.5 ? 'admin_device_local_access_changed' : 'admin_device_respring_requested'
      const mode = pick(['lan', 'relay-only'])
      if (!RELAY_ADMIN) admin(ts, 'admin_device_approved', { device_id: d.id })
      else
        out.push({
          ts,
          event,
          ip: c.last_ip || pick(ips),
          method: 'POST',
          path: '/api/controller/admin',
          detail: JSON.stringify({ device_id: d.id, mode }),
          actor_kind: 'controller',
          actor_id: c.id,
          actor_label: c.name,
        })
    }
    else
      out.push({
        ts,
        event: 'device_protocol_rejected',
        ip: pick(ips),
        method: 'GET',
        path: '/device',
        detail: JSON.stringify({ protocol_major: 2 }),
        actor_kind: 'device',
        actor_id: s.devices[5].id,
        actor_label: s.devices[5].name,
      })
  }
  // Events and actors added after the loop above, so its sequence (and the
  // rows other screens show) stays as it was: guests acting for themselves,
  // a phone with relay.admin administering, the relay clearing guest links,
  // and a controller deleted since (its snapshot keeps the name).
  const [g0, g1, , g3, g4] = s.grants
  const phone = activeControllers[0]
  const byPhone = (ts: number, event: string, detail: Record<string, unknown>, path: string) =>
    out.push({
      ts,
      event,
      ip: phone.last_ip || ips[0],
      method: 'POST',
      path,
      detail: JSON.stringify(detail),
      actor_kind: 'controller',
      actor_id: phone.id,
      actor_label: phone.name,
    })
  const guest = (ts: number, event: string, g: GuestGrant, extra: Record<string, unknown> = {}) =>
    out.push({
      ts,
      event,
      ip: pick(ips),
      method: 'POST',
      path: '/api/guest',
      detail: JSON.stringify({ grant_id: g.id, ...extra }),
      actor_kind: 'guest',
      actor_id: token('gss'),
      actor_label: event === 'guest_invitation_claimed' ? 'Guest' : g.label,
    })
  admin(now - 26 * MIN, 'guest_grant_created', { grant_id: g0.id, permissions: g0.permissions, expires_at: g0.expires_at, allow_direct: g0.allow_direct }, '/api/admin/guest-grants')
  guest(now - 24 * MIN, 'guest_invitation_claimed', g0)
  guest(now - 23 * MIN, 'webrtc_signal_open', g0, { device_id: g0.device_id, session_id: token('rtc'), media: 'control' })
  admin(now - 12 * MIN, 'guest_permissions_changed', { grant_id: g0.id, permissions: g0.permissions, authorization_revision: 2 }, `/api/admin/guest-grants/${g0.id}/permissions`)
  admin(now - 5 * MIN, 'guest_grant_created', { grant_id: g1.id, permissions: g1.permissions, expires_at: g1.expires_at, allow_direct: false }, '/api/admin/guest-grants')
  guest(now - 8 * DAY - 2 * HOUR, 'guest_invitation_claimed', g4)
  guest(now - 8 * DAY, 'guest_session_ended', g4)
  admin(now - 6 * DAY + 2 * HOUR, 'guest_access_revoked', { grant_id: g3.id, all: false }, `/api/admin/guest-grants/${g3.id}/revoke`)
  admin(now - 6 * DAY + 3 * HOUR, 'guest_grant_deleted', { grant_id: token('gst') }, '/api/admin/guest-grants/delete')
  out.push({
    ts: now - 2 * DAY - 3 * HOUR,
    event: 'guest_history_retention_applied',
    ip: '',
    method: '',
    path: '',
    detail: JSON.stringify({ grants: 2 }),
    actor_kind: 'system',
    actor_id: 'relay',
  })
  if (RELAY_ADMIN) {
    byPhone(now - 41 * MIN, 'admin_device_local_access_changed', { device_id: named[0].id, mode: 'relay-only' }, `/api/controller/admin/devices/${named[0].id}/local-access`)
    byPhone(now - 3 * HOUR, 'admin_device_local_access_changed', { device_id: named[1].id, mode: 'lan' }, `/api/controller/admin/devices/${named[1].id}/local-access`)
    byPhone(now - 50 * MIN, 'admin_device_respring_requested', { device_id: named[0].id }, `/api/controller/admin/devices/${named[0].id}/respring`)
    byPhone(now - 5 * HOUR, 'admin_host_update_request', { action: '/check' }, '/api/controller/admin/host-updates/check')
    byPhone(now - 20 * HOUR, 'admin_session_revoked', { session_id: hex(32), current_revoked: false }, '/api/controller/admin/sessions/revoke')
    byPhone(now - 4 * DAY, 'admin_all_sessions_revoked', { revoked: 3 }, '/api/controller/admin/sessions/revoke-all')
    admin(now - 2 * HOUR, 'controller_permissions_changed', {
      controller_id: phone.id,
      previous_scopes: ['screen.view', 'device.control'],
      scopes: ['screen.view', 'device.control', 'relay.admin'],
      authorization_revision: 4,
    }, `/api/admin/controllers/${phone.id}/permissions`)
  }
  const goneId = token('ctl')
  out.push({
    ts: now - 15 * DAY,
    event: 'controller_paired',
    ip: ips[3],
    method: 'POST',
    path: '/api/controller/pair',
    detail: JSON.stringify({ pairing_id: token('pair'), controller_id: goneId, controller_name: 'Old work iPhone', platform: 'ios' }),
    actor_kind: 'controller',
    actor_id: goneId,
    actor_label: 'Old work iPhone',
  })
  admin(now - 9 * DAY, 'controller_deleted', { controller_id: goneId, controller_name: 'Old work iPhone', platform: 'ios' }, `/api/admin/controllers/${goneId}/delete`)

  // A long history (ADMIN_FIXTURE_AUDIT=<rows>) for the virtualized list and
  // for paging past the newest rows the console polls.
  const pad = Number(process.env.ADMIN_FIXTURE_AUDIT) || 0
  for (let i = out.length; i < pad; i++) {
    const ts = Math.floor(now - 30 * DAY - rand() * 150 * DAY)
    if (rand() < 0.6) deviceEvent(ts, rand() < 0.5 ? 'device_connected' : 'device_disconnected')
    else if (rand() < 0.5) controller(ts, 'controller_access_refreshed')
    else admin(ts, 'admin_login_succeeded', undefined, '/api/admin/login')
  }

  // A phone with relay.admin managed another controller: its events name
  // the phone as the actor ("by Ilsa's iPhone" on Tomas's iPad).
  const adminPhone = activeControllers.find((c) => c.scopes.includes('relay.admin'))
  const managed = activeControllers.find((c) => c !== adminPhone)
  if (adminPhone && managed)
    for (const [ago, event, extra] of [
      [3 * HOUR, 'controller_permissions_changed', { authorization_revision: managed.authorization_revision }],
      [26 * HOUR, 'controller_renamed', { name: managed.name }],
    ] as const)
      out.push({
        ts: now - ago,
        event,
        ip: adminPhone.last_ip || pick(ips),
        method: 'POST',
        path: '/api/controller/admin',
        detail: JSON.stringify({ controller_id: managed.id, ...extra }),
        actor_kind: 'controller',
        actor_id: adminPhone.id,
        actor_label: adminPhone.name,
      })
  out.sort((a, b) => b.ts - a.ts)
  return out.map((e, i) => ({ ...e, id: out.length - i }))
}

export function createFixtureState(): FixtureState {
  const now = Math.floor(Date.now() / 1000)
  const devices = buildDevices(now)
  const controllers = buildControllers(now)
  const sessions = buildSessions(now)
  const enrollments = buildEnrollments(now)
  const grants = buildGrants(now, devices)
  const audit = buildAudit(now, { devices, controllers, sessions, enrollments, grants })
  return {
    startedAt: now - 11 * DAY - 7 * HOUR,
    devices,
    controllers,
    sessions,
    enrollments,
    grants,
    audit,
    updateJobs: new Map(),
    hostUpdates: {
      agent_version: '0.4.5',
      installed: RELAY_VERSION,
      latest: '0.4.6',
      available: true,
      checked_at: now - 47 * MIN,
      phase: 'idle',
      policy: { automatic: false, hour_utc: 3 },
      job: { target: '0.4.5', phase: 'succeeded', started_at: now - 12 * DAY, completed_at: now - 12 * DAY + 95 },
    },
  }
}

export function relayStatus(state: FixtureState): RelayStatus {
  const now = Math.floor(Date.now() / 1000)
  return {
    version: RELAY_VERSION,
    go_version: 'go1.26.12',
    started_at: state.startedAt,
    uptime_seconds: now - state.startedAt,
    devices_total: state.devices.length,
    devices_online: state.devices.filter((d) => d.online).length,
    devices_pending: state.devices.filter((d) => d.status === 'pending').length,
    sessions: state.sessions.length,
    goroutines: 41 + Math.floor(Math.random() * 6),
    mem_alloc_bytes: 9_400_000 + Math.floor(Math.random() * 600_000),
    mem_sys_bytes: 24_100_000,
    protocol_major: 1,
    protocol_minor: 2,
    features: [
      'device.http_tunnel',
      'device.stream_tunnel',
      'device.terminal_tunnel',
      'webrtc.signaling',
      'controller.native_signaling',
      'controller.identity_v1',
      'browser.guest_sessions_v1',
      'admin.audit',
      'capability.negotiation',
      'update.orchestration',
      'package.personalization',
      ...(RELAY_ADMIN ? ['controller.relay_admin_v1'] : []),
    ],
    update_configured: true,
    update_target_version: DEVICE_TARGET,
    rootless_update_configured: true,
    rootless_update_target_version: ROOTLESS_TARGET,
    device_package_available: true,
    device_packages: [
      { architecture: 'iphoneos-arm', version: RELAY_VERSION },
      { architecture: 'iphoneos-arm64', version: RELAY_VERSION },
    ],
    device_package_version: RELAY_VERSION,
    history_retention_seconds: 30 * DAY,
  }
}

export { UA, uuid, hex }
