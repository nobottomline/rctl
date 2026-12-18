import { useState } from "react"
import { BanIcon, Trash2Icon } from "lucide-react"
import { ConfirmDialog } from "@/components/app/confirm-dialog"
import { useAdminData } from "@/lib/admin-data"
import { guestAPI, type GuestDisconnectResult, type GuestGrant } from "@/lib/guestAccess"
import { toast } from "@/lib/toast"
import { grantTitle } from "./guest-state"

/*
 * Revoke and delete, asked first, from a row's menu, the page header or
 * the inspector. Each place renders its own `dialog`.
 */

type Asking =
  | { kind: "revoke" | "delete"; grant: GuestGrant }
  | { kind: "revoke-all"; count: number }

/**
 * Says what the relay could confirm. Access is blocked at the relay either
 * way; without the device's word, its lease is what ends the session.
 */
export function reportDisconnect(result: GuestDisconnectResult, done: string) {
  if (result.disconnect_confirmed) toast.success(done)
  else
    toast.warning("Access blocked. The device hasn’t confirmed the disconnect yet", {
      description: "Its lease ends the session within about 20 seconds.",
    })
}

export function useGuestActions({ onDeleted }: { onDeleted?: (id: string) => void } = {}) {
  const { reload, reloadAudit, handleError } = useAdminData()
  const [asking, setAsking] = useState<Asking | null>(null)
  const [pending, setPending] = useState(false)

  async function confirm() {
    if (!asking) return
    setPending(true)
    try {
      if (asking.kind === "revoke") {
        reportDisconnect(await guestAPI.revoke(asking.grant.id), "Access revoked")
      } else if (asking.kind === "revoke-all") {
        reportDisconnect(await guestAPI.revokeAll(), "All guest links revoked")
      } else {
        await guestAPI.remove(asking.grant.id)
        toast.success("Guest link deleted")
        onDeleted?.(asking.grant.id)
      }
      setAsking(null)
      await reload({ silent: true })
      reloadAudit()
    } catch (err) {
      handleError(err)
      // A link that changed meanwhile (ended, deleted elsewhere) shows as it is now.
      void reload({ silent: true })
    } finally {
      setPending(false)
    }
  }

  const name = asking && asking.kind !== "revoke-all" ? grantTitle(asking.grant) : ""
  const copy =
    asking?.kind === "revoke"
      ? {
          title: `Revoke “${name}”?`,
          description:
            asking.grant.connections > 0
              ? "The guest is disconnected and the link stops working for good."
              : "The link stops working for good. To share again, create a new one.",
          confirm: "Revoke access",
          icon: <BanIcon />,
        }
      : asking?.kind === "revoke-all"
        ? {
            title: "Revoke every guest link?",
            description: `${asking.count} link${asking.count === 1 ? "" : "s"} stop working and every connected guest is disconnected.`,
            confirm: "Revoke all",
            icon: <BanIcon />,
          }
        : {
            title: `Delete “${name}”?`,
            description: "It leaves this list. Activity keeps its record.",
            confirm: "Delete",
            icon: <Trash2Icon />,
          }

  const dialog = (
    <ConfirmDialog
      open={!!asking}
      onOpenChange={(o) => !o && setAsking(null)}
      pending={pending}
      destructive
      icon={copy.icon}
      title={copy.title}
      description={copy.description}
      confirmLabel={copy.confirm}
      onConfirm={confirm}
    />
  )

  return {
    revoke: (grant: GuestGrant) => setAsking({ kind: "revoke", grant }),
    remove: (grant: GuestGrant) => setAsking({ kind: "delete", grant }),
    revokeAll: (count: number) => setAsking({ kind: "revoke-all", count }),
    dialog,
  }
}
