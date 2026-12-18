import { useMemo, type ReactNode } from "react"
import { BanIcon, CheckIcon, DownloadIcon, ExternalLinkIcon, MoreHorizontalIcon, TriangleAlertIcon } from "lucide-react"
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
import { Button } from "@/components/ui/button"
import { DropdownMenu, DropdownMenuContent, DropdownMenuTrigger } from "@/components/ui/dropdown-menu"
import { Spinner } from "@/components/ui/spinner"
import { useAdminData } from "@/lib/admin-data"
import { useDeviceActions } from "@/lib/device-actions"
import { actionReady, lookOf, versionOf } from "@/lib/device-look"
import { useDeviceShape } from "@/lib/device-shape"
import { fmtAbs, shortId } from "@/lib/format"
import { usePrimaryAction } from "@/lib/primary-action"
import { cn } from "@/lib/utils"
import type { Device } from "@/types"
import { deviceMenu } from "./device-menu"
import { installScheme, targetVersion } from "./facts"
import { DeviceActivity, DeviceGuestLinks } from "./inspector-related"
import { LiveGroup } from "./inspector-live"
import { LocalNetworkGroup } from "./inspector-network"
import { UpdateGroup, useUpdateJob } from "./inspector-update"

/*
 * One device in the inspector. The record comes from the 10 s poll, so
 * presence and state follow it live; what the device reports about itself
 * (telemetry, local network policy, update job) is asked once per opening,
 * and diagnostics only when their disclosure opens.
 */
export default function DeviceInspector({ id }: InspectorContentProps) {
  const { devices } = useAdminData()
  const device = devices.find((d) => d.id === id)
  if (!device) return <InspectorMissing />
  return <DeviceDetail device={device} />
}

function DeviceDetail({ device }: { device: Device }) {
  const { status, grants } = useAdminData()
  const { run } = useDeviceActions()
  const look = lookOf(device, status)
  const revoked = device.status === "revoked"
  const reachable = device.online && device.status === "approved"
  const guests = useMemo(
    () => grants.filter((g) => g.device_id === device.id && g.status === "active" && g.connections > 0).length,
    [grants, device.id]
  )
  const live = guests > 0 && device.online
  const job = useUpdateJob(device, reachable)

  return (
    <>
      <InspectorHeader
        leading={<HeaderSilhouette device={device} state={look.screen} />}
        title={device.name}
        subtitle={
          <>
            {revoked ? (
              <StatusDot tone="muted">Revoked</StatusDot>
            ) : (
              <StatusDot tone={device.online ? "positive" : "muted"} pulse={live}>
                {live ? "In a session" : device.online ? "Online" : "Offline"}
              </StatusDot>
            )}
            {look.badge && <StatusPill tone={look.badge.tone}>{look.badge.label}</StatusPill>}
          </>
        }
        actions={<HeaderActions device={device} updating={job.moving} />}
      />
      <InspectorBody>
        <Note device={device} />
        {!revoked && <UpdateGroup device={device} job={job} />}
        {!revoked && <LiveGroup device={device} reachable={reachable} live={live} guests={guests} />}
        {!revoked && <LocalNetworkGroup device={device} reachable={reachable} onChange={() => run("local-access", device)} />}
        <DeviceGuestLinks device={device} />
        <DeviceActivity device={device} />
        <RecordGroup device={device} />
      </InspectorBody>
    </>
  )
}

/** The device at true scale: an iPad dwarfs an iPhone here as on a desk. */
function HeaderSilhouette({ device, state }: { device: Device; state: Parameters<typeof DeviceSilhouette>[0]["state"] }) {
  const shape = useDeviceShape(device)
  return (
    <span
      className={cn(
        "device-scale-inspector grid h-16 w-[5.5rem] shrink-0 place-items-center",
        device.status === "revoked" && "opacity-55"
      )}
    >
      <DeviceSilhouette shape={shape} state={state} />
    </span>
  )
}

/** The one thing to do with this device, then everything else under "…". */
function HeaderActions({ device, updating }: { device: Device; updating: boolean }) {
  const { status } = useAdminData()
  const { run } = useDeviceActions()
  const { act, busyId } = usePrimaryAction()
  const look = lookOf(device, status)
  const primary = look.action
  const busy = busyId === device.id || (primary?.kind === "update" && updating)
  const target = targetVersion(device, status)
  const menu = deviceMenu(device, run, { without: primary?.kind })
  return (
    <>
      {primary && (
        <Button
          disabled={busy || !actionReady(device, primary.kind)}
          onClick={() => act(device, primary.kind)}
        >
          {busy ? (
            <Spinner />
          ) : primary.kind === "open" ? (
            <ExternalLinkIcon />
          ) : primary.kind === "approve" ? (
            <CheckIcon />
          ) : (
            <DownloadIcon />
          )}
          {primary.kind === "open"
            ? "Open control"
            : primary.kind === "update"
              ? updating
                ? "Updating…"
                : target
                ? `Update to ${target}`
                : "Update"
              : "Approve"}
        </Button>
      )}
      <DropdownMenu>
        <DropdownMenuTrigger render={<Button variant="secondary" size="icon" aria-label="More actions" />}>
          <MoreHorizontalIcon />
        </DropdownMenuTrigger>
        <DropdownMenuContent align="start" className="w-56">
          <DropdownActionItems actions={menu} />
        </DropdownMenuContent>
      </DropdownMenu>
    </>
  )
}

/** Why the device needs the admin, or what being revoked means. */
function Note({ device }: { device: Device }) {
  const { status } = useAdminData()
  const look = lookOf(device, status)
  if (device.status === "revoked")
    return (
      <Callout icon={<BanIcon />}>
        Access revoked{device.revoked_at ? ` on ${fmtAbs(device.revoked_at)}` : ""}. It can’t reconnect; enroll it
        again to use it here. Its history stays until you delete it.
      </Callout>
    )
  // An update ready has its own group just below; no need to say it twice.
  const updateOnly = device.status === "approved" && device.compatible && device.update_available
  if (!look.note || updateOnly) {
    if (device.legacy_protocol && device.compatible)
      return (
        <Callout icon={<TriangleAlertIcon />}>
          Runs older software through a compatibility bridge. Reinstall the current package to get updates and the
          local network policy.
        </Callout>
      )
    return null
  }
  return (
    <Callout icon={<TriangleAlertIcon />} tone={look.badge?.tone === "negative" ? "negative" : "warning"}>
      {look.note}
      {!device.compatible && device.compatibility_error && (
        <span className="mt-1 block font-mono text-[11.5px] text-muted-foreground">{device.compatibility_error}</span>
      )}
    </Callout>
  )
}

function Callout({
  icon,
  tone = "muted",
  children,
}: {
  icon: ReactNode
  tone?: "muted" | "warning" | "negative"
  children: ReactNode
}) {
  return (
    <div className="mb-6 flex gap-3 rounded-2xl bg-wash px-4 py-3 text-[13px] leading-relaxed text-text-2">
      <span
        aria-hidden
        className={cn(
          "mt-0.5 shrink-0 [&>svg]:size-4",
          tone === "warning" ? "text-warning" : tone === "negative" ? "text-destructive" : "text-muted-foreground"
        )}
      >
        {icon}
      </span>
      <div className="min-w-0">{children}</div>
    </div>
  )
}

/** What the relay keeps about the device. */
function RecordGroup({ device }: { device: Device }) {
  const scheme = installScheme(device)
  const version = versionOf(device)
  return (
    <DetailGroup title="Record">
      <DetailRow label="Enrolled">{fmtAbs(device.created_at)}</DetailRow>
      {device.approved_at && <DetailRow label="Approved">{fmtAbs(device.approved_at)}</DetailRow>}
      {device.revoked_at && <DetailRow label="Revoked">{fmtAbs(device.revoked_at)}</DetailRow>}
      {!device.online && <DetailRow label="Last seen">{device.last_seen_at ? fmtAbs(device.last_seen_at) : undefined}</DetailRow>}
      <DetailRow label="Package" mono>
        {version || undefined}
      </DetailRow>
      <DetailRow label="Install">
        {scheme === "rootless" ? "Rootless (arm64)" : scheme === "rootful" ? "Rootful" : undefined}
      </DetailRow>
      <DetailRow label="Protocol" mono>
        {device.protocol_major != null
          ? `${device.protocol_major}.${device.protocol_minor ?? 0}${device.legacy_protocol ? " · legacy bridge" : ""}`
          : device.legacy_protocol
            ? "legacy bridge"
            : undefined}
      </DetailRow>
      <DetailRow label="Device ID">
        <span className="inline-flex max-w-full items-center justify-end gap-1">
          <span className="truncate font-mono text-[12.5px]" title={device.id}>
            {shortId(device.id, 8, 4)}
          </span>
          <CopyButton value={device.id} label="Copy device ID" size="icon-sm" className="-my-1 shrink-0" />
        </span>
      </DetailRow>
    </DetailGroup>
  )
}
