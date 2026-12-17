import { DeviceStatusPill, Presence } from '@/components/app/status'
import type { DeviceStatus } from '@/types'

// The older panels' status marks, drawn with components/app/status.

export function OnlineDot({ online }: { online: boolean }) {
  return <Presence online={online} />
}

export function StatusBadge({ status }: { status: DeviceStatus }) {
  return <DeviceStatusPill status={status} />
}
