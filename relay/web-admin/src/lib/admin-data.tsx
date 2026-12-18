import {
  createContext,
  useCallback,
  useContext,
  useEffect,
  useMemo,
  useState,
  type ReactNode,
} from "react"
import { toast } from "@/lib/toast"
import { api, ApiError } from "@/lib/api"
import { errorText } from "@/lib/errors"
import { guestAPI, type GuestGrant } from "@/lib/guestAccess"
import { deviceCounts, type DeviceCounts } from "@/lib/online"
import type {
  AuditEntry,
  Controller,
  Device,
  EnrollmentSummary,
  RelayStatus,
  Session,
} from "@/types"

/*
 * Everything the console shows about the relay, loaded and kept fresh in
 * one place. Live state (devices, sessions, controllers, enrollments,
 * status) polls every 10 s while signed in; the heavier activity feed every
 * 30 s; guest links with the live state but on their own, so a relay
 * without guest support still shows everything else.
 *
 * A failed request is not a sign-out: only a 401 is. While the relay
 * restarts (an update, a reboot) the boot screen keeps retrying with the
 * session cookie in place. Once signed in, a poll that cannot reach the
 * relay keeps the last data on screen and marks the connection
 * `unreachable`; the shell greys the page and offers a retry, and the next
 * poll that gets through clears it.
 */

const LIVE_POLL_MS = 10_000
const AUDIT_POLL_MS = 30_000
const RETRY_MS = 3_000
// The response is bounded by the real row count and the list is
// virtualized, so a long history is cheap to hold.
export const AUDIT_LIMIT = 10_000

export type AuthState = "checking" | "reconnecting" | "signed-in" | "signed-out"

export type AuditStatus = "loading" | "ready" | "error"

/** Whether the last poll reached the relay. */
export type Connection = "live" | "unreachable"

export type AdminData = {
  auth: AuthState
  devices: Device[]
  sessions: Session[]
  enrollments: EnrollmentSummary[]
  controllers: Controller[]
  grants: GuestGrant[]
  audit: AuditEntry[]
  /**
   * Whether the audit log has loaded: "loading" until the first answer,
   * "error" when the last request failed (`audit` keeps what it had).
   */
  auditStatus: AuditStatus
  status: RelayStatus | null
  /** Device totals by the one definition of online (lib/online). */
  counts: DeviceCounts
  connection: Connection
  /** When live state last loaded (ms), for "showing data from …". */
  loadedAt: number | null
  /** True until the first full load after signing in. */
  loading: boolean
  /** True while a refresh the person asked for is running. */
  refreshing: boolean
  /** Reloads live state; `silent` skips the spinner and error toast. */
  reload: (options?: { silent?: boolean }) => Promise<void>
  reloadAudit: () => void
  /** Everything at once, as the Refresh button does. */
  refresh: () => void
  /**
   * Reports a failed action: a 401 signs out, anything else becomes a toast
   * in words (see lib/errors).
   */
  handleError: (error: unknown, fallback?: string) => void
  /** After a successful sign-in. */
  signedIn: () => void
  /** Signs this browser out and forgets what was loaded. */
  signOut: () => Promise<void>
  /** This session ended elsewhere (revoked): show the sign-in screen. */
  signedOut: () => void
  revokeSession: (id: string) => Promise<void>
  revokeOtherSessions: () => Promise<void>
}

const Context = createContext<AdminData | null>(null)

type Live = Pick<
  AdminData,
  "devices" | "sessions" | "enrollments" | "controllers" | "status"
>

const EMPTY: Live = {
  devices: [],
  sessions: [],
  enrollments: [],
  controllers: [],
  status: null,
}

async function fetchLive(): Promise<Live> {
  const [d, s, e, c, st] = await Promise.all([
    api.devices(),
    api.sessions(),
    api.enrollments(),
    api.controllers(),
    api.status(),
  ])
  return {
    devices: d.devices || [],
    sessions: s.sessions || [],
    enrollments: e.enrollments || [],
    controllers: c.controllers || [],
    status: st,
  }
}

export function AdminDataProvider({ children }: { children: ReactNode }) {
  const [auth, setAuth] = useState<AuthState>("checking")
  const [live, setLive] = useState<Live>(EMPTY)
  const [grants, setGrants] = useState<GuestGrant[]>([])
  const [audit, setAudit] = useState<AuditEntry[]>([])
  const [auditStatus, setAuditStatus] = useState<AuditStatus>("loading")
  const [loading, setLoading] = useState(true)
  const [refreshing, setRefreshing] = useState(false)
  const [connection, setConnection] = useState<Connection>("live")
  const [loadedAt, setLoadedAt] = useState<number | null>(null)

  const loadGrants = useCallback(() => {
    guestAPI
      .list()
      .then((r) => setGrants(r.grants || []))
      .catch(() => {})
  }, [])

  const reload = useCallback(
    async ({ silent }: { silent?: boolean } = {}) => {
      if (!silent) setRefreshing(true)
      try {
        setLive(await fetchLive())
        setAuth("signed-in")
        setConnection("live")
        setLoadedAt(Date.now())
        loadGrants()
      } catch (err) {
        if (err instanceof ApiError && err.status === 401) setAuth("signed-out")
        else {
          setConnection("unreachable")
          if (!silent) toast.error(errorText(err, "Could not load the relay."))
        }
      } finally {
        setLoading(false)
        setRefreshing(false)
      }
    },
    [loadGrants]
  )

  const reloadAudit = useCallback(() => {
    api
      .audit(AUDIT_LIMIT)
      .then((r) => {
        setAudit(r.audit || [])
        setAuditStatus("ready")
      })
      .catch((err) => {
        if (err instanceof ApiError && err.status === 401) return
        setAuditStatus("error")
      })
  }, [])

  // The first load. A restart is not a logout: keep the cookie and retry a
  // transient outage, including when the page opens during a server update.
  useEffect(() => {
    let cancelled = false
    let retry: ReturnType<typeof setTimeout>
    async function probe() {
      try {
        const next = await fetchLive()
        if (cancelled) return
        setLive(next)
        setAuth("signed-in")
        setConnection("live")
        setLoadedAt(Date.now())
        loadGrants()
      } catch (err) {
        if (cancelled) return
        if (err instanceof ApiError && err.status === 401) setAuth("signed-out")
        else {
          setAuth((a) => (a === "checking" ? "reconnecting" : a))
          retry = setTimeout(probe, RETRY_MS)
        }
      } finally {
        if (!cancelled) setLoading(false)
      }
    }
    void probe()
    return () => {
      cancelled = true
      clearTimeout(retry)
    }
  }, [loadGrants])


  useEffect(() => {
    if (auth !== "signed-in") return
    const id = window.setInterval(() => void reload({ silent: true }), LIVE_POLL_MS)
    return () => window.clearInterval(id)
  }, [auth, reload])

  useEffect(() => {
    if (auth !== "signed-in") return
    reloadAudit()
    const id = window.setInterval(reloadAudit, AUDIT_POLL_MS)
    return () => window.clearInterval(id)
  }, [auth, reloadAudit])

  const forget = useCallback(() => {
    setLive(EMPTY)
    setGrants([])
    setAudit([])
    setAuditStatus("loading")
    setConnection("live")
    setLoadedAt(null)
  }, [])

  const signedOut = useCallback(() => {
    setAuth("signed-out")
    forget()
  }, [forget])

  const handleError = useCallback(
    (err: unknown, fallback?: string) => {
      if (err instanceof ApiError && err.status === 401) {
        signedOut()
        return
      }
      toast.error(errorText(err, fallback))
    },
    [signedOut]
  )

  const signedIn = useCallback(() => {
    setLoading(true)
    void reload({ silent: true })
  }, [reload])

  const signOut = useCallback(async () => {
    try {
      await api.logout()
    } catch {
      /* the cookie is cleared or already invalid either way */
    }
    signedOut()
  }, [signedOut])

  const revokeSession = useCallback(
    async (id: string) => {
      try {
        const r = await api.revokeSession(id)
        if (r.current_revoked) return signedOut()
        toast.success("Session revoked")
        await reload({ silent: true })
      } catch (err) {
        handleError(err)
      }
    },
    [handleError, reload, signedOut]
  )

  const revokeOtherSessions = useCallback(async () => {
    try {
      const r = await api.revokeOtherSessions()
      const n = r.revoked ?? 0
      toast.success(`Revoked ${n} other session${n === 1 ? "" : "s"}`)
      await reload({ silent: true })
    } catch (err) {
      handleError(err)
    }
  }, [handleError, reload])

  const refresh = useCallback(() => {
    void reload()
    reloadAudit()
  }, [reload, reloadAudit])

  const counts = useMemo(() => deviceCounts(live.devices), [live.devices])

  const value = useMemo<AdminData>(
    () => ({
      auth,
      ...live,
      counts,
      connection,
      loadedAt,
      grants,
      audit,
      auditStatus,
      loading,
      refreshing,
      reload,
      reloadAudit,
      refresh,
      handleError,
      signedIn,
      signOut,
      signedOut,
      revokeSession,
      revokeOtherSessions,
    }),
    [
      auth,
      live,
      counts,
      connection,
      loadedAt,
      grants,
      audit,
      auditStatus,
      loading,
      refreshing,
      reload,
      reloadAudit,
      refresh,
      handleError,
      signedIn,
      signOut,
      signedOut,
      revokeSession,
      revokeOtherSessions,
    ]
  )

  return <Context.Provider value={value}>{children}</Context.Provider>
}

export function useAdminData(): AdminData {
  const ctx = useContext(Context)
  if (!ctx) throw new Error("useAdminData must be used inside AdminDataProvider")
  return ctx
}
