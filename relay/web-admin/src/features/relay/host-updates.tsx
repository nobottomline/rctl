import { useCallback, useEffect, useState } from "react"
import { DownloadIcon, ExternalLinkIcon, RefreshCwIcon } from "lucide-react"
import { ConfirmDialog } from "@/components/app/confirm-dialog"
import { Row, Rows } from "@/components/app/settings-rows"
import { StatusDot, type Tone } from "@/components/app/status"
import { Button } from "@/components/ui/button"
import {
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select"
import { Spinner } from "@/components/ui/spinner"
import { Switch } from "@/components/ui/switch"
import { useAdminData } from "@/lib/admin-data"
import { api, ApiError } from "@/lib/api"
import { errorText } from "@/lib/errors"
import { fmtAbs, fmtRel } from "@/lib/format"
import type { HostUpdateStatus } from "@/types"

/*
 * Updates of the relay server itself, through the setup wizard's updater.
 * Device updates are separate and always asked for one device at a time.
 */

const POLL_MS = 5000
const ACTIVE = new Set(["checking", "downloading", "installing", "recovering"])
const PHASE: Record<string, { label: string; tone: Tone }> = {
  idle: { label: "Ready", tone: "positive" },
  checking: { label: "Checking releases", tone: "brand" },
  downloading: { label: "Downloading a verified release", tone: "brand" },
  installing: { label: "Installing and verifying", tone: "brand" },
  recovering: { label: "Recovering the previous deployment", tone: "warning" },
  succeeded: { label: "Update complete", tone: "positive" },
  failed: { label: "Update failed", tone: "negative" },
  interrupted: { label: "An interrupted update was recovered", tone: "warning" },
  recovery_required: { label: "Recovery required", tone: "negative" },
  check_failed: { label: "Release check unavailable", tone: "warning" },
  storage_error: { label: "Update storage error", tone: "negative" },
}

export function phaseOf(phase: string) {
  return PHASE[phase] ?? { label: "Status unavailable", tone: "muted" as Tone }
}

export type HostUpdates = {
  status: HostUpdateStatus | null
  /** Why there is no status: not managed, or the service is away. */
  unavailable: string
  /** Whether the relay is in the middle of an update. */
  active: boolean
  setStatus: (status: HostUpdateStatus) => void
}

/** The updater's state, polled every few seconds while mounted; a 401 stops it and signs out. */
export function useHostUpdates(): HostUpdates {
  const { handleError } = useAdminData()
  const [status, setStatus] = useState<HostUpdateStatus | null>(null)
  const [unavailable, setUnavailable] = useState("")
  useEffect(() => {
    let stopped = false
    let timer: ReturnType<typeof setTimeout>
    async function poll() {
      try {
        const next = await api.hostUpdates()
        if (!stopped) {
          setStatus(next)
          setUnavailable("")
        }
      } catch (err) {
        if (stopped) return
        if (err instanceof ApiError && err.status === 401) {
          stopped = true
          handleError(err)
          return
        }
        setUnavailable(
          err instanceof ApiError && err.code === "host_updates_not_managed"
            ? "Server updates are not managed by the setup wizard."
            : "Waiting for the update service. The relay may be restarting."
        )
      } finally {
        if (!stopped) timer = setTimeout(poll, POLL_MS)
      }
    }
    void poll()
    return () => {
      stopped = true
      clearTimeout(timer)
    }
  }, [handleError])
  return {
    status,
    unavailable,
    active: !!status && ACTIVE.has(status.phase),
    setStatus,
  }
}

const HOURS = Array.from({ length: 24 }, (_, h) => ({
  value: String(h),
  label: `${String(h).padStart(2, "0")}:00 UTC`,
}))

export function UpdatesSection() {
  const { handleError } = useAdminData()
  const { status, unavailable, active, setStatus } = useHostUpdates()
  const [pending, setPending] = useState(false)
  const [error, setError] = useState("")
  const [confirm, setConfirm] = useState<"install" | "automatic" | null>(null)
  const [version, setVersion] = useState("")

  const act = useCallback(
    async (action: "check" | "install" | "policy", body?: unknown) => {
      setPending(true)
      setError("")
      try {
        setStatus(await api.hostUpdateAction(action, body))
        setConfirm(null)
      } catch (err) {
        if (err instanceof ApiError && err.status === 401) handleError(err)
        else setError(errorText(err, "The update request failed."))
      } finally {
        setPending(false)
      }
    },
    [setStatus, handleError]
  )

  const busy = pending || !!unavailable || active
  const phase = status ? phaseOf(status.phase) : null
  const releaseNotes =
    status?.latest && /^\d+\.\d+\.\d+$/.test(status.latest)
      ? `https://github.com/nobottomline/rctl/releases/tag/v${status.latest}`
      : null

  return (
    <div className="flex flex-col gap-6">
      {unavailable && !status && (
        <p role="status" className="rounded-2xl bg-wash px-4 py-3 text-[13px] text-muted-foreground">
          {unavailable}
        </p>
      )}
      {!status && !unavailable && (
        <div className="flex items-center gap-2 text-[13px] text-muted-foreground">
          <Spinner /> Loading update status
        </div>
      )}
      {status && phase && (
        <>
          <Rows>
            <Row
              label="Relay version"
              hint={
                status.latest
                  ? status.available
                    ? `Version ${status.latest} is available.`
                    : "This is the latest verified release."
                  : "No release check yet."
              }
            >
              <div className="flex flex-wrap items-center gap-2">
                <span className="font-figure text-[14px]">{status.installed}</span>
                {status.available && status.latest && (
                  <span className="font-figure text-[13px] text-muted-foreground">→ {status.latest}</span>
                )}
              </div>
            </Row>
            <Row
              label="Status"
              hint={
                status.checked_at
                  ? `Last checked ${fmtRel(status.checked_at)}`
                  : undefined
              }
            >
              <StatusDot tone={phase.tone} pulse={active}>
                <span role="status" className="text-[13px] text-text-2">
                  {phase.label}
                </span>
              </StatusDot>
            </Row>
            {status.job?.completed_at && (
              <Row
                label="Last update"
                hint={`${fmtAbs(status.job.completed_at)}${status.job.error && status.job.error !== status.error ? ` · ${status.job.error}` : ""}`}
              >
                <span className="text-[13px] text-text-2">
                  <span className="font-figure">{status.job.target}</span> · {phaseOf(status.job.phase).label}
                </span>
              </Row>
            )}
            <Row label="Actions" hint="Remote connections briefly disconnect while the relay updates.">
              <div className="flex flex-wrap gap-2">
                {releaseNotes && (
                  <Button
                    variant="ghost"
                    render={<a href={releaseNotes} target="_blank" rel="noreferrer" />}
                    nativeButton={false}
                  >
                    <ExternalLinkIcon />
                    Release notes
                  </Button>
                )}
                <Button variant="outline" disabled={busy} onClick={() => void act("check")}>
                  {pending && !confirm ? <Spinner /> : <RefreshCwIcon />}
                  Check now
                </Button>
                <Button
                  disabled={busy || !status.available}
                  onClick={() => {
                    setVersion(status.latest || "")
                    setConfirm("install")
                  }}
                >
                  <DownloadIcon />
                  Update relay
                </Button>
              </div>
            </Row>
          </Rows>
          {(status.error || error) && (
            <p role="alert" className="-mt-2 rounded-2xl bg-destructive/8 px-4 py-3 text-[13px] break-words text-destructive">
              {error || status.error}
            </p>
          )}
          <Rows>
            <Row
              label="Install updates automatically"
              hint="Verified releases install during the maintenance hour. Device updates still ask first."
            >
              <Switch
                checked={status.policy.automatic}
                disabled={busy}
                aria-label="Install relay updates automatically"
                onCheckedChange={(checked) => {
                  if (checked) setConfirm("automatic")
                  else void act("policy", { ...status.policy, automatic: false })
                }}
              />
            </Row>
            <Row label="Maintenance hour" hint="When automatic updates may run.">
              <Select
                value={String(status.policy.hour_utc)}
                disabled={busy}
                onValueChange={(v) =>
                  void act("policy", { ...status.policy, hour_utc: Number(v) })
                }
              >
                <SelectTrigger aria-label="Maintenance hour" className="w-36">
                  <SelectValue>
                    {(v: string) => HOURS.find((h) => h.value === v)?.label}
                  </SelectValue>
                </SelectTrigger>
                <SelectContent>
                  {HOURS.map((h) => (
                    <SelectItem key={h.value} value={h.value}>
                      <span className="font-figure">{h.label}</span>
                    </SelectItem>
                  ))}
                </SelectContent>
              </Select>
            </Row>
          </Rows>
          {unavailable && (
            <p role="status" className="text-[12.5px] text-muted-foreground">
              {unavailable}
            </p>
          )}
        </>
      )}

      <ConfirmDialog
        open={confirm !== null}
        onOpenChange={(open) => !open && setConfirm(null)}
        pending={pending}
        title={confirm === "automatic" ? "Install relay updates automatically?" : `Update the relay to ${version}?`}
        description={
          confirm === "automatic"
            ? "Verified releases will install during the maintenance hour. Remote connections may be interrupted. Device updates still need their own confirmation."
            : "Remote connections briefly disconnect. The server backs up, verifies the new deployment, and recovers on failure. Connected devices are not updated."
        }
        icon={<DownloadIcon />}
        confirmLabel={confirm === "automatic" ? "Turn on" : "Install update"}
        onConfirm={() =>
          confirm === "automatic" && status
            ? act("policy", { ...status.policy, automatic: true })
            : act("install", { version })
        }
      />
    </div>
  )
}
