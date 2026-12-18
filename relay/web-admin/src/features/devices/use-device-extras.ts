import { useCallback, useEffect, useRef, useState } from "react"
import { api } from "@/lib/api"
import { onDeviceActionDone } from "@/lib/device-actions"
import type { DeviceInfo, DiagnosticsResponse, LocalAccessStatus, UpdateStatus } from "@/types"
import { updateRunning } from "./facts"

/*
 * What the inspector asks the device itself, through the relay tunnel.
 * Each request runs once per opening (and again when the device comes back
 * online, or when asked to), never on the 10 s poll: the poll carries the
 * relay's record, these carry the device's own report.
 */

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
      (error: unknown) =>
        !cancelled &&
        setResult((prev) => ({ key: request, data: prev?.data ?? null, error, successes: prev?.successes ?? 0 }))
    )
    return () => {
      cancelled = true
    }
    // `fetch` is a fresh closure each render; the request key says when to run.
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

/**
 * The device's update job (/v1/update_status). Asked once on opening; while
 * a job runs, or after one is started from here, it is asked every 2 s,
 * and the asking stops when the job ends. A device that drops off
 * mid-install (it restarts on the new package) keeps its last answer on
 * screen until it is back.
 */
export function useUpdateStatus(id: string, enabled: boolean, onFinished: () => void) {
  const [status, setStatus] = useState<UpdateStatus | null>(null)
  const [asked, setAsked] = useState(false)
  // Bumped when an update starts from here, to (re)start watching.
  const [kick, setKick] = useState(0)
  const [starting, setStarting] = useState(false)
  const finished = useRef(onFinished)
  useEffect(() => {
    finished.current = onFinished
  })

  useEffect(
    () =>
      onDeviceActionDone((done) => {
        if (done.deviceId !== id || done.action !== "update") return
        setStarting(true)
        setKick((n) => n + 1)
      }),
    [id]
  )

  useEffect(() => {
    if (!enabled) return
    let cancelled = false
    let timer = 0
    const watchUntil = kick ? Date.now() + UPDATE_START_GRACE_MS : 0
    let sawRunning = false
    const again = () => {
      timer = window.setTimeout(ask, UPDATE_POLL_MS)
    }
    function ask() {
      api.updateStatus(id).then(
        (next) => {
          if (cancelled) return
          setAsked(true)
          const running = updateRunning(next)
          if (running) {
            sawRunning = true
            setStarting(false)
          }
          // Idle right after a running job is the device back on its new
          // package with the job file gone: keep the last word.
          if (!(sawRunning && next.phase === "idle")) setStatus(next)
          if (sawRunning && next.terminal) {
            finished.current()
            if (next.phase !== "idle") return
          }
          if (running || (!sawRunning && Date.now() < watchUntil)) again()
          else setStarting(false)
        },
        () => {
          if (cancelled) return
          setAsked(true)
          // Unreachable mid-install is expected; keep asking while it runs.
          if (sawRunning || Date.now() < watchUntil) again()
        }
      )
    }
    ask()
    return () => {
      cancelled = true
      window.clearTimeout(timer)
    }
  }, [id, enabled, kick])

  return { status, loading: enabled && !asked, starting }
}
