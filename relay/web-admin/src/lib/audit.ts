import type { ComponentType } from 'react'
import {
  AlertTriangle,
  Ban,
  Download,
  History,
  KeyRound,
  Link2,
  LogIn,
  LogOut,
  Package,
  Pencil,
  Plus,
  Power,
  PlugZap,
  QrCode,
  Radio,
  RefreshCw,
  ShieldCheck,
  Smartphone,
  Trash2,
  UserCheck,
  Wifi,
  WifiOff,
  type LucideProps,
} from 'lucide-react'
import { humanizeEvent } from './format'

// What each audit event is called on screen, with its tone and glyph. Shared
// by the activity feed, the overview and the detail inspectors.

export type Tone = 'online' | 'danger' | 'signal' | 'muted'

// Curated labels for every event the relay emits. Anything new falls back to
// humanizeEvent so the feed never shows a raw snake_case identifier.
export const AUDIT_META: Record<string, { label: string; tone: Tone; icon: ComponentType<LucideProps> }> = {
  admin_login_succeeded: { label: 'Admin signed in', tone: 'online', icon: LogIn },
  admin_login_failed: { label: 'Failed sign-in attempt', tone: 'danger', icon: AlertTriangle },
  admin_logout: { label: 'Admin signed out', tone: 'muted', icon: LogOut },
  admin_device_approved: { label: 'Device approved', tone: 'online', icon: ShieldCheck },
  admin_device_revoked: { label: 'Device access revoked', tone: 'danger', icon: Ban },
  admin_device_deleted: { label: 'Device deleted', tone: 'danger', icon: Trash2 },
  admin_device_update_started: { label: 'Device update started', tone: 'signal', icon: Download },
  admin_device_local_access_changed: { label: 'Local network access changed', tone: 'signal', icon: Wifi },
  admin_device_respring_requested: { label: 'SpringBoard restart requested', tone: 'muted', icon: RefreshCw },
  admin_host_update_request: { label: 'Relay update requested', tone: 'signal', icon: Download },
  admin_device_package_created: { label: 'Device package created', tone: 'signal', icon: Package },
  admin_device_package_failed: { label: 'Device package failed', tone: 'danger', icon: AlertTriangle },
  admin_device_package_download_interrupted: { label: 'Package download interrupted', tone: 'muted', icon: AlertTriangle },
  admin_enrollment_created: { label: 'Enrollment token created', tone: 'signal', icon: Plus },
  admin_enrollment_revoked: { label: 'Enrollment token revoked', tone: 'danger', icon: Ban },
  admin_enrollment_deleted: { label: 'Enrollment token deleted', tone: 'danger', icon: Trash2 },
  admin_enrollment_history_cleared: { label: 'Enrollment history cleared', tone: 'danger', icon: Trash2 },
  admin_session_revoked: { label: 'Session revoked', tone: 'danger', icon: LogOut },
  admin_other_sessions_revoked: { label: 'Other sessions revoked', tone: 'danger', icon: LogOut },
  admin_all_sessions_revoked: { label: 'All sessions revoked', tone: 'danger', icon: LogOut },
  controller_pairing_created: { label: 'Controller pairing code created', tone: 'signal', icon: QrCode },
  controller_pairing_revoked: { label: 'Controller pairing code closed', tone: 'muted', icon: Ban },
  controller_paired: { label: 'Controller paired', tone: 'online', icon: Smartphone },
  controller_access_refreshed: { label: 'Controller renewed access', tone: 'muted', icon: RefreshCw },
  controller_client_updated: { label: 'Controller profile updated', tone: 'muted', icon: Smartphone },
  controller_renamed: { label: 'Controller renamed', tone: 'muted', icon: Pencil },
  controller_permissions_changed: { label: 'Controller permissions changed', tone: 'signal', icon: ShieldCheck },
  controller_revoked: { label: 'Controller access revoked', tone: 'danger', icon: Ban },
  controller_self_revoked: { label: 'Controller revoked its access', tone: 'danger', icon: Ban },
  controller_deleted: { label: 'Controller deleted from history', tone: 'danger', icon: Trash2 },
  controller_history_cleared: { label: 'Controller history cleared', tone: 'danger', icon: Trash2 },
  device_connected: { label: 'Device connected', tone: 'online', icon: PlugZap },
  device_disconnected: { label: 'Device disconnected', tone: 'muted', icon: Power },
  device_enrollment_claimed: { label: 'Enrollment claimed', tone: 'signal', icon: KeyRound },
  device_secret_authenticated: { label: 'Device authenticated', tone: 'online', icon: ShieldCheck },
  device_auth_failed: { label: 'Device auth failed', tone: 'danger', icon: AlertTriangle },
  device_protocol_rejected: { label: 'Device rejected: protocol mismatch', tone: 'danger', icon: AlertTriangle },
  webrtc_signal_open: { label: 'Live control session', tone: 'signal', icon: Radio },
  guest_grant_created: { label: 'Guest link created', tone: 'signal', icon: Link2 },
  guest_permissions_changed: { label: 'Guest permissions changed', tone: 'signal', icon: ShieldCheck },
  guest_access_revoked: { label: 'Guest access revoked', tone: 'danger', icon: Ban },
  guest_grant_deleted: { label: 'Guest link deleted', tone: 'danger', icon: Trash2 },
  guest_invitation_claimed: { label: 'Guest joined', tone: 'online', icon: UserCheck },
  guest_session_ended: { label: 'Guest left', tone: 'muted', icon: LogOut },
  guest_history_retention_applied: { label: 'Old guest links auto-cleared', tone: 'muted', icon: History },
  history_retention_applied: { label: 'Old history auto-cleared', tone: 'muted', icon: History },
}

// Human label for an audit event, reused by the session/controller detail lists.
export function auditLabel(event: string): string {
  return AUDIT_META[event]?.label ?? humanizeEvent(event)
}

/**
 * The label of one entry, where its detail makes it more exact than the
 * event's own ("Local access set to relay only" rather than "changed").
 */
export function auditEntryMeta(e: { event: string; detail?: string }): { label: string; tone: Tone; icon: ComponentType<LucideProps> } {
  const meta = auditMeta(e.event)
  if (e.event === 'admin_device_local_access_changed' && e.detail) {
    if (e.detail.includes('"relay-only"')) return { ...meta, label: 'Device set to relay only', icon: WifiOff }
    if (e.detail.includes('"lan"')) return { ...meta, label: 'Local network access allowed' }
  }
  if (e.event === 'admin_host_update_request' && e.detail) {
    // The relay records the updater path ("/check"); accept it without the slash too.
    const action = /"action":\s*"\/?(\w+)"/.exec(e.detail)?.[1]
    if (action === 'check') return { ...meta, label: 'Checked for a relay update', tone: 'muted' }
    if (action === 'install') return { ...meta, label: 'Relay update started' }
    if (action === 'policy') return { ...meta, label: 'Relay update policy changed', tone: 'muted', icon: Pencil }
  }
  return meta
}

/** The tone and glyph of an event; unknown events read as quiet. */
export function auditMeta(event: string): { label: string; tone: Tone; icon: ComponentType<LucideProps> } {
  return AUDIT_META[event] ?? { label: humanizeEvent(event), tone: 'muted', icon: History }
}

/** The text color of each tone, for an event's glyph. */
export const TONE_TEXT: Record<Tone, string> = {
  online: 'text-positive',
  danger: 'text-destructive',
  signal: 'text-brand',
  muted: 'text-muted-foreground',
}
