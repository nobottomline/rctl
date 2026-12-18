import { useEffect, useState } from "react"
import { MoreHorizontalIcon } from "lucide-react"
import { DropdownActionItems } from "@/components/app/action-menu"
import { CopyButton } from "@/components/app/copy-button"
import { DetailGroup, DetailRow } from "@/components/app/detail"
import { DeviceSilhouette } from "@/components/app/device-silhouette"
import {
  InspectorBody,
  InspectorHeader,
  InspectorMissing,
  type InspectorContentProps,
} from "@/components/app/inspector"
import { StatusDot, StatusPill } from "@/components/app/status"
import { Ago } from "@/components/app/time"
import { Button } from "@/components/ui/button"
import { DropdownMenu, DropdownMenuContent, DropdownMenuTrigger } from "@/components/ui/dropdown-menu"
import { deviceMenu } from "@/features/devices/device-menu"
import { useAdminData } from "@/lib/admin-data"
import { api } from "@/lib/api"
import { useDeviceActions } from "@/lib/device-actions"
import { actionReady, lookOf, versionOf } from "@/lib/device-look"
import { useDeviceShape } from "@/lib/device-shape"
import { fmtAbs, shortId } from "@/lib/format"
import { usePrimaryAction } from "@/lib/primary-action"
import type { Device, DeviceInfo } from "@/types"

/*
 * One device in the inspector. Interim version: identity, state, the
 * primary action, the other actions, and the device's own report. The
 * Devices owner adds live telemetry, the diagnostics disclosure, local
 * access and update progress (see README, ownership).
 *
 * It reads the device from the 10 s poll, so it follows state changes
 * live; the device's own report is fetched once per opening.
 */
export default function DeviceInspector({ id }: InspectorContentProps) {
  const { devices } = useAdminData()
  const device = devices.find((d) => d.id === id)
  if (!device) return <InspectorMissing />
  return <DeviceDetail device={device} />
}

function DeviceDetail({ device }: { device: Device }) {
  const { status } = useAdminData()
  const { run } = useDeviceActions()
  const { act, busyId } = usePrimaryAction()
  const shape = useDeviceShape(device)
  const look = lookOf(device, status)
  const info = useDeviceInfo(device)
  const menu = deviceMenu(device, run)

  return (
    <>
      <InspectorHeader
        leading={
          <span className="device-scale-inspector grid h-16 w-[5.5rem] shrink-0 place-items-center">
            <DeviceSilhouette shape={shape} state={look.screen} />
          </span>
        }
        title={device.name}
        subtitle={
          <>
            <StatusDot tone={look.stateTone}>{look.state}</StatusDot>
            {look.badge && <StatusPill tone={look.badge.tone}>{look.badge.label}</StatusPill>}
          </>
        }
        actions={
          <>
            {look.action && (
              <Button
                variant={look.action.kind === "approve" ? "default" : "secondary"}
                disabled={busyId === device.id || !actionReady(device, look.action.kind)}
                onClick={() => look.action && act(device, look.action.kind)}
              >
                {look.action.kind === "open" ? "Open control" : look.action.label}
              </Button>
            )}
            <DropdownMenu>
              <DropdownMenuTrigger
                render={<Button variant="secondary" size="icon" aria-label="More actions" />}
              >
                <MoreHorizontalIcon />
              </DropdownMenuTrigger>
              <DropdownMenuContent align="start" className="w-56">
                <DropdownActionItems actions={menu} />
              </DropdownMenuContent>
            </DropdownMenu>
          </>
        }
      />
      <InspectorBody>
        {look.note && (
          <p className="mb-5 rounded-2xl bg-wash px-4 py-3 text-[13px] leading-relaxed text-text-2">{look.note}</p>
        )}
        <DetailGroup title="Device">
          <DetailRow label="Model">{info?.model ?? (shape.reported ? shape.model : undefined)}</DetailRow>
          <DetailRow label="iOS">{info?.ios ? `${info.ios}${info.build ? ` (${info.build})` : ""}` : undefined}</DetailRow>
          <DetailRow label="Battery">{info?.battery}</DetailRow>
          <DetailRow label="Storage">{info?.storage}</DetailRow>
        </DetailGroup>
        <DetailGroup title="Relay" className="mt-6">
          <DetailRow label="Connection">
            {device.online ? "Connected" : (
              <span className="inline-flex items-center gap-1">
                Last seen <Ago ts={device.last_seen_at} prefix="Last seen" className="w-auto text-[13px]" />
              </span>
            )}
          </DetailRow>
          <DetailRow label="Package" mono>{versionOf(device) || undefined}</DetailRow>
          <DetailRow label="Protocol" mono>
            {device.protocol_major != null ? `${device.protocol_major}.${device.protocol_minor ?? 0}` : undefined}
          </DetailRow>
          <DetailRow label="Enrolled">{fmtAbs(device.created_at)}</DetailRow>
          {device.approved_at && <DetailRow label="Approved">{fmtAbs(device.approved_at)}</DetailRow>}
          <DetailRow label="Device ID">
            <span className="inline-flex items-center gap-1">
              <span className="font-mono text-[12.5px]">{shortId(device.id)}</span>
              <CopyButton value={device.id} label="Copy device ID" size="icon-sm" variant="ghost" />
            </span>
          </DetailRow>
        </DetailGroup>
      </InspectorBody>
    </>
  )
}

/** The device's own report, asked once per opening while it is reachable. */
function useDeviceInfo(device: Device): DeviceInfo | null {
  const [info, setInfo] = useState<DeviceInfo | null>(null)
  const reachable = device.online && device.status === "approved"
  useEffect(() => {
    if (!reachable) return
    let cancelled = false
    api.deviceInfo(device.id).then(
      (next) => !cancelled && setInfo(next),
      () => {}
    )
    return () => {
      cancelled = true
    }
  }, [device.id, reachable])
  return info
}
