import { CheckIcon, DownloadIcon, ExternalLinkIcon, ShieldOffIcon, Trash2Icon, WifiIcon } from "lucide-react"
import type { MenuAction } from "@/components/app/action-menu"
import { controlURL } from "@/lib/api"
import type { DeviceAction } from "@/lib/device-actions"
import type { Device } from "@/types"

/** A device's actions, as one list for its row's menus and its inspector. */
export function deviceMenu(d: Device, run: (action: DeviceAction, device: Device) => void): MenuAction[] {
  const list: MenuAction[] = []
  if (d.status === "approved" && d.online && d.compatible)
    list.push({
      label: "Open control",
      icon: <ExternalLinkIcon />,
      onSelect: () => window.open(controlURL(d.id), "_blank", "noopener"),
    })
  if (d.status === "pending") list.push({ label: "Approve", icon: <CheckIcon />, onSelect: () => run("approve", d) })
  if (d.status === "approved" && d.online && d.update_available)
    list.push({ label: "Update…", icon: <DownloadIcon />, onSelect: () => run("update", d) })
  if (d.status === "approved" && d.online && d.features.includes("network.local_access_policy"))
    list.push({ label: "Local network access…", icon: <WifiIcon />, onSelect: () => run("local-access", d) })
  if (list.length) list.push("separator")
  if (d.status !== "revoked")
    list.push({ label: "Revoke access…", icon: <ShieldOffIcon />, destructive: true, onSelect: () => run("revoke", d) })
  list.push({ label: "Delete…", icon: <Trash2Icon />, destructive: true, onSelect: () => run("delete", d) })
  return list
}
