import { useCallback, useDeferredValue, useMemo } from "react"
import { ActivityIcon, SearchXIcon } from "lucide-react"
import { ListEmpty, ListSkeleton } from "@/components/app/list"
import { PageHeader } from "@/components/app/page"
import { useNow } from "@/components/app/time"
import { Button } from "@/components/ui/button"
import { Spinner } from "@/components/ui/spinner"
import { ActivityList } from "@/features/activity/activity-list"
import { ActivityToolbar } from "@/features/activity/activity-toolbar"
import { useActivityFilters, useActivityLog } from "@/features/activity/history"
import { filtersOn, matches, toItem, WHEN_OPTIONS, type Who } from "@/features/activity/model"
import { useListStepping } from "@/hooks/use-list-stepping"
import { actorContext } from "@/lib/actors"
import { useAdminData } from "@/lib/admin-data"
import { navigate, useRoute } from "@/lib/router"

/*
 * The relay's audit log, newest first: who did what, from the snapshot
 * the relay took at the time. Rows carry no actions; one opens in the
 * inspector, and the actor on a row filters the log to that actor.
 */

export function ActivityPage() {
  const { sessions, controllers, devices, grants, auditStatus, reloadAudit } = useAdminData()
  const { id } = useRoute()
  const { entries, more, paging, loadOlder } = useActivityLog()
  const [filters, setFilters, clearFilters] = useActivityFilters()
  const nowMs = useNow()

  const ctx = useMemo(() => actorContext(sessions, controllers, devices, grants), [sessions, controllers, devices, grants])
  const items = useMemo(() => entries.map((e) => toItem(e, ctx)), [entries, ctx])

  // Typing stays immediate; the filtering of a long log follows.
  const deferred = useDeferredValue(filters)
  const shown = useMemo(() => {
    if (!filtersOn(deferred)) return items
    const q = deferred.query.trim().toLowerCase()
    const span = WHEN_OPTIONS.find((o) => o.value === deferred.when)?.seconds ?? 0
    const cutoff = span ? nowMs / 1000 - span : 0
    return items.filter((item) => matches(item, deferred, cutoff, q))
  }, [items, deferred, nowMs])

  const ids = useMemo(() => shown.map((i) => i.id), [shown])
  useListStepping({
    ids,
    selectedId: id,
    onSelect: (next) => navigate({ page: "activity", id: next }, { replace: true }),
  })
  const onWho = useCallback((who: Who) => setFilters({ who }), [setFilters])

  const filtered = filtersOn(filters)
  const total = entries.length
  const waiting = auditStatus === "loading" && total === 0

  return (
    <div className="flex flex-col">
      <PageHeader title="Activity" subtitle="Who did what on the relay, newest first." />
      <ActivityToolbar items={items} filters={filters} onChange={setFilters} />
      <div className="flex h-9 items-center justify-between gap-3 text-[12.5px] text-muted-foreground" aria-live="polite">
        <span className="min-w-0 truncate tabular-nums">
          {waiting || total === 0
            ? "\u00a0"
            : auditStatus === "error" && total > 0
              ? "Could not refresh. Showing what loaded before."
              : filtered
                ? `${shown.length.toLocaleString()} of ${total.toLocaleString()} ${total === 1 ? "entry" : "entries"}`
                : `${total.toLocaleString()} ${total === 1 ? "entry" : "entries"}`}
        </span>
        {auditStatus === "error" && total > 0 ? (
          <Button variant="link" size="sm" className="h-7 px-0" onClick={reloadAudit}>
            Retry
          </Button>
        ) : (
          filtered && (
            <Button variant="link" size="sm" className="h-7 px-0" onClick={clearFilters}>
              Clear filters
            </Button>
          )
        )}
      </div>
      {waiting ? (
        <ListSkeleton rows={8} />
      ) : auditStatus === "error" && total === 0 ? (
        <ListEmpty
          icon={<ActivityIcon />}
          title="Activity did not load"
          description="The relay did not answer with its history."
          action={
            <Button variant="secondary" onClick={reloadAudit}>
              Try again
            </Button>
          }
        />
      ) : total === 0 ? (
        <ListEmpty icon={<ActivityIcon />} title="Nothing has happened yet" description="Sign-ins, devices and changes will show here." />
      ) : shown.length === 0 ? (
        <ListEmpty
          icon={<SearchXIcon />}
          title="Nothing matches"
          description={more ? "Older entries are not loaded yet." : undefined}
          action={
            <div className="flex flex-wrap justify-center gap-2">
              <Button variant="secondary" onClick={clearFilters}>
                Clear filters
              </Button>
              {more && (
                <Button variant="ghost" onClick={() => void loadOlder()} disabled={paging === "loading"}>
                  {paging === "loading" && <Spinner />}
                  Load older
                </Button>
              )}
            </div>
          }
        />
      ) : (
        <ActivityList items={shown} selectedId={id} who={filters.who} onWho={onWho} />
      )}
      {shown.length > 0 && (
        <div className="flex min-h-16 items-center justify-center">
          {more ? (
            <Button variant="secondary" onClick={() => void loadOlder()} disabled={paging === "loading"}>
              {paging === "loading" && <Spinner />}
              {paging === "error" ? "Try loading older again" : "Load older"}
            </Button>
          ) : (
            <p className="text-[12.5px] text-muted-foreground">
              Start of the relay’s history
            </p>
          )}
        </div>
      )}
    </div>
  )
}
