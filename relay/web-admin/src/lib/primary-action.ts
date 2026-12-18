import { useCallback } from "react"
import { useDeviceActions } from "@/lib/device-actions"
import { controlURL } from "@/lib/api"
import type { PrimaryAction } from "@/lib/device-look"
import type { Device } from "@/types"

/**
 * A device row's one action: open control in a new tab, approve, or update
 * (which asks first). The kind comes from `lookOf(device).action`.
 */
export function usePrimaryAction() {
  const { run, busyId } = useDeviceActions()
  const act = useCallback(
    (device: Device, kind: PrimaryAction) => {
      if (kind === "open") window.open(controlURL(device.id), "_blank", "noopener")
      else run(kind, device)
    },
    [run]
  )
  return { busyId, act }
}
