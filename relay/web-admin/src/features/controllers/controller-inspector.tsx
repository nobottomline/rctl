import { SmartphoneIcon } from "lucide-react"
import { DetailGroup, DetailRow } from "@/components/app/detail"
import {
  InspectorBody,
  InspectorHeader,
  InspectorMissing,
  type InspectorContentProps,
} from "@/components/app/inspector"
import { RowTile } from "@/components/app/item-row"
import { Presence, StatusDot, StatusPill } from "@/components/app/status"
import { useAdminData } from "@/lib/admin-data"
import { fmtAbs, fmtRel } from "@/lib/format"
import { scopeElevated, scopeLabel } from "@/lib/scopes"

/*
 * One controller in the inspector. Interim version: identity, presence and
 * permissions as read-only facts. The Controllers owner replaces it with
 * the live telemetry, the inline permission editor with revision-drift
 * recovery, rename and revoke (see README, ownership).
 */
export default function ControllerInspector({ id }: InspectorContentProps) {
  const { controllers } = useAdminData()
  const c = controllers.find((x) => x.id === id)
  if (!c) return <InspectorMissing title="No longer paired" description="It was deleted from the relay’s history." />
  const t = c.telemetry
  return (
    <>
      <InspectorHeader
        leading={
          <RowTile className="size-11 rounded-xl">
            <SmartphoneIcon />
          </RowTile>
        }
        title={c.name}
        subtitle={
          c.status === "active" ? (
            <Presence online={c.presence === "online"} className="text-[13px]" />
          ) : (
            <StatusDot tone="muted" className="text-[13px]">Revoked</StatusDot>
          )
        }
      />
      <InspectorBody>
        <DetailGroup title="Permissions">
          {c.scopes.map((s) => (
            <DetailRow key={s} label={scopeLabel(s)}>
              {scopeElevated(s) ? <StatusPill tone="warning">Elevated</StatusPill> : "Allowed"}
            </DetailRow>
          ))}
        </DetailGroup>
        <DetailGroup title="Phone" className="mt-6">
          <DetailRow label="Model">{c.client?.model_name}</DetailRow>
          <DetailRow label="System">
            {c.client?.system_version ? `${c.client.system_name ?? "iOS"} ${c.client.system_version}` : undefined}
          </DetailRow>
          <DetailRow label="App">{c.client?.app_version}</DetailRow>
          <DetailRow label="Battery">{t?.battery_level != null ? `${Math.round(t.battery_level)}%` : undefined}</DetailRow>
          <DetailRow label="Network">{t?.network}</DetailRow>
        </DetailGroup>
        <DetailGroup title="Relay" className="mt-6">
          <DetailRow label="Paired">{fmtAbs(c.created_at)}</DetailRow>
          <DetailRow label="Last seen">{c.last_seen_at ? fmtRel(c.last_seen_at) : undefined}</DetailRow>
          <DetailRow label="Open sessions">{String(c.open_sessions ?? 0)}</DetailRow>
          <DetailRow label="Key" mono>{c.key_fingerprint}</DetailRow>
        </DetailGroup>
      </InspectorBody>
    </>
  )
}
