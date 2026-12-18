import { useMemo } from "react"
import { DetailGroup, DetailRow } from "@/components/app/detail"
import {
  InspectorBody,
  InspectorHeader,
  InspectorMissing,
  type InspectorContentProps,
} from "@/components/app/inspector"
import { Button } from "@/components/ui/button"
import { actorContext, describeActor } from "@/lib/actors"
import { useAdminData } from "@/lib/admin-data"
import { auditMeta, TONE_TEXT } from "@/lib/audit"
import { fmtAbs } from "@/lib/format"
import { navigate } from "@/lib/router"
import { cn } from "@/lib/utils"

/*
 * One activity entry in the inspector: what happened, who did it (from the
 * snapshot the relay took then), and the raw payload. Interim version; the
 * Activity owner builds it out (see README, ownership).
 */
export default function ActivityInspector({ id }: InspectorContentProps) {
  const { audit, sessions, controllers, devices } = useAdminData()
  const entry = audit.find((e) => String(e.id) === id)
  const actors = useMemo(() => actorContext(sessions, controllers), [sessions, controllers])
  const detail = parseDetail(entry?.detail)
  if (!entry)
    return (
      <InspectorMissing
        title="Not in the loaded history"
        description="Older entries are cleared by the relay’s history retention."
      />
    )
  const m = auditMeta(entry.event)
  const actor = describeActor(entry, actors)
  const deviceId = typeof detail?.device_id === "string" ? detail.device_id : null
  const device = deviceId ? devices.find((d) => d.id === deviceId) : undefined
  return (
    <>
      <InspectorHeader
        leading={
          <span className="grid size-11 shrink-0 place-items-center rounded-xl bg-wash">
            <m.icon className={cn("size-5", TONE_TEXT[m.tone])} />
          </span>
        }
        title={m.label}
        subtitle={<span>{fmtAbs(entry.ts)}</span>}
        actions={
          device && (
            <Button variant="secondary" onClick={() => navigate({ page: "devices", id: device.id })}>
              Inspect device
            </Button>
          )
        }
      />
      <InspectorBody>
        <DetailGroup title="Who">
          <DetailRow label="Actor">
            {actor ? (actor.kind === "controller" ? `${actor.label} (controller)` : actor.label) : undefined}
          </DetailRow>
          <DetailRow label="Address" mono>{entry.ip || undefined}</DetailRow>
          <DetailRow label="Request" mono>
            {entry.method ? `${entry.method} ${entry.path}` : undefined}
          </DetailRow>
          {device && <DetailRow label="Device">{device.name}</DetailRow>}
        </DetailGroup>
        {entry.detail && (
          <section className="mt-6">
            <h3 className="mb-1 text-[12px] font-medium text-muted-foreground">Payload</h3>
            <pre className="overflow-x-auto rounded-xl bg-wash px-3.5 py-3 font-mono text-[12px] leading-relaxed whitespace-pre-wrap break-all">
              {detail ? JSON.stringify(detail, null, 2) : entry.detail}
            </pre>
          </section>
        )}
      </InspectorBody>
    </>
  )
}

function parseDetail(raw?: string): Record<string, unknown> | null {
  if (!raw) return null
  try {
    const value: unknown = JSON.parse(raw)
    return value && typeof value === "object" ? (value as Record<string, unknown>) : null
  } catch {
    return null
  }
}
