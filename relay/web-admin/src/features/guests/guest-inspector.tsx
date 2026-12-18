import { Link2Icon } from "lucide-react"
import { DetailGroup, DetailRow } from "@/components/app/detail"
import {
  InspectorBody,
  InspectorHeader,
  InspectorMissing,
  type InspectorContentProps,
} from "@/components/app/inspector"
import { RowTile } from "@/components/app/item-row"
import { StatusDot } from "@/components/app/status"
import { Button } from "@/components/ui/button"
import { useAdminData } from "@/lib/admin-data"
import { fmtAbs, fmtUntil } from "@/lib/format"
import { GUEST_PERMISSIONS } from "@/lib/guestPermissions.generated"
import { navigate } from "@/lib/router"
import { guestState, isOpenGrant } from "./guest-state"

const LABEL = new Map<string, string>(GUEST_PERMISSIONS.map((p) => [p.id, p.label]))

/*
 * One guest link in the inspector. Interim version: read-only facts. The
 * Guests owner replaces it with the grant editor (see README, ownership).
 */
export default function GuestInspector({ id }: InspectorContentProps) {
  const { grants } = useAdminData()
  const g = grants.find((x) => x.id === id)
  if (!g) return <InspectorMissing title="Guest link removed" description="It was deleted from the relay." />
  const state = guestState(g)
  return (
    <>
      <InspectorHeader
        leading={
          <RowTile className="size-11 rounded-xl">
            <Link2Icon />
          </RowTile>
        }
        title={g.label || `Guest on ${g.device_name}`}
        subtitle={<StatusDot tone={state.tone} className="text-[13px]">{state.label}</StatusDot>}
        actions={
          <Button variant="secondary" onClick={() => navigate({ page: "devices", id: g.device_id })}>
            Inspect device
          </Button>
        }
      />
      <InspectorBody>
        <DetailGroup title="Access">
          <DetailRow label="Device">{g.device_name}</DetailRow>
          <DetailRow label={isOpenGrant(g) ? "Ends" : "Ended"}>
            {isOpenGrant(g) ? fmtUntil(g.expires_at) : fmtAbs(g.expires_at)}
          </DetailRow>
          <DetailRow label="Connections">{String(g.connections)}</DetailRow>
          <DetailRow label="Direct LAN">{g.allow_direct ? "Allowed" : "Relay only"}</DetailRow>
          <DetailRow label="Created">{fmtAbs(g.created_at)}</DetailRow>
        </DetailGroup>
        <DetailGroup title="Permissions" className="mt-6">
          {g.permissions.map((p) => (
            <DetailRow key={p} label={LABEL.get(p) ?? p}>Allowed</DetailRow>
          ))}
        </DetailGroup>
      </InspectorBody>
    </>
  )
}
