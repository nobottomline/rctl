import { useCallback } from "react"
import { DetailGroup, DetailRow } from "@/components/app/detail"
import { useAdminData } from "@/lib/admin-data"
import { versionOf } from "@/lib/device-look"
import { cn } from "@/lib/utils"
import type { Device, UpdateStatus } from "@/types"
import { canSelfUpdate, targetVersion, UPDATE_STEPS, updateProgress, type UpdateProgress } from "./facts"
import { useUpdateStatus } from "./use-device-extras"

/*
 * A package update: what is ready, and once started, where the job stands.
 * The device updates itself transactionally (download, install, verify,
 * roll back on failure); this follows its /v1/update_status. Shown only
 * when there is something to say: an update ready, or a job to report.
 */
/** The device's update job, followed while the inspector is open (see useUpdateStatus). */
export function useUpdateJob(device: Device, reachable: boolean) {
  const { reload } = useAdminData()
  // A finished job changes the relay's record (version, update ready).
  const onFinished = useCallback(() => void reload({ silent: true }), [reload])
  const job = useUpdateStatus(device.id, reachable && canSelfUpdate(device), onFinished)
  const progress: UpdateProgress | null = job.starting
    ? { kind: "running", step: 0, label: "Starting" }
    : updateProgress(job.status)
  const moving = progress?.kind === "running" || progress?.kind === "rolling-back"
  return { status: job.status, progress, moving }
}

export type UpdateJob = ReturnType<typeof useUpdateJob>

export function UpdateGroup({ device, job }: { device: Device; job: UpdateJob }) {
  const { status } = useAdminData()
  const { progress, moving } = job
  const target = targetVersion(device, status)
  // A job that just finished outranks the relay's record until the reload
  // it triggers lands, so "Ready" never flashes back for a moment.
  const ready = !!device.update_available && progress?.kind !== "done"

  if (!progress && !ready) return null

  const readyRow = (
    <DetailRow label="Ready">
      <span className="font-mono text-[12.5px]">
        {versionOf(device) || "current"} → {target || "newer"}
      </span>
    </DetailRow>
  )
  return (
    <DetailGroup title={moving || ready ? "Update" : "Last update"}>
      {moving && progress ? (
        <Progress progress={progress} status={job.status} offline={!device.online} />
      ) : ready ? (
        <>
          {readyRow}
          {!device.online && (
            <div className="py-2 text-[12.5px] text-muted-foreground">Starts once the device is back online.</div>
          )}
          {progress?.kind === "failed" && <Progress progress={progress} status={job.status} offline={false} />}
        </>
      ) : (
        progress && <Progress progress={progress} status={job.status} offline={false} />
      )}
    </DetailGroup>
  )
}

function Progress({
  progress,
  status,
  offline,
}: {
  progress: UpdateProgress
  status: UpdateStatus | null
  offline: boolean
}) {
  const from = status?.from_version
  const to = status?.to_version
  const versions = from || to ? `${from || "?"} → ${to || "?"}` : ""
  const failed = progress.kind === "failed"
  // How many segments are lit: finished steps, plus the one under way.
  const reached = progress.kind === "running" ? progress.step : progress.kind === "done" ? 3 : -1
  const message =
    offline && progress.kind === "running"
      ? "The device is restarting on the new package."
      : status?.message || (failed && progress.rolledBack ? "The previous version was restored." : "")

  return (
    <div className="py-3" role="status" aria-live="polite">
      <div className="flex items-baseline justify-between gap-3 text-[13px]">
        <span className={cn("font-medium", failed && "text-destructive")}>{progress.label}</span>
        {versions && <span className="truncate font-mono text-[12px] text-muted-foreground">{versions}</span>}
      </div>
      <ol aria-label="Update steps" className="mt-2.5 grid grid-cols-3 gap-1.5">
        {UPDATE_STEPS.map((step, i) => {
          const done = i < reached
          const current = i === reached && progress.kind === "running"
          return (
            <li key={step} className="flex flex-col gap-1.5">
              <span
                aria-hidden
                className={cn(
                  "h-1 overflow-hidden rounded-full bg-foreground/10",
                  failed && "bg-destructive/15",
                  progress.kind === "rolling-back" && "bg-warning/20"
                )}
              >
                <span
                  className={cn(
                    "block h-full origin-left rounded-full bg-positive transition-transform duration-500 ease-out",
                    done ? "scale-x-100" : current ? "animate-pulse scale-x-100 motion-reduce:animate-none" : "scale-x-0"
                  )}
                />
              </span>
              <span
                className={cn(
                  "text-[11.5px]",
                  done || current ? "text-foreground" : "text-muted-foreground"
                )}
                aria-current={current ? "step" : undefined}
              >
                {step}
              </span>
            </li>
          )
        })}
      </ol>
      {message && <p className="mt-2 text-[12.5px] leading-relaxed text-muted-foreground">{message}</p>}
    </div>
  )
}
