import { useEffect, useSyncExternalStore } from "react"
import { onForget, useAdminData } from "@/lib/admin-data"
import { api, ApiError } from "@/lib/api"
import type { HostUpdateStatus } from "@/types"

/*
 * Whether a newer relay is waiting, for the avatar's dot and the overview's
 * attention tray. Checked once a minute while something shows it; the
 * Server updates tab polls the updater itself, much faster, only while open.
 * A 401 stops the clock and signs out; signing out forgets the answer.
 */

const POLL_MS = 60_000

let status: HostUpdateStatus | null = null
let timer = 0
const listeners = new Set<() => void>()
// The mounted readers' way to report a lost session (useAdminData's handleError).
let reportUnauthorized: ((err: unknown) => void) | null = null
// Bumped on sign-out: an answer asked for in an earlier session is dropped,
// so it can neither show a dot nor sign out the session that followed.
let session = 0

function stop() {
  if (timer) window.clearInterval(timer)
  timer = 0
}

function setStatus(next: HostUpdateStatus | null) {
  status = next
  for (const l of listeners) l()
}

onForget(() => {
  session++
  stop()
  if (status) setStatus(null)
})

async function check() {
  const asked = session
  try {
    const next = await api.hostUpdates()
    if (asked !== session) return
    if (
      next.available !== status?.available ||
      next.latest !== status?.latest ||
      next.installed !== status?.installed
    )
      setStatus(next)
  } catch (err) {
    if (asked !== session) return
    if (err instanceof ApiError && err.status === 401) {
      stop()
      reportUnauthorized?.(err)
    }
    /* otherwise not managed by the setup wizard, or restarting: no dot */
  }
}

function subscribe(listener: () => void) {
  listeners.add(listener)
  return () => listeners.delete(listener)
}

/** The relay version waiting to be installed, and the one running now. */
export function useRelayUpdate(): { latest: string; installed: string } | null {
  const { handleError } = useAdminData()
  useEffect(() => {
    reportUnauthorized = handleError
  }, [handleError])
  useEffect(() => {
    if (!timer) {
      void check()
      timer = window.setInterval(() => void check(), POLL_MS)
    }
    return () => {
      // The last reader stops the clock.
      queueMicrotask(() => {
        if (!listeners.size) stop()
      })
    }
  }, [])
  const s = useSyncExternalStore(subscribe, () => status)
  return s?.available && s.latest ? { latest: s.latest, installed: s.installed } : null
}

/** Asks again now (after an update was started or finished). */
export function recheckRelayUpdate() {
  void check()
}
