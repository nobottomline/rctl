import { toast } from "./toast"

/**
 * The relay's answer to a revocation or a permission change: whether every
 * device confirmed that the sessions it closed are gone.
 */
export interface DisconnectResult {
  disconnect_confirmed: boolean
}

/**
 * Says what the relay could confirm. Access is blocked at the relay either
 * way; without the device's word, its lease is what ends the session.
 */
export function reportDisconnect(result: DisconnectResult, done: string) {
  if (result.disconnect_confirmed) toast.success(done)
  else
    toast.warning("Access blocked. The device hasn’t confirmed the disconnect yet", {
      description: "Its lease ends the session within about 20 seconds.",
    })
}
