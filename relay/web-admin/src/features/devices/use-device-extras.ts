import { useCallback, useEffect, useRef, useState } from "react"
import { useAdminData } from "@/lib/admin-data"
import { api, ApiError } from "@/lib/api"
import { onDeviceActionDone } from "@/lib/device-actions"
import type { DeviceInfo, DiagnosticsResponse, LocalAccessStatus, UpdateStatus } from "@/types"
import { updateRunning } from "./facts"

/*
 * What the inspector asks the device itself, through the relay tunnel.
 * Each request runs once per opening (and again when the device comes back
 * online, or when asked to), never on the 10 s poll: the poll carries the
 * relay's record, these carry the device's own report. A 401 from any of
 * them signs out (useAdminData's handleError) and stops the asking.
 */

const unauthorized = (err: unknown) => err instanceof ApiError && err.status === 401

export type Fetched<T> = {
  data: T | null
  /** No answer yet for the current request. */
  loading: boolean
  error: unknown
  retry: () => void
  /** How many requests have succeeded so far. */
  successes: number
}

/**
 * One device request, keyed: it runs whenever `enabled` turns on or the key
 * changes, and `retry` runs it again. Results arrive in promise callbacks,
 * so nothing sets state synchronously inside the effect.
 */
function useDeviceRequest<T>(key: string, enabled: boolean, fetch: () => Promise<T>): Fetched<T> {
  const { handleError } = useAdminData()
  const [attempt, setAttempt] = useState(0)
  const [result, setResult] = useState<{ key: string; data: T | null; error: unknown; successes: number } | null>(null)
  const request = `${key}#${attempt}`
  useEffect(() => {
    if (!enabled) return
    let cancelled = false
    fetch().then(
      (data) =>
        !cancelled &&
        setResult((prev) => ({ key: request, data, error: null, successes: (prev?.successes ?? 0) + 1 })),
      (error: unknown) => {
        if (cancelled) return
        if (unauthorized(error)) return handleError(error)
        setResult((prev) => ({ key: request, data: prev?.data ?? null, error, successes: prev?.successes ?? 0 }))
      }
    )
    return () => {
      cancelled = true
    }
    // `fetch` is a fresh closure each render and handleError is stable; the
    // request key says when to run.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [request, enabled])
  const retry = useCallback(() => setAttempt((n) => n + 1), [])
  const current = result?.key === request
  const sameRecord = !!result && result.key.startsWith(`${key}#`)
  return {
    // Asking again keeps the last answer on screen until the new one lands.
    data: enabled && sameRecord ? result.data : null,
    loading: enabled && !current,
    error: enabled && current ? result.error : null,
    retry,
    successes: sameRecord ? result.successes : 0,
  }
}

/** The device's live report (/v1/deviceinfo): model, iOS, battery, storage, display. */
export function useDeviceReport(id: string, reachable: boolean) {
  return useDeviceRequest<DeviceInfo>(`info:${id}`, reachable, () => api.deviceInfo(id))
}

/** The heavier diagnostics, only once the disclosure is opened. */
export function useDiagnostics(id: string, wanted: boolean) {
  return useDeviceRequest<DiagnosticsResponse>(`diag:${id}`, wanted, () => api.diagnostics(id))
}

// The device restarts its listener after a policy change and reconnects.
const POLICY_RECHECK_MS = 5000
const POLICY_RECHECKS = 4

/**
 * The device's local network policy. A change applied from the dialog shows
 * at once (asking the device right away would fail: it is restarting its
 * listener), and stands until the device confirms it in a later answer.
 */
export function useLocalPolicy(id: string, enabled: boolean) {
  const fetched = useDeviceRequest<LocalAccessStatus>(`local:${id}`, enabled, () => api.localAccess(id))
  const [applied, setApplied] = useState<{ lan: boolean; successes: number } | null>(null)
  const { retry, successes } = fetched
  const successesRef = useRef(successes)
  useEffect(() => {
    successesRef.current = successes
  })
  useEffect(() => {
    const timers: number[] = []
    const off = onDeviceActionDone((done) => {
      if (done.deviceId !== id || done.action !== "local-access") return
      setApplied({ lan: done.lan, successes: successesRef.current })
      for (let i = 1; i <= POLICY_RECHECKS; i++) timers.push(window.setTimeout(retry, i * POLICY_RECHECK_MS))
    })
    return () => {
      off()
      for (const t of timers) window.clearTimeout(t)
    }
  }, [id, retry])
  // Waiting for the device to confirm a change made here.
  const waiting = !!applied && successes <= applied.successes
  return {
    ...fetched,
    lan: waiting ? applied.lan : fetched.data ? fetched.data.enabled : null,
    restarting: waiting || !!fetched.data?.restarting,
    listen: waiting ? undefined : fetched.data?.listen,
  }
}

const UPDATE_POLL_MS = 2000
// After starting an update here, how long to wait for the device to report the job.
const UPDATE_START_GRACE_MS = 60_000

/** What one watch has seen of a job. */
type Watch = {
  /** Device and start it belongs to: `${id}#${kick}`. */
  key: string
  sawRunning: boolean
  /** Until when to keep asking for a job that has not shown yet (ms). */
  until: number
  /** The job started from here, when known. */
  jobId?: string
  /** A terminal answer arrived: nothing more to ask. */
  done: boolean
}

/**
 * The device's update job (/v1/update_status). Asked once on opening; while
 * a job runs, or after one is started from here, it is asked every 2 s,
 * and the asking stops at the first terminal answer for that job.
 *
 * A device drops off mid-install (it restarts on the new package), which
 * turns `enabled` off and on again. What the watch has seen (a running job,
 * the grace window after a start) survives that and is reset only for
 * another device or another start, so the device coming back idle, its job
 * file gone, never replaces the job's last word.
 */
export function useUpdateStatus(id: string, enabled: boolean, onFinished: () => void) {
  const { handleError } = useAdminData()
  const [status, setStatus] = useState<UpdateStatus | null>(null)
  const [asked, setAsked] = useState(false)
  // Bumped when an update starts from here, to (re)start watching.
  const [kick, setKick] = useState<{ n: number; jobId?: string }>({ n: 0 })
  const [starting, setStarting] = useState(false)
  const finished = useRef(onFinished)
  useEffect(() => {
    finished.current = onFinished
  })
  const watch = useRef<Watch>({ key: "", sawRunning: false, until: 0, done: false })
  const shown = useRef<UpdateStatus | null>(null)

  useEffect(
    () =>
      onDeviceActionDone((done) => {
        if (done.deviceId !== id || done.action !== "update") return
        setStarting(true)
        setKick((k) => ({ n: k.n + 1, jobId: done.jobId }))
      }),
    [id]
  )

  useEffect(() => {
    if (!enabled) return
    const key = `${id}#${kick.n}`
    if (watch.current.key !== key)
      watch.current = {
        key,
        sawRunning: false,
        until: kick.n ? Date.now() + UPDATE_START_GRACE_MS : 0,
        jobId: kick.jobId,
        done: false,
      }
    const w = watch.current
    if (w.done) return
    let cancelled = false
    let timer = 0
    const again = () => {
      timer = window.setTimeout(ask, UPDATE_POLL_MS)
    }
    function ask() {
      api.updateStatus(id).then(
        (next) => {
          if (cancelled) return
          setAsked(true)
          const graceful = !w.sawRunning && Date.now() < w.until
          // Right after a start the device may still report the job before
          // it (or none): not this job's answer yet.
          const otherJob = !!w.jobId && !!next.job_id && next.job_id !== w.jobId
          const early = graceful && (otherJob || next.phase === "idle" || (next.terminal && !w.jobId))
          if (early) return again()
          const running = updateRunning(next)
          if (running) {
            w.sawRunning = true
            setStarting(false)
          }
          // Idle after a job's last word is the device back on its new
          // package with the job file gone: keep the last word. Idle after
          // a phase that was not the last word (it went quiet mid-install)
          // ends the job without one: show idle, not a step that is over.
          const last = shown.current
          if (!(next.phase === "idle" && last?.terminal && last.phase !== "idle")) {
            shown.current = next
            setStatus(next)
          }
          if (next.terminal || (next.phase === "idle" && w.sawRunning)) {
            w.done = true
            setStarting(false)
            if (w.sawRunning || kick.n) finished.current()
            return
          }
          if (running || Date.now() < w.until) again()
          else setStarting(false)
        },
        (err: unknown) => {
          if (cancelled) return
          if (unauthorized(err)) {
            w.done = true
            return handleError(err)
          }
          setAsked(true)
          // Unreachable mid-install is expected; keep asking while it runs.
          if (w.sawRunning || Date.now() < w.until) again()
        }
      )
    }
    ask()
    return () => {
      cancelled = true
      window.clearTimeout(timer)
    }
  }, [id, enabled, kick, handleError])

  return { status, loading: enabled && !asked, starting }
}
