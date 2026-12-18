import type { ControllerScope } from '../types'

// Human labels for controller permissions, shared by the pairing form and the
// controller detail card. Elevated scopes are excluded from the Everyday preset.
export const SCOPE_OPTIONS: Array<{ id: ControllerScope; label: string; elevated?: boolean }> = [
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

/**
 * Relay administration from a paired phone (relays advertising
 * `controller.relay_admin_v1`). Kept out of SCOPE_OPTIONS on purpose: the
 * presets are built from that list, and this scope is never in a preset.
 * Only the browser admin can grant or remove it.
 */
export const RELAY_ADMIN_SCOPE = {
  id: 'relay.admin' as ControllerScope,
  label: 'Administer relay',
  warning:
    'Lets this phone manage devices, enrollment, controllers, guest access and relay updates. Only the browser admin can grant or remove it.',
  feature: 'controller.relay_admin_v1',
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
