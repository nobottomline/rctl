// Shapes returned by the relay admin API.

export type DeviceStatus = 'pending' | 'approved' | 'revoked'

export type ControllerScope =
  | 'screen.view'
  | 'device.control'
  | 'audio.listen'
  | 'microphone.talk'
  | 'camera'
  | 'files.read'
  | 'files.write'
  | 'terminal'
  | 'system.destructive'
  | 'device.update'
  // Relay administration from a paired phone, on relays that advertise
  // controller.relay_admin_v1 (others reject it). Only the browser admin
  // grants or removes it; never part of a preset.
  | 'relay.admin'

export interface ControllerPairing {
  v: 1
  origin: string
  pairing_id: string
  secret: string
  expires_at: number
  protocol_major: number
  relay_id: string
}

// Facts the controller app reports about itself once after pairing and again only
// when something changes (OS/app update). Keys mirror the relay whitelist.
export interface ControllerClient {
  schema_version?: number
  protocol_major?: number
  protocol_minor?: number
  build_revision?: string
  install_channel?: string // appstore | testflight | debug | adhoc
  capabilities?: string[] // what this app build supports
  model?: string // hardware identifier, e.g. iPhone15,2
  model_name?: string // marketing name, e.g. iPhone 14 Pro
  idiom?: string // phone | pad
  system_name?: string
  system_version?: string
  os_build?: string
  app_version?: string
  app_build?: string
  bundle_id?: string
  device_name?: string
  locale?: string
  language?: string
  timezone?: string
  screen?: string
  cpu_count?: number
  memory_bytes?: number
  disk_bytes?: number
}

// Dynamic facts carried by the presence heartbeat while the app is in the foreground.
export interface ControllerTelemetry {
  battery_level?: number // percent
  battery_state?: string // unplugged | charging | full | unknown
  low_power?: boolean
  thermal?: string // nominal | fair | serious | critical
  network?: string // wifi | cellular | wired | none | unknown
  network_expensive?: boolean // hotspot / cellular
  network_constrained?: boolean // Low Data Mode
  lan_ip?: string
  disk_free_bytes?: number
  memory_available_bytes?: number
  uptime_seconds?: number
}

export interface Controller {
  id: string
  name: string
  platform: 'ios' | 'android'
  status: 'active' | 'revoked'
  scopes: ControllerScope[]
  authorization_revision?: number
  created_at: number
  last_seen_at?: number
  revoked_at?: number
  presence?: 'online' | 'offline' | 'unknown'
  heartbeat_at?: number
  open_sessions?: number
  key_fingerprint?: string
  paired_ip?: string
  last_ip?: string
  user_agent?: string
  client?: ControllerClient
  client_updated_at?: number
  telemetry?: ControllerTelemetry
  telemetry_updated_at?: number
}

export interface HostUpdateStatus {
  agent_version: string
  job?: { target: string; phase: string; error?: string; started_at: number; completed_at?: number }
  installed: string
  latest?: string
  available: boolean
  checked_at?: number
  phase: string
  target?: string
  error?: string
  policy: { automatic: boolean; hour_utc: number }
}

export interface Device {
  update_available?: boolean
  id: string
  name: string
  status: DeviceStatus
  online: boolean
  created_at: number
  updated_at: number
  last_seen_at?: number
  approved_at?: number
  revoked_at?: number
  daemon_version?: string
  package_version?: string
  browser_version?: string
  protocol_major?: number
  protocol_minor?: number
  features: string[]
  compatible: boolean
  compatibility_error?: string
  legacy_protocol?: boolean
}

export interface Session {
  id: string
  current: boolean
  expires_at: number
  created_at: number
  last_seen_at: number
  ip: string
  user_agent: string
  client_hints?: string
  touch_points?: number // navigator.maxTouchPoints; >1 means an iPad (which sends a macOS UA)
}

export interface Enrollment {
  token: string
  expires_at: string // RFC3339
  relay_url: string
}

export type EnrollmentStatus = 'active' | 'used' | 'expired' | 'revoked'

export interface EnrollmentSummary {
  id: string
  label: string
  status: EnrollmentStatus
  created_at: number
  expires_at: number
  used_at?: number
  revoked_at?: number
}

export interface CreateEnrollmentOptions {
  label?: string
  ttl_seconds?: number
}

export interface CreateDevicePackageOptions extends CreateEnrollmentOptions {
	architecture?: 'iphoneos-arm' | 'iphoneos-arm64'
  device_name: string
}

export interface LocalAccessStatus {
  enabled: boolean
  mode: 'lan' | 'relay-only'
  listen: string
  restarting: boolean
}

export interface DevicesResponse {
  devices: Device[]
}

export interface SessionsResponse {
  sessions: Session[]
}

export interface ControllersResponse {
  controllers: Controller[]
}

export interface RevokeResult {
  ok: boolean
  revoked?: number
  current_revoked?: boolean
}

// Live device info, proxied from the device's own /v1/deviceinfo endpoint.
export interface DeviceInfo {
  name?: string
  model?: string
  model_id?: string
  ios?: string
  build?: string
  battery?: string
  battery_state?: string
  brightness?: number
  cpu?: string
  memory?: string
  storage?: string
  uptime?: string
  udid?: string
  serial?: string
  imei?: string
}

// Generic grouped diagnostics from the device's /v1/diagnostics (daemon-gathered).
// The UI renders whatever categories/fields the device reports, so new data needs
// no frontend change.
export interface DiagField {
  label: string
  value: string
}
export interface DiagCategory {
  title: string
  fields: DiagField[]
}
export interface DiagnosticsResponse {
  categories: DiagCategory[]
}

export type AuditActorKind = 'admin' | 'controller' | 'guest' | 'device' | 'system'

export interface AuditEntry {
  id: number
  ts: number
  event: string
  ip: string
  session_id?: string
  method: string
  path: string
  detail?: string
  // Actor snapshot taken when the event was written, so labels survive the
  // session expiring or the controller being deleted from history.
  actor_kind?: AuditActorKind
  actor_id?: string
  actor_label?: string
  actor_ua?: string
  actor_hints?: string
  actor_touch?: number
}

export interface AuditResponse {
  audit: AuditEntry[]
}

export interface RelayStatus {
  version: string
  go_version: string
  started_at: number
  uptime_seconds: number
  devices_total: number
  devices_online: number
  devices_pending: number
  sessions: number
  goroutines: number
  mem_alloc_bytes: number
  mem_sys_bytes: number
  protocol_major: number
  protocol_minor: number
  features: string[]
  update_configured: boolean
  update_target_version?: string
  rootless_update_configured?: boolean
  rootless_update_target_version?: string
  device_package_available: boolean
  device_packages?: { architecture: 'iphoneos-arm' | 'iphoneos-arm64'; version: string }[]
  device_package_version?: string
  history_retention_seconds?: number // 0 = automatic history purge disabled
}

export interface UpdateStatus {
  job_id?: string
  phase: string
  message?: string
  from_version?: string
  to_version?: string
  terminal: boolean
  updated_at?: number
}
