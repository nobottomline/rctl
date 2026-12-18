import {
  createContext,
  useCallback,
  useContext,
  useMemo,
  useState,
  type ReactNode,
} from "react"
import {
  BanIcon,
  DownloadIcon,
  RadioTowerIcon,
  Trash2Icon,
  WifiIcon,
  WifiOffIcon,
} from "lucide-react"
import { ConfirmDialog } from "@/components/app/confirm-dialog"
import { ResponsiveDialog } from "@/components/app/responsive-dialog"
import { Button } from "@/components/ui/button"
import { DialogFooter } from "@/components/ui/dialog"
import { Spinner } from "@/components/ui/spinner"
import { useAdminData } from "@/lib/admin-data"
import { api, ApiError } from "@/lib/api"
import { toast } from "@/lib/toast"
import { cn } from "@/lib/utils"
import type { Device } from "@/types"

/*
 * What can be done to a device from anywhere in the console (a row's menu,
 * its inspector, the overview, search, settings): approve, revoke, delete,
 * update, and the local network policy. Destructive steps ask first;
 * nothing is undone by a toast. Switching a device to Relay only is asked
 * twice: the choice, then a confirmation of that choice alone.
 */

export type DeviceAction = "approve" | "revoke" | "delete" | "update" | "local-access"

type Confirming = { kind: "revoke" | "delete" | "update"; device: Device }
type LocalAccess = { device: Device; current: boolean; selected: boolean }

type DeviceActions = {
  run: (action: DeviceAction, device: Device) => void
  /** The device an action is running for, if any. */
  busyId: string
}

const Context = createContext<DeviceActions | null>(null)

/** An action that went through, for views that show its effect. */
export type DeviceActionDone =
  | { action: "approve" | "revoke" | "delete"; deviceId: string }
  | { action: "update"; deviceId: string; jobId?: string }
  | { action: "local-access"; deviceId: string; lan: boolean }

const doneListeners = new Set<(done: DeviceActionDone) => void>()

/**
 * Called after an action succeeds (an update accepted, a policy applied),
 * so an open inspector can follow it without waiting for the next poll.
 * Returns the unsubscribe function.
 */
export function onDeviceActionDone(listener: (done: DeviceActionDone) => void): () => void {
  doneListeners.add(listener)
  return () => {
    doneListeners.delete(listener)
  }
}

function announce(done: DeviceActionDone) {
  for (const listener of doneListeners) listener(done)
}

const unauthorized = (err: unknown) => err instanceof ApiError && err.status === 401

// After a policy change the device restarts its listener and reconnects.
const RECONNECT_RELOAD_MS = 4500

export function DeviceActionsProvider({ children }: { children: ReactNode }) {
  const { reload, handleError } = useAdminData()
  const [busyId, setBusyId] = useState("")
  const [confirming, setConfirming] = useState<Confirming | null>(null)
  const [acting, setActing] = useState(false)
  const [local, setLocal] = useState<LocalAccess | null>(null)
  const [savingLocal, setSavingLocal] = useState(false)
  // Turning LAN access off is asked once more, on its own, before it applies.
  const [confirmRelayOnly, setConfirmRelayOnly] = useState(false)

  const run = useCallback(
    async (action: DeviceAction, device: Device) => {
      if (action === "delete" || action === "revoke" || action === "update") {
        setConfirming({ kind: action, device })
        return
      }
      setBusyId(device.id)
      try {
        if (action === "approve") {
          await api.approveDevice(device.id)
          toast.success(`${device.name} approved`)
          announce({ action: "approve", deviceId: device.id })
        } else {
          const policy = await api.localAccess(device.id)
          setLocal({ device, current: policy.enabled, selected: policy.enabled })
        }
        await reload({ silent: true })
      } catch (err) {
        handleError(err)
        // Refused because the device changed meanwhile (approved or removed
        // elsewhere, 409/404): show what the relay has now.
        if (action === "approve" && !unauthorized(err)) void reload({ silent: true })
      } finally {
        setBusyId("")
      }
    },
    [reload, handleError]
  )

  async function confirm() {
    if (!confirming) return
    const { kind, device } = confirming
    setActing(true)
    let jobId: string | undefined
    try {
      if (kind === "update") {
        const result = await api.updateDevice(device.id)
        jobId = result.job_id
        toast.success(`Update started (${result.job_id.slice(0, 8)})`)
      } else if (kind === "delete") {
        await api.deleteDevice(device.id)
        toast.success(`${device.name} deleted`)
      } else {
        await api.revokeDevice(device.id)
        toast.success(`${device.name} access revoked`)
      }
      setConfirming(null)
      announce(kind === "update" ? { action: kind, deviceId: device.id, jobId } : { action: kind, deviceId: device.id })
      await reload({ silent: true })
    } catch (err) {
      handleError(err)
      // The same for a refused revoke, delete or update: the device may
      // have changed (gone offline, removed) since the list was drawn.
      if (!unauthorized(err)) void reload({ silent: true })
    } finally {
      setActing(false)
    }
  }

  async function saveLocal({ confirmed = false } = {}) {
    if (!local) return
    if (local.current === local.selected) {
      setLocal(null)
      return
    }
    if (!local.selected && !confirmed) {
      setConfirmRelayOnly(true)
      return
    }
    setSavingLocal(true)
    try {
      await api.setLocalAccess(local.device.id, local.selected)
      toast.success(
        local.selected
          ? "LAN access on. The device is reconnecting."
          : "Relay only. The device is reconnecting."
      )
      announce({ action: "local-access", deviceId: local.device.id, lan: local.selected })
      setLocal(null)
      setConfirmRelayOnly(false)
      window.setTimeout(() => void reload({ silent: true }), RECONNECT_RELOAD_MS)
    } catch (err) {
      handleError(err)
    } finally {
      setSavingLocal(false)
    }
  }

  const value = useMemo(
    () => ({ run: (a: DeviceAction, d: Device) => void run(a, d), busyId }),
    [run, busyId]
  )
  const name = confirming?.device.name ?? ""

  return (
    <Context.Provider value={value}>
      {children}

      <ConfirmDialog
        open={!!confirming}
        onOpenChange={(open) => !open && setConfirming(null)}
        pending={acting}
        destructive={confirming?.kind !== "update"}
        title={
          confirming?.kind === "delete"
            ? "Delete device?"
            : confirming?.kind === "update"
              ? "Update device?"
              : "Revoke device access?"
        }
        description={
          confirming?.kind === "delete"
            ? `“${name}” will be removed from the relay. If it reconnects, it needs a fresh enrollment.`
            : confirming?.kind === "update"
              ? `“${name}” will download a signed release, keep its relay identity, reinstall cleanly, and roll back on its own if verification fails.`
              : `“${name}” will be disconnected and blocked. A revoked device cannot be approved again; restoring it needs a fresh enrollment.`
        }
        icon={
          confirming?.kind === "update" ? (
            <DownloadIcon />
          ) : confirming?.kind === "delete" ? (
            <Trash2Icon />
          ) : (
            <BanIcon />
          )
        }
        confirmLabel={
          confirming?.kind === "update"
            ? "Start update"
            : confirming?.kind === "delete"
              ? "Delete device"
              : "Revoke access"
        }
        onConfirm={confirm}
      />

      <ResponsiveDialog
        open={!!local}
        onOpenChange={(open) => !open && !savingLocal && setLocal(null)}
        title="Local network access"
        description={
          local
            ? `How “${local.device.name}” accepts direct connections. Relay access stays available either way.`
            : undefined
        }
      >
        {local && (
          <div className="flex flex-col gap-4">
            <div role="radiogroup" aria-label="Local network access" className="grid grid-cols-1 gap-2 sm:grid-cols-2">
              <ModeOption
                selected={local.selected}
                onSelect={() => setLocal({ ...local, selected: true })}
                icon={<WifiIcon />}
                title="LAN and relay"
                hint="Port 8080 accepts trusted clients on the local network."
              />
              <ModeOption
                selected={!local.selected}
                onSelect={() => setLocal({ ...local, selected: false })}
                icon={<WifiOffIcon />}
                title="Relay only"
                hint="Port 8080 listens only inside the device."
              />
            </div>
            {!local.selected && (
              <p className="flex gap-2.5 rounded-2xl bg-warning/8 px-3.5 py-3 text-[13px] leading-relaxed text-text-2">
                <RadioTowerIcon className="mt-0.5 size-4 shrink-0 text-warning" />
                Direct Wi-Fi and USB browser connections stop working. Keep relay
                access and SSH recovery available before applying this.
              </p>
            )}
            <DialogFooter>
              <Button variant="secondary" disabled={savingLocal} onClick={() => setLocal(null)}>
                Cancel
              </Button>
              <Button disabled={savingLocal} onClick={() => void saveLocal()}>
                {savingLocal && <Spinner />}
                Apply
              </Button>
            </DialogFooter>
          </div>
        )}
      </ResponsiveDialog>

      <ConfirmDialog
        open={confirmRelayOnly}
        onOpenChange={(open) => !open && setConfirmRelayOnly(false)}
        pending={savingLocal}
        destructive
        icon={<WifiOffIcon />}
        title="Switch to Relay only?"
        description={
          local
            ? `“${local.device.name}” will stop accepting direct Wi-Fi and USB connections and restart its listener. It stays reachable through the relay. The policy persists until you change it here.`
            : undefined
        }
        confirmLabel="Switch to Relay only"
        onConfirm={() => saveLocal({ confirmed: true })}
      />
    </Context.Provider>
  )
}

function ModeOption({
  selected,
  onSelect,
  icon,
  title,
  hint,
}: {
  selected: boolean
  onSelect: () => void
  icon: ReactNode
  title: string
  hint: string
}) {
  return (
    <button
      type="button"
      role="radio"
      aria-checked={selected}
      onClick={onSelect}
      className={cn(
        "flex flex-col items-start gap-2 rounded-2xl border p-3.5 text-left transition-[border-color,box-shadow,background-color] outline-none focus-visible:ring-3 focus-visible:ring-ring/40 [&_svg]:size-[18px]",
        selected
          ? "border-transparent bg-card ring-2 ring-ring"
          : "border-foreground/10 hover:border-foreground/16 hover:bg-wash"
      )}
    >
      <span className={cn("text-muted-foreground", selected && "text-brand")}>{icon}</span>
      <span>
        <span className="block text-[14px] font-medium">{title}</span>
        <span className="mt-0.5 block text-[12.5px] leading-snug text-muted-foreground">{hint}</span>
      </span>
    </button>
  )
}

export function useDeviceActions(): DeviceActions {
  const ctx = useContext(Context)
  if (!ctx) throw new Error("useDeviceActions must be used inside DeviceActionsProvider")
  return ctx
}
