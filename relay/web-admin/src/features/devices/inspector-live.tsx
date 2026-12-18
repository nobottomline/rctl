import { useState, type ReactNode } from "react"
import { ChevronRightIcon, RefreshCwIcon } from "lucide-react"
import { CopyButton } from "@/components/app/copy-button"
import { DetailGroup, DetailRow } from "@/components/app/detail"
import { compactAgo, useNow } from "@/components/app/time"
import { Button } from "@/components/ui/button"
import { useDeviceShape } from "@/lib/device-shape"
import { fmtAbs } from "@/lib/format"
import { errorText } from "@/lib/errors"
import { cn } from "@/lib/utils"
import type { Device, DeviceInfo } from "@/types"
import { Pending } from "./pending"
import { useDeviceReport, useDiagnostics } from "./use-device-extras"

/*
 * What the device says about itself right now, and on request, the full
 * diagnostics. Presence comes from the relay's poll; the rest from the
 * device, asked once per opening.
 */

function batteryText(info: DeviceInfo): string | undefined {
  if (!info.battery || info.battery === "?") return undefined
  return info.battery_state ? `${info.battery}, ${info.battery_state}` : info.battery
}

function displayText(info: DeviceInfo): string | undefined {
  const parts: string[] = []
  if (typeof info.brightness === "number") parts.push(`Brightness ${Math.round(info.brightness * 100)}%`)
  const orientation = (info as { orientation?: unknown }).orientation
  if (orientation === "landscape" || orientation === "portrait") parts.push(orientation)
  return parts.length ? parts.join(", ") : undefined
}

export function LiveGroup({
  device,
  reachable,
  live,
  guests,
}: {
  device: Device
  reachable: boolean
  /** Someone is in a session on it now. */
  live: boolean
  guests: number
}) {
  const shape = useDeviceShape(device)
  const report = useDeviceReport(device.id, reachable)
  const info = report.data
  const waiting = report.loading && !info
  const why =
    device.status === "pending"
      ? "Approve the device to read its live details."
      : !device.online
        ? "Live details appear while the device is online."
        : null

  const value = (text: ReactNode, width?: string) => (waiting ? <Pending width={width} /> : text)

  return (
    <>
      <DetailGroup
        title="Now"
        action={
          reachable && (
            <Button
              variant="ghost"
              size="icon-sm"
              aria-label="Ask the device again"
              title="Ask the device again"
              disabled={report.loading}
              onClick={report.retry}
              className="-mr-1.5 text-muted-foreground"
            >
              <RefreshCwIcon className={cn(report.loading && "animate-spin motion-reduce:animate-none")} />
            </Button>
          )
        }
      >
        <DetailRow label="Relay">
          {device.online ? (
            live ? (
              `In a session${guests ? ` · ${guests} guest${guests === 1 ? "" : "s"}` : ""}`
            ) : (
              "Connected"
            )
          ) : (
            <LastSeen ts={device.last_seen_at} />
          )}
        </DetailRow>
        {why ? (
          <>
            {shape.reported && <DetailRow label="Model">{shape.model}</DetailRow>}
            <div className="py-2.5 text-[13px] text-muted-foreground">{why}</div>
          </>
        ) : report.error && !info ? (
          <div className="flex items-center justify-between gap-3 py-2 text-[13px]">
            <span className="min-w-0 text-muted-foreground">The device didn’t answer{errorDetail(report.error)}.</span>
            <Button variant="secondary" size="sm" onClick={report.retry}>
              Try again
            </Button>
          </div>
        ) : (
          <>
            <DetailRow label="Model">{value(info?.model_id && info?.model ? modelText(info) : info?.model, "w-36")}</DetailRow>
            <DetailRow label="iOS">{value(info?.ios ? `${info.ios}${info.build ? ` (${info.build})` : ""}` : undefined, "w-20")}</DetailRow>
            <DetailRow label="Battery">{value(info ? batteryText(info) : undefined, "w-28")}</DetailRow>
            <DetailRow label="Storage">{value(info?.storage, "w-40")}</DetailRow>
            <DetailRow label="Display">{value(info ? displayText(info) : undefined, "w-28")}</DetailRow>
          </>
        )}
      </DetailGroup>
      {reachable && <Diagnostics device={device} info={info} />}
    </>
  )
}

/** Why a request failed, when it says more than "no answer" (a timeout says nothing new). */
function errorDetail(error: unknown): string {
  const text = errorText(error, "")
  if (!text || /offline|did not answer|could not reach/i.test(text)) return ""
  return `: ${text.replace(/\.$/, "").replace(/^./, (c) => c.toLowerCase())}`
}

/** "Offline, seen 4m ago", kept current by the page clock. */
function LastSeen({ ts }: { ts?: number }) {
  const t = compactAgo(ts, useNow())
  const when = !ts ? "" : t === "now" ? ", seen just now" : /^\d+[mhd]$/.test(t) ? `, seen ${t} ago` : `, seen ${t}`
  return (
    <span className="tabular-nums" title={ts ? fmtAbs(ts) : undefined}>
      Offline{when}
    </span>
  )
}

function modelText(info: DeviceInfo): ReactNode {
  return (
    <>
      {info.model} <span className="font-mono text-[12px] text-muted-foreground">{info.model_id}</span>
    </>
  )
}

/**
 * The full picture, on request: hardware, identity, and whatever groups
 * the daemon reports (/v1/diagnostics), asked when first opened and not
 * again on the poll.
 */
function Diagnostics({ device, info }: { device: Device; info: DeviceInfo | null }) {
  const [open, setOpen] = useState(false)
  const diag = useDiagnostics(device.id, open)
  const identity = [
    { label: "UDID", value: info?.udid },
    { label: "Serial", value: info?.serial },
    { label: "IMEI", value: info?.imei },
  ].filter((x): x is { label: string; value: string } => !!x.value)
  const panelId = `diagnostics-${device.id}`

  return (
    <section className="mt-3">
      <button
        type="button"
        aria-expanded={open}
        aria-controls={panelId}
        onClick={() => setOpen(!open)}
        className="-mx-2 flex h-9 w-[calc(100%+1rem)] items-center gap-1.5 rounded-lg px-2 text-left text-[13px] font-medium transition-colors outline-none hover:bg-wash focus-visible:ring-3 focus-visible:ring-ring/40"
      >
        <ChevronRightIcon
          aria-hidden
          className={cn("size-3.5 text-muted-foreground transition-transform duration-200 ease-out", open && "rotate-90")}
        />
        Diagnostics
        <span className="ml-auto text-[12px] font-normal text-muted-foreground">
          {open ? "" : "Hardware, identity, runtime"}
        </span>
      </button>
      {open && (
        <div id={panelId} className="pt-2 pb-1">
          <DetailGroup title="Hardware">
            <DetailRow label="CPU">{info?.cpu}</DetailRow>
            <DetailRow label="Memory">{info?.memory}</DetailRow>
            <DetailRow label="Uptime">{info?.uptime}</DetailRow>
          </DetailGroup>
          {identity.length > 0 && (
            <DetailGroup title="Identity">
              {identity.map((row) => (
                <DetailRow key={row.label} label={row.label}>
                  <span className="inline-flex max-w-full items-center justify-end gap-1">
                    <span className="truncate font-mono text-[12.5px]" title={row.value}>
                      {row.value}
                    </span>
                    <CopyButton value={row.value} label={`Copy ${row.label}`} size="icon-sm" className="-my-1 shrink-0" />
                  </span>
                </DetailRow>
              ))}
            </DetailGroup>
          )}
          {diag.loading && !diag.data ? (
            <DetailGroup title="Runtime">
              {[0, 1, 2].map((i) => (
                <DetailRow key={i} label={<Pending width="w-20" />}>
                  <Pending />
                </DetailRow>
              ))}
            </DetailGroup>
          ) : diag.error && !diag.data ? (
            <div className="mt-6 flex items-center justify-between gap-3 text-[13px]">
              <span className="min-w-0 text-muted-foreground">
                {errorText(diag.error, "The device didn’t send its diagnostics.")}
              </span>
              <Button variant="secondary" size="sm" onClick={diag.retry}>
                Try again
              </Button>
            </div>
          ) : (
            diag.data?.categories?.map((cat) => (
              <DetailGroup key={cat.title} title={cat.title}>
                {cat.fields.map((f) => (
                  <DetailRow key={f.label} label={f.label} wrap>
                    {f.value}
                  </DetailRow>
                ))}
              </DetailGroup>
            ))
          )}
        </div>
      )}
    </section>
  )
}
