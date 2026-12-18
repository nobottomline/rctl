import { useState, type ReactNode } from "react"
import { CheckIcon, PackageCheckIcon } from "lucide-react"
import { CopyButton } from "@/components/app/copy-button"
import { DeviceGlyph } from "@/components/app/device-silhouette"
import { ResponsiveDialog } from "@/components/app/responsive-dialog"
import { SecretText } from "@/components/app/secret-once"
import { useNow } from "@/components/app/time"
import { Button } from "@/components/ui/button"
import { DialogFooter } from "@/components/ui/dialog"
import { Spinner } from "@/components/ui/spinner"
import { QrCode } from "@/features/guests/qr-code"
import { momentText, NEVER, untilText } from "@/features/guests/when"
import { useAdminData } from "@/lib/admin-data"
import { useDeviceActions } from "@/lib/device-actions"
import { lookOf } from "@/lib/device-look"
import { rfc3339ToSec } from "@/lib/format"
import { navigate } from "@/lib/router"
import { ARCH_NAME, EnrollForm, type Created } from "./enroll-form"
import { TokenList } from "./token-list"

/*
 * Add device, from the bar, N, the overview's first run or search: a
 * dialog over whatever page is open (a drawer on a phone).
 *
 *   form     name, package or token, expiry
 *   package  the personalized .deb downloaded; what to do with it
 *   token    the token, shown once with a QR code; a press outside cannot
 *            close it
 *   tokens   active tokens and history, with revoke
 *
 * Either way the device then checks in and waits; the last two steps
 * watch for it and offer Approve right there.
 */

type Step = { kind: "form" } | { kind: "tokens" } | Created

export function AddDeviceDialog({ open, onClose }: { open: boolean; onClose: () => void }) {
  const { status } = useAdminData()
  const [step, setStep] = useState<Step>({ kind: "form" })
  const [wasOpen, setWasOpen] = useState(open)
  const [opening, setOpening] = useState(0)
  if (open !== wasOpen) {
    setWasOpen(open)
    if (open) {
      setStep({ kind: "form" })
      setOpening((n) => n + 1)
    }
  }

  const packaged = !!status?.device_package_available || !!status?.device_packages?.length
  const head: Record<Step["kind"], { title: string; description: string }> = {
    form: {
      title: "Add device",
      description: packaged
        ? "Download a package that enrolls the device by itself, or create a token for a package you build."
        : "Create a one-time token for a package you build yourself.",
    },
    tokens: { title: "Enrollment tokens", description: "Each token enrolls one device, once. Revoke the ones you no longer need." },
    token: { title: "Enrollment token", description: "Shown only now. Keep it private: it lets one device join this relay." },
    package: { title: "Package downloaded", description: "It carries a one-time token for this relay. Install it on the device." },
  }

  return (
    <ResponsiveDialog
      open={open}
      onOpenChange={(next) => !next && onClose()}
      dismissible={step.kind !== "token"}
      title={head[step.kind].title}
      description={head[step.kind].description}
      className="sm:max-w-xl"
    >
      {step.kind === "form" && (
        <EnrollForm key={opening} onCreated={setStep} onShowTokens={() => setStep({ kind: "tokens" })} />
      )}
      {step.kind === "tokens" && (
        <div>
          <TokenList />
          <DialogFooter className="mt-5">
            <Button variant="secondary" onClick={() => setStep({ kind: "form" })}>
              Back
            </Button>
          </DialogFooter>
        </div>
      )}
      {step.kind === "token" && <TokenView created={step} onDone={onClose} />}
      {step.kind === "package" && (
        <PackageView created={step} onAnother={() => setStep({ kind: "form" })} onDone={onClose} />
      )}
    </ResponsiveDialog>
  )
}

function expiryText(expires: number, now: number) {
  return expires >= NEVER ? "Never expires" : `Expires ${untilText(expires, now)} · ${momentText(expires)}`
}

function TokenView({ created, onDone }: { created: Extract<Created, { kind: "token" }>; onDone: () => void }) {
  const now = useNow()
  const { enrollment, name } = created
  const env = [
    `RELAY_URL=${enrollment.relay_url}`,
    `ENROLL_TOKEN=${enrollment.token}`,
    ...(name ? [`DEVICE_NAME=${name}`] : []),
  ].join("\n")
  const expires = rfc3339ToSec(enrollment.expires_at)
  return (
    <div>
      <div className="flex flex-col gap-4 sm:flex-row sm:items-start">
        <QrCode value={env} label="QR code of the relay.env lines" size={120} className="self-center sm:self-start" />
        <div className="flex min-w-0 flex-1 flex-col gap-2">
          <span className="font-mono text-[11.5px] text-muted-foreground">relay.env</span>
          <SecretText value={env} className="[&_code]:whitespace-pre-wrap" />
          <span className="text-[12.5px] text-muted-foreground tabular-nums">{expiryText(expires, now)}</span>
        </div>
      </div>
      <Steps>
        <li>Add these lines to relay.env in your rctl checkout.</li>
        <li>
          Run <code className="font-mono text-[12px]">make package-relay</code> and install the package from{" "}
          <code className="font-mono text-[12px]">personalized/</code> on the device.
        </li>
        <li>Approve the device when it checks in.</li>
      </Steps>
      <Arrivals known={created.known} onLeave={onDone} />
      <DialogFooter className="mt-5 flex-row max-sm:*:flex-1">
        <CopyButton value={env} label="Copy relay.env lines" variant="outline" size="default" secret>
          Copy
        </CopyButton>
        <Button onClick={onDone}>Done</Button>
      </DialogFooter>
    </div>
  )
}

function PackageView({
  created,
  onAnother,
  onDone,
}: {
  created: Extract<Created, { kind: "package" }>
  onAnother: () => void
  onDone: () => void
}) {
  const now = useNow()
  const expires = created.ttl < 0 ? NEVER : created.since + created.ttl
  return (
    <div>
      <div className="flex items-center gap-3 rounded-xl bg-wash px-4 py-3">
        <PackageCheckIcon aria-hidden className="size-5 shrink-0 text-positive" />
        <div className="min-w-0">
          <p className="truncate font-mono text-[12.5px]">{created.filename}</p>
          <p className="mt-0.5 text-[12.5px] text-muted-foreground tabular-nums">
            {ARCH_NAME[created.architecture]} ·{" "}
            {expires >= NEVER ? "token never expires" : `token expires ${untilText(expires, now)} · ${momentText(expires)}`}
          </p>
        </div>
      </div>
      <Steps>
        <li>Copy it to the device and install it with Sileo, Zebra or dpkg.</li>
        <li>Approve the device when it checks in.</li>
      </Steps>
      <Arrivals known={created.known} onLeave={onDone} />
      <DialogFooter className="mt-5">
        <Button variant="secondary" onClick={onAnother}>
          Add another
        </Button>
        <Button onClick={onDone}>Done</Button>
      </DialogFooter>
    </div>
  )
}

function Steps({ children }: { children: ReactNode }) {
  return (
    <ol className="mt-5 flex list-none flex-col gap-2 text-[13px] leading-relaxed [counter-reset:step] [&>li]:relative [&>li]:pl-7 [&>li]:[counter-increment:step] [&>li]:before:absolute [&>li]:before:left-0 [&>li]:before:top-0.5 [&>li]:before:grid [&>li]:before:size-[18px] [&>li]:before:place-items-center [&>li]:before:rounded-full [&>li]:before:bg-wash [&>li]:before:text-[11px] [&>li]:before:font-medium [&>li]:before:text-muted-foreground [&>li]:before:tabular-nums [&>li]:before:content-[counter(step)]">
      {children}
    </ol>
  )
}

/**
 * Devices that enrolled after this token or package was made: waiting
 * ones with Approve, approved ones with a check. One row is held for it
 * from the start, so the dialog does not grow when the device arrives.
 */
function Arrivals({ known, onLeave }: { known: string[]; onLeave: () => void }) {
  const { devices, status } = useAdminData()
  const { run, busyId } = useDeviceActions()
  const before = new Set(known)
  const arrived = devices.filter((d) => !before.has(d.id) && d.status !== "revoked")
  return (
    <div aria-live="polite" className="mt-4 flex flex-col gap-1 border-t pt-3">
      {arrived.length === 0 ? (
        <p className="flex min-h-11 items-center gap-2.5 text-[13px] text-muted-foreground">
          <Spinner className="size-3.5" />
          Waiting for the device to check in…
        </p>
      ) : (
        arrived.map((d) => (
          <div key={d.id} className="flex min-h-11 items-center gap-3">
            <DeviceGlyph device={d} state={lookOf(d, status).screen} />
            <button
              type="button"
              className="min-w-0 flex-1 truncate text-left text-[13.5px] font-medium outline-none hover:underline focus-visible:ring-3 focus-visible:ring-ring/40"
              onClick={() => {
                onLeave()
                navigate({ page: "devices", id: d.id })
              }}
            >
              {d.name}
            </button>
            {d.status === "pending" ? (
              <Button size="sm" disabled={busyId === d.id} onClick={() => run("approve", d)}>
                {busyId === d.id && <Spinner />}
                Approve
              </Button>
            ) : (
              <span className="inline-flex items-center gap-1 text-[12.5px] text-positive">
                <CheckIcon className="size-3.5" />
                Approved
              </span>
            )}
          </div>
        ))
      )}
    </div>
  )
}
