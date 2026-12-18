import type { ReactNode } from "react"
import { WifiIcon, WifiOffIcon } from "lucide-react"
import { DetailGroup, DetailRow } from "@/components/app/detail"
import { Button } from "@/components/ui/button"
import { errorText } from "@/lib/errors"
import type { Device } from "@/types"
import { LOCAL_POLICY_FEATURE } from "./facts"
import { Pending } from "./pending"
import { useLocalPolicy } from "./use-device-extras"

/*
 * Whether the device accepts direct connections on the local network, or
 * answers through the relay alone. Relay only is a deliberate, persisted
 * policy: it is shown here as a fact, and changed only through the dialog
 * that asks, then confirms that choice on its own (lib/device-actions).
 * Never a switch flipped in passing: LAN access is the recovery path when
 * the relay is gone.
 */
export function LocalNetworkGroup({
  device,
  reachable,
  onChange,
}: {
  device: Device
  reachable: boolean
  onChange: () => void
}) {
  const supported = device.features.includes(LOCAL_POLICY_FEATURE)
  const canAsk = supported && reachable && device.compatible
  const policy = useLocalPolicy(device.id, canAsk)
  const waiting = policy.loading && policy.lan === null

  let mode: ReactNode
  const quiet = (text: string) => <span className="text-muted-foreground">{text}</span>
  if (device.status === "pending") mode = quiet("Known once approved")
  else if (!supported) mode = quiet("Not offered by this software")
  else if (!device.online) mode = quiet("Known while it’s online")
  else if (!canAsk) mode = quiet("Not available on this software")
  else if (waiting) mode = <Pending width="w-28" />
  else if (policy.lan === null)
    mode = <span className="text-muted-foreground">{errorText(policy.error, "The device didn’t answer.")}</span>
  else
    mode = (
      <span className="inline-flex items-center justify-end gap-1.5">
        {policy.lan ? (
          <WifiIcon aria-hidden className="size-3.5 text-muted-foreground" />
        ) : (
          <WifiOffIcon aria-hidden className="size-3.5 text-warning" />
        )}
        {policy.lan ? "LAN and relay" : "Relay only"}
      </span>
    )

  return (
    <DetailGroup
      title="Local network"
      action={
        supported && device.status === "approved" && (
          <Button
            variant="ghost"
            size="sm"
            disabled={!canAsk || policy.restarting}
            onClick={onChange}
            className="-mr-2 h-7 text-[12.5px] text-muted-foreground"
          >
            Change…
          </Button>
        )
      }
    >
      <DetailRow label="Direct access">{mode}</DetailRow>
      {canAsk && policy.lan !== null && (
        <DetailRow label="Listening on" mono>
          {policy.restarting ? <span className="font-sans text-muted-foreground">Restarting…</span> : policy.listen}
        </DetailRow>
      )}
      {canAsk && policy.lan === false && !policy.restarting && (
        <div className="py-2 text-[12.5px] leading-relaxed text-muted-foreground">
          Direct Wi-Fi and USB connections are off. The device answers only through this relay.
        </div>
      )}
    </DetailGroup>
  )
}
