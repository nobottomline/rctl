import { DeviceGlyph } from "@/components/app/device-silhouette"
import { ItemRow } from "@/components/app/item-row"
import { StatusDot, StatusPill } from "@/components/app/status"
import type { MenuAction } from "@/components/app/action-menu"
import { Button } from "@/components/ui/button"
import { useAdminData } from "@/lib/admin-data"
import { actionReady, lookOf, versionOf } from "@/lib/device-look"
import { usePrimaryAction } from "@/lib/primary-action"
import type { Device } from "@/types"

/** Column widths for a list of DeviceRows (pass to the list container). */
export const DEVICE_ROW_COLUMNS = { status: "7.5rem", action: "5.25rem" }

/**
 * A device in a list, anywhere: its true-scale glyph, name, version and
 * state, and exactly one inline action (Open, Approve or Update, from
 * lib/device-look). The status column is hidden on narrow lists, where the
 * state moves into the meta line.
 */
export function DeviceRow({
  device,
  selected,
  onOpen,
  menu,
  onHover,
  live = false,
}: {
  device: Device
  selected?: boolean
  onOpen: () => void
  menu?: MenuAction[]
  onHover?: (on: boolean) => void
  /** Someone is in a session on it now. */
  live?: boolean
}) {
  const { status } = useAdminData()
  const { act, busyId } = usePrimaryAction()
  const look = lookOf(device, status)
  const version = versionOf(device)
  const action = look.action
  return (
    <ItemRow
      id={device.id}
      glyph={<DeviceGlyph device={device} state={look.screen} />}
      title={device.name}
      badges={
        look.badge && (
          // A narrow list says it in the meta line instead.
          <StatusPill tone={look.badge.tone} className="hidden @[34rem]/list:inline-flex">
            {look.badge.label}
          </StatusPill>
        )
      }
      meta={
        <>
          <span className="font-figure">{version || "no version"}</span>
          <span aria-hidden className="text-muted-foreground/60 @[34rem]/list:hidden">·</span>
          <span className="truncate @[34rem]/list:hidden">{live ? "In a session" : look.state}</span>
        </>
      }
      status={
        <StatusDot tone={look.stateTone} pulse={live} className="hidden text-[12.5px] @[34rem]/list:inline-flex">
          {live ? "In a session" : look.state}
        </StatusDot>
      }
      action={
        action && (
          <Button
            size="sm"
            variant={action.kind === "approve" ? "default" : "secondary"}
            disabled={busyId === device.id || !actionReady(device, action.kind)}
            onClick={() => act(device, action.kind)}
            aria-label={`${action.label} ${device.name}`}
          >
            {action.label}
          </Button>
        )
      }
      menu={menu}
      selected={selected}
      onOpen={onOpen}
      openLabel={`${device.name}, details`}
      muted={device.status === "revoked"}
      onHover={onHover}
      statusCollapses
    />
  )
}
