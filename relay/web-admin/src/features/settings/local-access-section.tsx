import { useEffect, useMemo, useState } from "react"
import { WifiIcon, WifiOffIcon } from "lucide-react"
import { DeviceGlyph } from "@/components/app/device-silhouette"
import { ItemList, ItemListEntry, ItemRow, rowColumns } from "@/components/app/item-row"
import { Button } from "@/components/ui/button"
import { useAdminData } from "@/lib/admin-data"
import { api, ApiError } from "@/lib/api"
import { onDeviceActionDone, useDeviceActions } from "@/lib/device-actions"
import { lookOf } from "@/lib/device-look"
import { byDevice } from "@/lib/sort"

const POLICY_FEATURE = "network.local_access_policy"
// After a change the device restarts its listener and reconnects; it is
// asked again this long after, until it confirms (see useLocalPolicy).
const RECHECK_MS = 5000
const RECHECKS = 4

/*
 * Relay only, per device. A device can stop accepting direct LAN and USB
 * connections and answer through the relay alone. It is a deliberate,
 * persisted policy on the device, changed one device at a time behind a
 * confirmation (lib/device-actions), never a switch flipped in passing.
 */
export function LocalAccessSection() {
  const { devices, status, handleError } = useAdminData()
  const { run, busyId } = useDeviceActions()
  const capable = useMemo(
    () => devices.filter((d) => d.status === "approved" && d.features.includes(POLICY_FEATURE)).sort(byDevice),
    [devices]
  )
  const [modes, setModes] = useState<Record<string, "lan" | "relay-only">>({})
  // Bumped to ask the reachable devices again.
  const [round, setRound] = useState(0)

  // Each reachable device is asked once while this tab is open, and again
  // after a change saved here: the row shows the new mode at once, then
  // what the device reports once it is back.
  const reachable = capable
    .filter((d) => d.online && d.compatible)
    .map((d) => d.id)
    .join(",")
  useEffect(() => {
    if (!reachable) return
    let cancelled = false
    for (const id of reachable.split(","))
      api.localAccess(id).then(
        (p) => !cancelled && setModes((m) => (m[id] === p.mode ? m : { ...m, [id]: p.mode })),
        (err) => {
          // Offline or restarting: keep what the row shows. A 401 signs out.
          if (!cancelled && err instanceof ApiError && err.status === 401) handleError(err)
        }
      )
    return () => {
      cancelled = true
    }
  }, [reachable, round, handleError])

  useEffect(() => {
    const timers: number[] = []
    const off = onDeviceActionDone((done) => {
      if (done.action !== "local-access") return
      const mode = done.lan ? "lan" : "relay-only"
      setModes((m) => ({ ...m, [done.deviceId]: mode }))
      for (let i = 1; i <= RECHECKS; i++) timers.push(window.setTimeout(() => setRound((n) => n + 1), i * RECHECK_MS))
    })
    return () => {
      off()
      for (const t of timers) window.clearTimeout(t)
    }
  }, [])

  return (
    <section>
      <h3 className="text-[14px] font-medium">Local network access</h3>
      <p className="mt-0.5 mb-3 max-w-lg text-[12.5px] text-muted-foreground">
        Relay only turns off direct Wi-Fi and USB connections to a device; it answers through the relay
        alone. Keep SSH recovery ready before you switch one.
      </p>
      {capable.length === 0 ? (
        <p className="rounded-2xl bg-wash px-4 py-3 text-[13px] text-muted-foreground">
          No device here can change its local network policy yet.
        </p>
      ) : (
        <ItemList label="Local network access by device" style={rowColumns({ status: "8rem", action: "5.5rem" })}>
          {capable.map((d) => {
            const mode = modes[d.id]
            const reachableNow = d.online && d.compatible
            const look = lookOf(d, status)
            return (
              <ItemListEntry key={d.id}>
                <ItemRow
                  id={`local-${d.id}`}
                  glyph={<DeviceGlyph device={d} state={look.screen} />}
                  title={d.name}
                  meta={<span>{reachableNow ? "Online" : "Offline, can’t change now"}</span>}
                  status={
                    <span className="inline-flex items-center gap-1.5 text-[12.5px] text-muted-foreground">
                      {mode === "relay-only" ? (
                        <WifiOffIcon className="size-3.5" />
                      ) : mode === "lan" ? (
                        <WifiIcon className="size-3.5" />
                      ) : null}
                      {mode === "relay-only" ? "Relay only" : mode === "lan" ? "LAN and relay" : "—"}
                    </span>
                  }
                  action={
                    <Button
                      variant="ghost"
                      size="sm"
                      disabled={!reachableNow || busyId === d.id}
                      onClick={() => run("local-access", d)}
                    >
                      Change…
                    </Button>
                  }
                  onOpen={() => reachableNow && run("local-access", d)}
                  openLabel={`${d.name}, change local network access`}
                />
              </ItemListEntry>
            )
          })}
        </ItemList>
      )}
    </section>
  )
}
