import { useMemo, useState } from "react"
import { CopyButton } from "@/components/app/copy-button"
import { ResponsiveDialog } from "@/components/app/responsive-dialog"
import { SecretText } from "@/components/app/secret-once"
import { Segmented } from "@/components/app/segmented"
import { useNow } from "@/components/app/time"
import { Button } from "@/components/ui/button"
import { DialogFooter } from "@/components/ui/dialog"
import { Input } from "@/components/ui/input"
import { Label } from "@/components/ui/label"
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from "@/components/ui/select"
import { Spinner } from "@/components/ui/spinner"
import { Switch } from "@/components/ui/switch"
import { useAdminData } from "@/lib/admin-data"
import { ApiError } from "@/lib/api"
import { errorText } from "@/lib/errors"
import { guestAPI, type GuestInvitation } from "@/lib/guestAccess"
import type { GuestPermission } from "@/lib/guestPermissions.generated"
import { byDevice } from "@/lib/sort"
import type { Device } from "@/types"
import { OPERATIONS_FEATURE, PermissionEditor, unsupportedIn } from "./permission-editor"
import { QrCode } from "./qr-code"
import { momentText, untilText } from "./when"

/*
 * + Create link: who it is for, which device, for how long, and what the
 * guest may do. The link comes back once; it is shown with a QR code for
 * the guest's phone, and a press outside cannot close it.
 */

export const GUEST_FEATURE = "guest.scoped_sessions_v1"

const DURATIONS = [
  { value: "300", label: "5 min" },
  { value: "900", label: "15 min" },
  { value: "3600", label: "1 h" },
  { value: "14400", label: "4 h" },
  { value: "86400", label: "24 h" },
] as const
type Duration = (typeof DURATIONS)[number]["value"]

/** Why a device cannot take a guest now, or null when it can. */
export function guestReadiness(d: Device): string | null {
  if (!d.online) return "Offline"
  if (!d.compatible || !d.features.includes(GUEST_FEATURE)) return "Needs an update"
  return null
}

export function CreateLinkDialog({ open, onClose }: { open: boolean; onClose: () => void }) {
  const [invitation, setInvitation] = useState<{ invite: GuestInvitation; device: string } | null>(null)
  // A fresh form every time it opens.
  const [opening, setOpening] = useState(0)
  const [wasOpen, setWasOpen] = useState(open)
  if (open !== wasOpen) {
    setWasOpen(open)
    if (open) {
      setOpening((n) => n + 1)
      setInvitation(null)
    }
  }

  return (
    <ResponsiveDialog
      open={open}
      onOpenChange={(next) => !next && onClose()}
      dismissible={!invitation}
      title={invitation ? "Guest link ready" : "Create guest link"}
      description={
        invitation
          ? "Shown only now. Send it privately: it opens once, in one browser."
          : "Lets someone use one device from a browser, for a while."
      }
      className={invitation ? "sm:max-w-xl" : "sm:max-w-2xl"}
    >
      {invitation ? (
        <InvitationView invite={invitation.invite} device={invitation.device} onDone={onClose} />
      ) : (
        <CreateForm key={opening} onCancel={onClose} onCreated={(invite, device) => setInvitation({ invite, device })} />
      )}
    </ResponsiveDialog>
  )
}

function CreateForm({
  onCancel,
  onCreated,
}: {
  onCancel: () => void
  onCreated: (invite: GuestInvitation, device: string) => void
}) {
  const { devices, reload, reloadAudit, handleError } = useAdminData()
  // Devices that can take a guest now come first; the rest say why not.
  const candidates = useMemo(
    () =>
      devices
        .filter((d) => d.status === "approved")
        .sort((a, b) => Number(!!guestReadiness(a)) - Number(!!guestReadiness(b)) || byDevice(a, b)),
    [devices]
  )
  const [deviceId, setDeviceId] = useState(() => candidates.find((d) => !guestReadiness(d))?.id ?? "")
  const [label, setLabel] = useState("")
  const [duration, setDuration] = useState<Duration>("3600")
  const [direct, setDirect] = useState(false)
  const [permissions, setPermissions] = useState<GuestPermission[]>(["screen.view"])
  const [saving, setSaving] = useState(false)
  const [error, setError] = useState("")

  const device = candidates.find((d) => d.id === deviceId)
  const ready = device && !guestReadiness(device)
  const operations = !!device?.features.includes(OPERATIONS_FEATURE)
  const unsupported = unsupportedIn(permissions, operations)
  const noneReady = !candidates.some((d) => !guestReadiness(d))

  async function submit() {
    if (!device || !ready || !permissions.length || unsupported.length) return
    setSaving(true)
    setError("")
    try {
      const invite = await guestAPI.create({
        device_id: device.id,
        label: label.trim(),
        permissions,
        ttl_seconds: Number(duration),
        allow_direct: direct,
      })
      onCreated(invite, device.name)
      void reload({ silent: true })
      reloadAudit()
    } catch (err) {
      // A 401 signs out; anything else stays here, beside the form.
      if (err instanceof ApiError && err.status === 401) handleError(err)
      else setError(errorText(err, "Could not create the link."))
    } finally {
      setSaving(false)
    }
  }

  if (noneReady)
    return (
      <div>
        <p className="rounded-xl bg-wash px-4 py-3 text-[13px] leading-relaxed text-muted-foreground">
          No device can take a guest right now. A guest link needs an approved device that is online and runs a
          version of rctl with guest access.
        </p>
        <DialogFooter className="mt-5">
          <Button variant="secondary" onClick={onCancel}>
            Close
          </Button>
        </DialogFooter>
      </div>
    )

  return (
    <form
      onSubmit={(e) => {
        e.preventDefault()
        void submit()
      }}
    >
      <fieldset disabled={saving} className="flex min-w-0 flex-col gap-5">
        <div className="grid gap-4 sm:grid-cols-2">
          <div className="flex min-w-0 flex-col gap-2">
            <Label htmlFor="guest-label">Name</Label>
            <Input
              id="guest-label"
              value={label}
              maxLength={80}
              placeholder="Guest"
              autoComplete="off"
              className="h-10"
              onChange={(e) => setLabel(e.target.value)}
            />
          </div>
          <div className="flex min-w-0 flex-col gap-2">
            <Label id="guest-device-label">Device</Label>
            <Select value={deviceId} onValueChange={(v) => v && setDeviceId(String(v))} disabled={saving}>
              <SelectTrigger aria-labelledby="guest-device-label" className="h-10! w-full">
                <SelectValue>{() => device?.name ?? "Choose a device"}</SelectValue>
              </SelectTrigger>
              <SelectContent>
                {candidates.map((d) => {
                  const why = guestReadiness(d)
                  return (
                    <SelectItem key={d.id} value={d.id} disabled={!!why} description={why ?? undefined}>
                      <span>{d.name}</span>
                    </SelectItem>
                  )
                })}
              </SelectContent>
            </Select>
          </div>
        </div>

        <div className="flex flex-col gap-2">
          <span id="guest-duration" className="text-sm font-medium">
            Access lasts
          </span>
          <Segmented label="Access lasts" value={duration} onChange={setDuration} options={[...DURATIONS]} className="self-start" />
          <span className="text-[12.5px] text-muted-foreground">The link itself must be opened within 15 minutes.</span>
        </div>

        <label className="flex cursor-pointer items-start justify-between gap-4 rounded-xl bg-wash px-4 py-3">
          <span className="min-w-0">
            <span className="block text-sm font-medium">Allow direct connection</span>
            <span className="mt-0.5 block text-[12.5px] leading-relaxed text-muted-foreground">
              {direct
                ? "Faster on the same network, but the guest can see the device’s network address."
                : "Everything goes through the relay’s TURN server; the guest never sees the device’s address."}
            </span>
          </span>
          <Switch checked={direct} onCheckedChange={setDirect} className="mt-0.5" />
        </label>

        <PermissionEditor value={permissions} onChange={setPermissions} operations={operations} disabled={saving} />
      </fieldset>

      <div aria-live="polite">
        {unsupported.length > 0 && (
          <p className="mt-4 text-[12.5px] text-destructive">
            {unsupported.length === 1 ? "One chosen permission needs" : `${unsupported.length} chosen permissions need`} a
            newer rctl on {device?.name}. Remove {unsupported.length === 1 ? "it" : "them"} or choose another device.
          </p>
        )}
        {error && (
          <p role="alert" className="mt-4 text-[13px] text-destructive">
            {error}
          </p>
        )}
      </div>

      <DialogFooter className="mt-5">
        <Button type="button" variant="secondary" disabled={saving} onClick={onCancel}>
          Cancel
        </Button>
        <Button type="submit" disabled={saving || !ready || !permissions.length || unsupported.length > 0}>
          {saving && <Spinner />}
          Create link
        </Button>
      </DialogFooter>
    </form>
  )
}

function InvitationView({ invite, device, onDone }: { invite: GuestInvitation; device: string; onDone: () => void }) {
  const now = useNow()
  return (
    <div>
      <div className="flex flex-col items-center gap-5 sm:flex-row sm:items-start">
        <QrCode value={invite.invitation_url} label="QR code of the guest link" size={148} />
        <div className="flex w-full min-w-0 flex-1 flex-col gap-3">
          <SecretText value={invite.invitation_url} />
          <dl className="grid grid-cols-[auto_minmax(0,1fr)] gap-x-4 gap-y-1.5 text-[13px]">
            <dt className="text-muted-foreground">Device</dt>
            <dd className="truncate text-right">{device}</dd>
            <dt className="text-muted-foreground">Open it</dt>
            <dd className="text-right tabular-nums">
              {untilText(invite.claim_deadline, now)}
              <span className="text-muted-foreground"> · by {momentText(invite.claim_deadline)}</span>
            </dd>
            <dt className="text-muted-foreground">Access ends</dt>
            <dd className="text-right tabular-nums">
              {untilText(invite.expires_at, now)}
              <span className="text-muted-foreground"> · {momentText(invite.expires_at)}</span>
            </dd>
          </dl>
        </div>
      </div>
      <DialogFooter className="mt-5 flex-row max-sm:*:flex-1">
        <CopyButton value={invite.invitation_url} label="Copy link" variant="outline" size="default" secret>
          Copy link
        </CopyButton>
        <Button onClick={onDone}>Done</Button>
      </DialogFooter>
    </div>
  )
}
