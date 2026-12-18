import { useCallback, useEffect, useLayoutEffect, useMemo, useState, useSyncExternalStore } from "react"
import { useAdminData, AUDIT_LIMIT, onForget } from "@/lib/admin-data"
import { api, ApiError } from "@/lib/api"
import { NO_FILTERS, type Filters } from "@/features/activity/model"
import type { AuditEntry } from "@/types"

/*
 * The activity page's own state, kept outside the page so it survives a
 * trip to another tab (Inspect device, then back): the filters, and the
 * older history loaded past the newest AUDIT_LIMIT rows the console polls.
 *
 * Older pages come from GET /api/admin/audit?before_id=. A relay without
 * paging ignores the parameter and answers with the newest rows; then the
 * page asks once for everything the relay keeps (its cap is 20 000 rows,
 * which is also the largest `limit` it accepts) and stops. A link to one
 * older entry does the same when the relay ignores before_id.
 *
 * All of it belongs to the signed-in session: signing out (or a 401)
 * resets it through onForget, and an answer asked for before then is
 * dropped.
 */

const PAGE = 2000
const RELAY_MAX = 20_000

export type Paging = "idle" | "loading" | "error" | "end"

type State = {
  filters: Filters
  /** Rows older than the polled window, newest first. */
  older: AuditEntry[]
  paging: Paging
  /** The last polled window this store saw (see absorb). */
  lastPoll: AuditEntry[]
  /** Entries fetched one at a time for a link to an older entry. */
  single: Map<string, AuditEntry | null>
}

const INITIAL: State = { filters: NO_FILTERS, older: [], paging: "idle", lastPoll: [], single: new Map() }
let state: State = INITIAL
const listeners = new Set<() => void>()
// Moves on with every reset; requests check it before writing back.
let generation = 0
// Everything the relay keeps, fetched once per session for links to older
// entries when the relay cannot page (see useAuditEntry).
let wholeLog: Promise<AuditEntry[]> | null = null

function set(next: Partial<State>) {
  state = { ...state, ...next }
  for (const l of listeners) l()
}

function subscribe(l: () => void) {
  listeners.add(l)
  return () => {
    listeners.delete(l)
  }
}

const read = () => state

export function useActivityFilters(): [Filters, (patch: Partial<Filters>) => void, () => void] {
  const { filters } = useSyncExternalStore(subscribe, read)
  const update = useCallback((patch: Partial<Filters>) => set({ filters: { ...state.filters, ...patch } }), [])
  const clear = useCallback(() => set({ filters: NO_FILTERS }), [])
  return [filters, update, clear]
}

/**
 * A new poll moves the window: its oldest rows fall out of it. When older
 * pages are loaded, those rows join them, so the history has no gap. They
 * are always in the window seen last, however long ago that was.
 */
function absorb(poll: AuditEntry[]) {
  if (poll === state.lastPoll) return
  if (!state.older.length || !poll.length) {
    set({ lastPoll: poll })
    return
  }
  const min = poll[poll.length - 1].id
  const olderMax = state.older[0].id
  const carried = state.lastPoll.filter((e) => e.id < min && e.id > olderMax)
  set({ lastPoll: poll, older: carried.length ? carried.concat(state.older) : state.older })
}

/** Forgets the filters and every loaded entry (on sign-out). */
export function resetActivity() {
  generation++
  wholeLog = null
  set({ ...INITIAL, single: new Map() })
}
onForget(resetActivity)

function forget() {
  if (!state.older.length && !state.lastPoll.length && !state.single.size && state.paging === "idle") return
  generation++
  wholeLog = null
  set({ older: [], paging: "idle", lastPoll: [], single: new Map() })
}

const unauthorized = (err: unknown) => err instanceof ApiError && err.status === 401

/** The whole loaded log, newest first, and the way to load older entries. */
export function useActivityLog() {
  const { audit, auth, handleError } = useAdminData()
  const { older, paging } = useSyncExternalStore(subscribe, read)

  // Before paint, so a poll never shows the history with a hole for a frame.
  useLayoutEffect(() => {
    if (auth !== "signed-in") forget()
    else absorb(audit)
  }, [audit, auth])

  const entries = useMemo(() => {
    if (!older.length || !audit.length) return audit
    const min = audit[audit.length - 1].id
    const rest = older[0].id < min ? older : older.filter((e) => e.id < min)
    return audit.concat(rest)
  }, [audit, older])

  // The polled window holds everything when it is not full.
  const more = older.length ? paging !== "end" : audit.length >= AUDIT_LIMIT

  const loadOlder = useCallback(async () => {
    const oldest = state.older.length ? state.older[state.older.length - 1] : state.lastPoll[state.lastPoll.length - 1]
    if (!oldest || state.paging === "loading" || state.paging === "end") return
    const before = oldest.id
    const asking = generation
    set({ paging: "loading" })
    try {
      const page = (await api.auditBefore(before, PAGE)).audit || []
      if (asking !== generation) return
      if (page.some((e) => e.id >= before)) {
        // This relay ignored before_id: take everything it keeps, once.
        const all = (await api.audit(RELAY_MAX)).audit || []
        if (asking !== generation) return
        set({ older: state.older.concat(all.filter((e) => e.id < before)), paging: "end" })
        return
      }
      set({ older: state.older.concat(page), paging: page.length < PAGE ? "end" : "idle" })
    } catch (err) {
      if (asking !== generation) return
      set({ paging: "error" })
      handleError(err, "Could not load older activity.")
    }
  }, [handleError])

  return { entries, more, paging, loadOlder }
}

/**
 * One entry by id: from the loaded log, or, for a link to an entry older
 * than that, fetched once by itself. A relay without paging ignores
 * before_id and answers with its newest row; then the entry is looked up
 * in everything the relay keeps, fetched once for the session.
 */
export function useAuditEntry(
  id: string,
  entries: AuditEntry[]
): { entry: AuditEntry | undefined; pending: boolean; failed: boolean } {
  const { auditStatus, handleError } = useAdminData()
  const { single } = useSyncExternalStore(subscribe, read)
  const loaded = useMemo(() => entries.find((e) => String(e.id) === id), [entries, id])
  const n = Number(id)
  const fetchable = !loaded && Number.isSafeInteger(n) && n > 0 && auditStatus === "ready"
  const [failed, setFailed] = useState<string | null>(null)

  useEffect(() => {
    if (!fetchable || single.has(id)) return
    let cancelled = false
    const asking = generation
    const settle = (found: AuditEntry | null) => {
      if (cancelled || asking !== generation) return
      set({ single: new Map(state.single).set(id, found) })
    }
    api
      .auditBefore(n + 1, 1)
      .then(async (r) => {
        // Gone or signed out meanwhile: start nothing, least of all the
        // 20 000-row fallback, and leave wholeLog to the session it is for.
        if (cancelled || asking !== generation) return
        const row = r.audit?.[0]
        if (!row || row.id <= n) return settle(row?.id === n ? row : null)
        // A row newer than asked for: this relay ignored before_id.
        if (!wholeLog) {
          const all = api.audit(RELAY_MAX).then((x) => x.audit || [])
          wholeLog = all
          // A failed fetch is not kept, so the next link asks again.
          all.catch(() => {
            if (wholeLog === all) wholeLog = null
          })
        }
        const all = await wholeLog
        settle(all.find((e) => e.id === n) ?? null)
      })
      .catch((err) => {
        if (cancelled || asking !== generation) return
        if (unauthorized(err)) handleError(err)
        else setFailed(id)
      })
    return () => {
      cancelled = true
    }
  }, [fetchable, id, n, single, handleError])

  if (loaded) return { entry: loaded, pending: false, failed: false }
  if (auditStatus === "loading") return { entry: undefined, pending: true, failed: false }
  if (auditStatus === "error" || failed === id) return { entry: undefined, pending: false, failed: true }
  if (!fetchable) return { entry: undefined, pending: false, failed: false }
  if (!single.has(id)) return { entry: undefined, pending: true, failed: false }
  return { entry: single.get(id) ?? undefined, pending: false, failed: false }
}
