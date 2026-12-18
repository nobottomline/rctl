import type { ControllerScope, RelayStatus } from '../types'

/*
 * Controller permissions as the console names them: labels, the groups the
 * pairing form and the permission editor draw, and the two presets.
 *
 * `relay.admin` is a relay authority, not a device one. It is kept out of
 * the device list on purpose: presets are built from that list and it is
 * never part of one. Only a relay that advertises `controller.relay_admin_v1`
 * accepts it (the current relay rejects it as an unknown scope), so the
 * console offers it only then; showing it here authorizes nothing, the
 * relay decides what a controller may do.
 */

export type ScopeOption = { id: ControllerScope; label: string; elevated?: boolean }

/** The ten device scopes, in the order they are shown. */
export const SCOPE_OPTIONS: ScopeOption[] = [
  { id: 'screen.view', label: 'View screen' },
  { id: 'device.control', label: 'Control device' },
  { id: 'audio.listen', label: 'Listen to audio' },
  { id: 'microphone.talk', label: 'Use Talk' },
  { id: 'camera', label: 'Use cameras' },
  { id: 'files.read', label: 'Read files' },
  { id: 'files.write', label: 'Change files' },
  { id: 'terminal', label: 'Open terminal', elevated: true },
  { id: 'device.update', label: 'Update device', elevated: true },
  { id: 'system.destructive', label: 'Destructive actions', elevated: true },
]

/** The device scopes in groups, as the editors lay them out. */
export const SCOPE_GROUPS: { title: string; scopes: ScopeOption[] }[] = [
  { title: 'Screen and input', scopes: pick('screen.view', 'device.control') },
  { title: 'Sound and camera', scopes: pick('audio.listen', 'microphone.talk', 'camera') },
  { title: 'Files', scopes: pick('files.read', 'files.write') },
  { title: 'System', scopes: pick('terminal', 'device.update', 'system.destructive') },
]

function pick(...ids: ControllerScope[]): ScopeOption[] {
  return ids.map((id) => SCOPE_OPTIONS.find((s) => s.id === id)!)
}

export const RELAY_ADMIN_SCOPE = {
  id: 'relay.admin' as ControllerScope,
  label: 'Administer relay',
  warning:
    'Lets this phone manage devices, enrollment, controllers, guest access and relay updates. Only the browser admin can grant or remove it.',
  feature: 'controller.relay_admin_v1',
}

/** Everyday: the device scopes that are not elevated. */
export const EVERYDAY_SCOPES: ControllerScope[] = SCOPE_OPTIONS.filter((s) => !s.elevated).map((s) => s.id)
/** Owner: all ten device scopes. Never `relay.admin`. */
export const OWNER_SCOPES: ControllerScope[] = SCOPE_OPTIONS.map((s) => s.id)

export type ScopePreset = 'everyday' | 'owner' | 'custom'

const DEVICE_IDS = new Set<string>(OWNER_SCOPES)

/** Which preset the device scopes of a set match; `relay.admin` is ignored. */
export function presetOf(scopes: readonly string[]): ScopePreset {
  const device = scopes.filter((s) => DEVICE_IDS.has(s))
  const same = (preset: ControllerScope[]) =>
    device.length === preset.length && preset.every((s) => device.includes(s))
  if (same(EVERYDAY_SCOPES)) return 'everyday'
  if (same(OWNER_SCOPES)) return 'owner'
  return 'custom'
}

/**
 * A preset applied to a set: the device scopes become the preset's, and
 * whatever else the set holds (`relay.admin`, scopes this console does not
 * know) stays as it was. A preset never adds or removes relay authority.
 */
export function applyPreset(scopes: readonly ControllerScope[], preset: 'everyday' | 'owner'): ControllerScope[] {
  const kept = scopes.filter((s) => !DEVICE_IDS.has(s))
  return [...(preset === 'owner' ? OWNER_SCOPES : EVERYDAY_SCOPES), ...kept]
}

/** The same scopes, whatever their order. */
export function sameScopes(a: readonly string[], b: readonly string[]): boolean {
  return a.length === b.length && a.every((s) => b.includes(s))
}

export function holdsRelayAdmin(scopes: readonly string[]): boolean {
  return scopes.includes(RELAY_ADMIN_SCOPE.id)
}

/**
 * Whether to offer `relay.admin` at all: only when the relay advertises it.
 * `saved` is what the relay has stored for a controller: one that holds the
 * scope already (a relay that advertised it before) shows it so it can be
 * removed. What is ticked in an unsaved draft never counts.
 */
export function relayAdminOffered(status: RelayStatus | null, saved: readonly string[] = []): boolean {
  return !!status?.features?.includes(RELAY_ADMIN_SCOPE.feature) || holdsRelayAdmin(saved)
}

const byId = new Map<string, { label: string; elevated?: boolean }>([
  ...SCOPE_OPTIONS.map((scope) => [scope.id, scope] as const),
  [RELAY_ADMIN_SCOPE.id, { label: RELAY_ADMIN_SCOPE.label, elevated: true }],
])

export function scopeLabel(scope: ControllerScope | string): string {
  return byId.get(scope)?.label ?? scope
}

export function scopeElevated(scope: ControllerScope | string): boolean {
  return byId.get(scope)?.elevated ?? false
}

/** Scopes this console has no name for (a newer relay); kept, never dropped. */
export function unknownScopes(scopes: readonly string[]): string[] {
  return scopes.filter((s) => !byId.has(s))
}
