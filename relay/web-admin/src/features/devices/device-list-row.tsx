import type { CSSProperties } from "react"
import type { MenuAction } from "@/components/app/action-menu"
import { DeviceSilhouette } from "@/components/app/device-silhouette"
import { ItemRow } from "@/components/app/item-row"
import { StatusDot, StatusPill } from "@/components/app/status"
import { Button } from "@/components/ui/button"
import { useAdminData } from "@/lib/admin-data"
import { actionReady, lookOf } from "@/lib/device-look"
import { useDeviceShape, type DeviceShape } from "@/lib/device-shape"
import { usePrimaryAction } from "@/lib/primary-action"
import { cn } from "@/lib/utils"
import type { Device } from "@/types"
import { deviceHint } from "./facts"

/** Column widths for a list of DeviceListRows. */
export const DEVICE_LIST_COLUMNS = { status: "7rem", action: "5.25rem" }

/*
 * The glyph scale. Drawn at one linear scale, an iPhone next to an iPad Pro
 * 12.9 is a sliver (about 20 px against 40), too small to read as a phone.
 * Here the long side grows with the real one raised to a power below one:
 * every device keeps its true proportions and its place in the size order
 * (a mini is smaller than a Pro, an iPad mini smaller than an iPad Air),
 * but the range is compressed so phones stay legible. The largest device
 * fills the box; nothing ever exceeds it.
 */
const LONGEST_MM = 280.6 // iPad Pro 12.9-inch, the largest shape we draw
const LONGEST_PX = 48
const EXPONENT = 0.66

function rowScale(shape: DeviceShape): number {
  const long = Math.max(shape.w, shape.h)
  const px = LONGEST_PX * Math.pow(Math.min(long, LONGEST_MM) / LONGEST_MM, EXPONENT)
  return px / long
}

/**
 * A device's glyph in a list: a fixed 52 × 40 box (40 × 40 on the
 * narrowest phones, everything drawn at 0.78), so every name starts at
 * the same place, with the silhouette centred in it at the compressed scale.
 */
export function DeviceListGlyph({ device, state, className }: { device: Device; state: Parameters<typeof DeviceSilhouette>[0]["state"]; className?: string }) {
  const shape = useDeviceShape(device)
  return (
    <span
      aria-hidden
      data-slot="row-icon"
      className={cn(
        "grid h-10 w-13 shrink-0 place-items-center [--glyph-k:1] @max-[22rem]/list:w-10 @max-[22rem]/list:[--glyph-k:0.78]",
        className
      )}
      style={{ "--mm": `calc(${rowScale(shape).toFixed(4)}px * var(--glyph-k))` } as CSSProperties}
    >
      <DeviceSilhouette shape={shape} state={state} />
    </span>
  )
}

/**
 * A device on the Devices page: glyph, name with a pill when it needs
 * attention, a one-line hint, live presence, and its one inline action.
 */
export function DeviceListRow({
  device,
  selected,
  onOpen,
  menu,
  live = false,
}: {
  device: Device
  selected?: boolean
  onOpen: () => void
  menu?: MenuAction[]
  /** Someone is in a session on it now. */
  live?: boolean
}) {
  const { status } = useAdminData()
  const { act, busyId } = usePrimaryAction()
  const shape = useDeviceShape(device)
  const look = lookOf(device, status)
  const action = look.action
  const revoked = device.status === "revoked"
  const presence = revoked ? null : live ? "In a session" : device.online ? "Online" : "Offline"
  const hint = deviceHint(device, status, shape.reported ? shape.model : undefined)
  // A healthy device on a narrow list (no status column) leads with presence.
  const attention = !!look.badge
  return (
    <ItemRow
      id={device.id}
      glyph={<DeviceListGlyph device={device} state={look.screen} />}
      title={device.name}
      badges={
        look.badge && (
          <StatusPill tone={look.badge.tone} className="hidden @[34rem]/list:inline-flex">
            {look.badge.label}
          </StatusPill>
        )
      }
      meta={
        <>
          {presence && !attention && (
            <span className="@[34rem]/list:hidden">
              {presence}
              <span aria-hidden className="ml-1.5 text-muted-foreground/60">
                ·
              </span>
            </span>
          )}
          <span className="truncate">
            <span className="hidden @[34rem]/list:inline">{hint.long}</span>
            <span className="@[34rem]/list:hidden">{hint.short}</span>
          </span>
        </>
      }
      status={
        presence && (
          <StatusDot
            tone={device.online ? "positive" : "muted"}
            pulse={live}
            className="hidden text-[12.5px] @[34rem]/list:inline-flex"
          >
            {presence}
          </StatusDot>
        )
      }
      action={
        action && (
          <Button
            size="sm"
            variant={action.kind === "approve" ? "default" : "secondary"}
            disabled={busyId === device.id || !actionReady(device, action.kind)}
            onClick={() => act(device, action.kind)}
            aria-label={`${action.label} ${device.name}`}
            className="@max-[22rem]/list:px-2.5"
          >
            {action.label}
          </Button>
        )
      }
      menu={menu}
      selected={selected}
      onOpen={onOpen}
      openLabel={`${device.name}, details`}
      muted={revoked}
      statusCollapses
      // The narrowest phones give the name what the action column can spare.
      className="@max-[22rem]/list:[--row-action:4.25rem]"
    />
  )
}
