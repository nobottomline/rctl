import {
  createContext,
  useCallback,
  useContext,
  useEffect,
  useMemo,
  useRef,
  useState,
  type ReactNode,
} from "react"
import { toast } from "@/lib/toast"
import { api, ApiError } from "@/lib/api"
import { errorText } from "@/lib/errors"
import { guestAPI, type GuestGrant } from "@/lib/guestAccess"
import { forgetDeviceShapes, pruneDeviceShapes } from "@/lib/device-shape"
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
 *
 * Signing out, or any 401, forgets everything loaded: this state, and the
 * module state registered with onForget (activity filters and history, the
 * relay update dot, remembered device shapes).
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
  /**
   * Reloads live state; `silent` skips the spinner and error toast. An
   * answer older than one already shown, or from an ended session, is
   * dropped.
   */
  reload: (options?: { silent?: boolean }) => Promise<LoadResult>
  reloadAudit: () => void
  /** Everything at once, as the Refresh button does. */
  refresh: () => void
  /**
   * Reports a failed action: a 401 signs out, anything else becomes a toast
   * in words (see lib/errors).
   */
  handleError: (error: unknown, fallback?: string) => void
  /** After a successful sign-in: the first load, and how it went. */
  signedIn: () => Promise<LoadResult>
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

/** What a load came to: the data is on screen, or why it is not. */
export type LoadResult = { ok: true } | { ok: false; error: unknown }

// Module state with a lifetime of one signed-in session (a filter, a cache)
// registers here to be dropped when the console forgets what it loaded.
const forgetters = new Set<() => void>()

/** Runs `reset` whenever the console signs out or loses its session. */
export function onForget(reset: () => void): () => void {
  forgetters.add(reset)
  return () => {
    forgetters.delete(reset)
  }
}

const isUnauthorized = (err: unknown) => err instanceof ApiError && err.status === 401

type Stream = "live" | "grants" | "audit"
/** A request in flight: its place in its stream, and the session it belongs to. */
type Ticket = { stream: Stream; n: number; epoch: number }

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

  /*
   * Answers can come back out of order: a 10 s poll sent before an action's
   * reload may land after it, and one sent before a sign-out may land after
   * it. Each request takes a ticket; an answer is applied only if it is
   * newer than the last one applied in its stream and belongs to the
   * current session (the epoch moves on every sign-out and 401).
   */
  const epoch = useRef(0)
  const issued = useRef<Record<Stream, number>>({ live: 0, grants: 0, audit: 0 })
  const applied = useRef<Record<Stream, number>>({ live: 0, grants: 0, audit: 0 })
  const take = useCallback(
    (stream: Stream): Ticket => ({ stream, n: ++issued.current[stream], epoch: epoch.current }),
    []
  )
  const current = useCallback((t: Ticket) => t.epoch === epoch.current, [])
  // Newer than what is on screen, in this session: apply it.
  const fresh = useCallback(
    (t: Ticket) => t.epoch === epoch.current && t.n > applied.current[t.stream],
    []
  )
  const accept = useCallback((t: Ticket) => {
    applied.current[t.stream] = t.n
  }, [])

  const forget = useCallback(() => {
    epoch.current++
    setLive(EMPTY)
    setGrants([])
    setAudit([])
    setAuditStatus("loading")
    setConnection("live")
    setLoadedAt(null)
    forgetDeviceShapes()
    for (const reset of forgetters) reset()
  }, [])

  const signedOut = useCallback(() => {
    setAuth("signed-out")
    forget()
  }, [forget])

  const handleError = useCallback(
    (err: unknown, fallback?: string) => {
      if (isUnauthorized(err)) {
        signedOut()
        return
      }
      toast.error(errorText(err, fallback))
    },
    [signedOut]
  )

  const loadGrants = useCallback(() => {
    const t = take("grants")
    guestAPI.list().then(
      (r) => {
        if (!fresh(t)) return
        accept(t)
        setGrants(r.grants || [])
      },
      (err) => {
        // A relay without guest links answers 404; only a 401 matters here.
        if (isUnauthorized(err) && current(t)) signedOut()
      }
    )
  }, [take, fresh, accept, current, signedOut])

  /** Puts a live answer on screen, if it is still the newest. */
  const applyLive = useCallback(
    (t: Ticket, next: Live): boolean => {
      if (!fresh(t)) return false
      accept(t)
      setLive(next)
      setAuth("signed-in")
      setConnection("live")
      setLoadedAt(Date.now())
      pruneDeviceShapes(next.devices.map((d) => d.id))
      loadGrants()
      return true
    },
    [fresh, accept, loadGrants]
  )

  const reload = useCallback(
    async ({ silent }: { silent?: boolean } = {}): Promise<LoadResult> => {
      const t = take("live")
      if (!silent) setRefreshing(true)
      try {
        applyLive(t, await fetchLive())
        return { ok: true }
      } catch (err) {
        // From a session that has ended since: nothing to report.
        if (current(t)) {
          if (isUnauthorized(err)) signedOut()
          else if (t.n > applied.current.live) {
            setConnection("unreachable")
            if (!silent) toast.error(errorText(err, "Could not load the relay."))
          }
        }
        return { ok: false, error: err }
      } finally {
        if (current(t)) setLoading(false)
        if (!silent) setRefreshing(false)
      }
    },
    [take, applyLive, current, signedOut]
  )

  const reloadAudit = useCallback(() => {
    const t = take("audit")
    api.audit(AUDIT_LIMIT).then(
      (r) => {
        if (!fresh(t)) return
        accept(t)
        setAudit(r.audit || [])
        setAuditStatus("ready")
      },
      (err) => {
        if (!current(t)) return
        if (isUnauthorized(err)) signedOut()
        else if (t.n > applied.current.audit) setAuditStatus("error")
      }
    )
  }, [take, fresh, accept, current, signedOut])

  // The first load. A restart is not a logout: keep the cookie and retry a
  // transient outage, including when the page opens during a server update.
  useEffect(() => {
    let cancelled = false
    let retry: ReturnType<typeof setTimeout>
    async function probe() {
      const t = take("live")
      try {
        const next = await fetchLive()
        if (!cancelled) applyLive(t, next)
      } catch (err) {
        if (cancelled || !current(t)) return
        if (isUnauthorized(err)) signedOut()
        else {
          setAuth((a) => (a === "checking" ? "reconnecting" : a))
          retry = setTimeout(probe, RETRY_MS)
        }
      } finally {
        if (!cancelled && current(t)) setLoading(false)
      }
    }
    void probe()
    return () => {
      cancelled = true
      clearTimeout(retry)
    }
  }, [take, applyLive, current, signedOut])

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

  const signedIn = useCallback(async (): Promise<LoadResult> => {
    setLoading(true)
    const result = await reload({ silent: true })
    if (!result.ok) setLoading(false)
    return result
  }, [reload])

  const signOut = useCallback(async () => {
    // Whatever is in flight now belongs to the session being ended.
    epoch.current++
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
