import type { CSSProperties } from "react"
import { boxOf, useDeviceShape, type DeviceShape } from "@/lib/device-shape"
import type { ScreenState } from "@/lib/device-look"
import { cn } from "@/lib/utils"
import type { Device } from "@/types"

const mm = (v: number) => `calc(var(--mm) * ${v.toFixed(2)})`

/**
 * A device drawn at true scale: `--mm` (set by the container, see
 * `.device-scale-*` in index.css) is how many CSS pixels one millimetre
 * takes, so an iPad and an iPhone side by side differ as they do on a desk.
 */
export function DeviceSilhouette({
  shape,
  state,
  className,
  style,
}: {
  shape: DeviceShape
  state: ScreenState
  className?: string
  style?: CSSProperties
}) {
  const box = boxOf(shape)
  const landscape = shape.orientation === "landscape"
  // Long sides carry `side`, short sides `end`; turned, they swap.
  const inset = landscape
    ? { top: shape.side, bottom: shape.side, left: shape.end, right: shape.end }
    : { top: shape.end, bottom: shape.end, left: shape.side, right: shape.side }
  const buttonSize = shape.family === "pad" ? 9.5 : 10.5
  const half = buttonSize / 2
  const button: CSSProperties | null = shape.homeButton
    ? landscape
      ? { right: mm(shape.end / 2 - half), top: mm(box.h / 2 - half) }
      : { left: mm(box.w / 2 - half), bottom: mm(shape.end / 2 - half) }
    : null
  return (
    <span
      aria-hidden
      data-state={state}
      className={cn("device-body", className)}
      style={{ width: mm(box.w), height: mm(box.h), borderRadius: mm(shape.radius), ...style }}
    >
      <span
        className="device-screen"
        style={{
          top: mm(inset.top),
          bottom: mm(inset.bottom),
          left: mm(inset.left),
          right: mm(inset.right),
          borderRadius: mm(shape.screenRadius),
        }}
      />
      {button && (
        <span className="device-home" style={{ width: mm(buttonSize), height: mm(buttonSize), ...button }} />
      )}
    </span>
  )
}

/**
 * A row's glyph: the device at the shared row scale, centred in a fixed box
 * so every row's text starts at the same place whatever the device.
 */
export function DeviceGlyph({
  device,
  state,
  className,
}: {
  device: Device
  state: ScreenState
  className?: string
}) {
  const shape = useDeviceShape(device)
  return (
    <span
      aria-hidden
      data-slot="row-icon"
      className={cn("device-scale-row grid h-9 w-11 shrink-0 place-items-center", className)}
    >
      <DeviceSilhouette shape={shape} state={state} />
    </span>
  )
}
