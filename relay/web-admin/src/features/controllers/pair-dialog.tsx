import { useCallback, useEffect, useMemo, useRef, useState } from "react"
import { CheckIcon, QrCodeIcon, RotateCwIcon } from "lucide-react"
import { QRCodeSVG } from "qrcode.react"
import { ConfirmDialog } from "@/components/app/confirm-dialog"
import { CopyButton } from "@/components/app/copy-button"
import { DetailGroup, DetailRow } from "@/components/app/detail"
import { ResponsiveDialog } from "@/components/app/responsive-dialog"
import { SecretText } from "@/components/app/secret-once"
import { Segmented } from "@/components/app/segmented"
import { Button } from "@/components/ui/button"
import { DialogFooter } from "@/components/ui/dialog"
import { Input } from "@/components/ui/input"
import { Label } from "@/components/ui/label"
import { Spinner } from "@/components/ui/spinner"
import { ControllerIcon, modelName } from "@/features/controllers/look"
import { ScopePicker } from "@/features/controllers/scope-picker"
import { useAdminData } from "@/lib/admin-data"
import { api, ApiError } from "@/lib/api"
import { shortId } from "@/lib/format"
import { navigate } from "@/lib/router"
import { EVERYDAY_SCOPES, holdsRelayAdmin, RELAY_ADMIN_SCOPE, relayAdminOffered } from "@/lib/scopes"
import type { AuditEntry, Controller, ControllerPairing, ControllerScope } from "@/types"

/*
 * Pairing a controller app: a name and its permissions, then a one-time QR
 * code the app scans. The code's secret exists only in this dialog: it is
 * drawn locally, never sent anywhere, and a code that was not used is
 * revoked when the dialog goes away (closed, or the page left).
 * While the code shows, a press outside does not close the dialog; Done,
 * Close and Escape do, and revoke it.
 *
 * While the code waits, the list reloads every few seconds, so the dialog
 * can say the moment a phone has paired.
 */

const TTL_OPTIONS = ["120", "300", "600"] as const
type Ttl = (typeof TTL_OPTIONS)[number]
const WATCH_MS = 3_000

type Issued = { pairing: ControllerPairing; name: string; known: Set<string> }

/**
 * The controller this code paired, if any. The relay's own record of the
 * code's use names it exactly (`controller_paired` with the pairing id);
 * until the audit poll brings that, an active controller that was not in
 * the list when the code was issued may be it, but only when nothing else
 * could be: the one new controller, or the one new controller with the
 * chosen name (the phone sends its own name, so it may differ). Someone
 * pairing another phone at the same time makes that ambiguous; then the
 * dialog keeps waiting for the audit. Controllers the audit gives to
 * another code are never this one.
 * No clock is compared: the browser's and the relay's may disagree.
 */
function pairedBy(issued: Issued, controllers: Controller[], audit: AuditEntry[]): Controller | undefined {
  const others = new Set<unknown>()
  for (const e of audit) {
    if (e.event !== "controller_paired" || !e.detail) continue
    try {
      const d = JSON.parse(e.detail) as { pairing_id?: unknown; controller_id?: unknown }
      if (d.pairing_id !== issued.pairing.pairing_id) {
        others.add(d.controller_id)
        continue
      }
      const c = controllers.find((x) => x.id === d.controller_id)
      if (c) return c
    } catch {
      /* not this one */
    }
  }
  const fresh = controllers.filter((c) => c.status === "active" && !issued.known.has(c.id) && !others.has(c.id))
  const named = fresh.filter((c) => c.name === issued.name)
  if (named.length === 1) return named[0]
  return fresh.length === 1 ? fresh[0] : undefined
}

const nowSec = () => Math.floor(Date.now() / 1000)

export function PairDialog({ open, onClose }: { open: boolean; onClose: () => void }) {
  const { controllers, audit, status, reload, reloadAudit, handleError } = useAdminData()
  const [name, setName] = useState("")
  const [scopes, setScopes] = useState<ControllerScope[]>(EVERYDAY_SCOPES)
  const [ttl, setTtl] = useState<Ttl>("300")
  const [issued, setIssued] = useState<Issued | null>(null)
  const [creating, setCreating] = useState(false)
  const [closing, setClosing] = useState(false)
  const [confirmAdmin, setConfirmAdmin] = useState(false)
  const [showText, setShowText] = useState(false)
  const [now, setNow] = useState(0)
  // A code revoked as the page was hidden, in case the page comes back
  // from the back/forward cache: it shows as expired, with New code.
  const [hidden, setHidden] = useState<string | null>(null)

  // Each opening starts afresh. The dialog itself stays mounted, so on
  // close focus goes back to what opened it; what it showed stays while
  // it fades out.
  const [wasOpen, setWasOpen] = useState(open)
  const [opening, setOpening] = useState(0)
  if (open !== wasOpen) {
    setWasOpen(open)
    if (open) {
      setOpening(opening + 1)
      setName("")
      setScopes(EVERYDAY_SCOPES)
      setTtl("300")
      setIssued(null)
      setClosing(false)
      setConfirmAdmin(false)
      setShowText(false)
      setNow(0)
      setHidden(null)
    }
  }

  const payload = useMemo(() => (issued ? JSON.stringify(issued.pairing) : ""), [issued])
  const claimed = useMemo(
    () => (issued ? pairedBy(issued, controllers, audit) : undefined),
    [issued, controllers, audit]
  )
  const remaining = issued ? Math.max(0, issued.pairing.expires_at - Math.floor(now / 1000)) : 0
  const expired =
    !!issued && !claimed && ((now > 0 && remaining === 0) || hidden === issued.pairing.pairing_id)
  const waiting = open && !!issued && !claimed && !expired

  // The countdown, once a second while the code waits.
  useEffect(() => {
    if (!waiting) return
    const timer = window.setInterval(() => setNow(Date.now()), 1000)
    return () => window.clearInterval(timer)
  }, [waiting])

  // Watch for the phone to pair: the list for a new controller, the audit
  // for the relay's record of which code it used.
  useEffect(() => {
    if (!waiting) return
    const timer = window.setInterval(() => {
      void reload({ silent: true })
      reloadAudit()
    }, WATCH_MS)
    return () => window.clearInterval(timer)
  }, [waiting, reload, reloadAudit])

  /*
   * A code that can still be used is revoked however the dialog goes away:
   * closed, unmounted with its page (Back, another tab, a sign-out), or the
   * browser tab closed or navigated away. A code whose creation was still
   * in flight when the dialog unmounted is revoked as soon as it arrives.
   * The dialog is modal, so a sign-out while it shows means the session
   * ended elsewhere (a 401); the relay then refuses the revoke and the code
   * simply expires.
   */
  const settled = useRef(new Set<string>())
  const unused = useRef<ControllerPairing | null>(null)
  const mounted = useRef(false)
  useEffect(() => {
    unused.current = issued && !claimed ? issued.pairing : null
  })
  const revokeUnused = useCallback(async () => {
    const p = unused.current
    if (!p || settled.current.has(p.pairing_id) || p.expires_at <= nowSec()) return
    settled.current.add(p.pairing_id)
    try {
      await api.revokeControllerPairing(p.pairing_id)
    } catch {
      /* used or expired meanwhile: nothing left to revoke */
    }
  }, [])
  useEffect(() => {
    mounted.current = true
    return () => {
      mounted.current = false
      void revokeUnused()
    }
  }, [revokeUnused])
  useEffect(() => {
    // The page is going away: a keepalive request outlives it, where an
    // ordinary fetch or an unmount effect would not run or would be cut off.
    // Same-origin, with the session cookie, as the relay's admin routes need.
    const onHide = () => {
      const p = unused.current
      if (!p || settled.current.has(p.pairing_id) || p.expires_at <= nowSec()) return
      settled.current.add(p.pairing_id)
      setHidden(p.pairing_id)
      void fetch(api.controllerPairingRevokeUrl(p.pairing_id), {
        method: "POST",
        keepalive: true,
        credentials: "same-origin",
      }).catch(() => {
        /* used or expired meanwhile, or the browser dropped it: it expires */
      })
    }
    window.addEventListener("pagehide", onHide)
    return () => window.removeEventListener("pagehide", onHide)
  }, [])

  async function create() {
    setConfirmAdmin(false)
    setCreating(true)
    try {
      const known = new Set(controllers.map((c) => c.id))
      const chosen = name.trim() || "My phone"
      const res = await api.createControllerPairing({
        name: chosen,
        scopes,
        ttl_seconds: Number(ttl),
      })
      // The dialog went away (Back) while the code was being made: nobody
      // can scan it, so it must not stay usable.
      if (!mounted.current) {
        settled.current.add(res.pairing.pairing_id)
        void api.revokeControllerPairing(res.pairing.pairing_id).catch(() => {})
        return
      }
      setNow(Date.now())
      setShowText(false)
      setIssued({ pairing: res.pairing, name: chosen, known })
      reloadAudit()
    } catch (err) {
      handleError(err)
    } finally {
      setCreating(false)
    }
  }

  function requestCreate() {
    if (!scopes.length) return
    if (holdsRelayAdmin(scopes)) setConfirmAdmin(true)
    else void create()
  }

  async function close() {
    if (closing || creating) return
    if (!issued || claimed || expired) {
      onClose()
      if (issued) {
        void reload({ silent: true })
        reloadAudit()
      }
      return
    }
    setClosing(true)
    try {
      await api.revokeControllerPairing(issued.pairing.pairing_id)
    } catch (err) {
      // Already used or expired: there is nothing left to revoke.
      if (!(err instanceof ApiError && err.status === 404)) {
        handleError(err, "Could not close the pairing code.")
        setClosing(false)
        return
      }
    }
    settled.current.add(issued.pairing.pairing_id)
    setClosing(false)
    onClose()
    void reload({ silent: true })
    reloadAudit()
  }

  const step = !issued ? "form" : claimed ? "paired" : "code"
  const title = step === "form" ? "Pair a controller" : step === "paired" ? "Paired" : "Scan to pair"
  const description =
    step === "form"
      ? "Pair the rctl app on a phone or iPad to control devices from it."
      : step === "paired"
        ? undefined
        : "Open rctl on the phone, tap Pair with relay and scan this code. It works once."

  return (
    <>
      <ResponsiveDialog
        open={open}
        onOpenChange={(next) => !next && void close()}
        title={title}
        description={description}
        dismissible={step === "form"}
      >
        {step === "form" && (
          <form
            key={opening}
            className="flex flex-col gap-5"
            onSubmit={(e) => {
              e.preventDefault()
              requestCreate()
            }}
          >
            <div className="flex flex-col gap-1.5">
              <Label htmlFor="pair-name">Name</Label>
              <Input
                id="pair-name"
                value={name}
                placeholder="My phone"
                maxLength={80}
                autoComplete="off"
                autoFocus
                onChange={(e) => setName(e.target.value)}
              />
            </div>
            <div className="flex flex-col gap-1.5">
              <span className="text-sm font-medium">Permissions</span>
              <ScopePicker value={scopes} onChange={setScopes} offerRelayAdmin={relayAdminOffered(status)} />
              {!scopes.length && (
                <p role="alert" className="text-[12.5px] text-destructive">
                  Choose at least one permission.
                </p>
              )}
            </div>
            <div className="flex flex-col gap-1.5">
              <span id="pair-ttl" className="text-sm font-medium">
                Code works for
              </span>
              <Segmented
                label="Code works for"
                value={ttl}
                onChange={setTtl}
                className="w-full [&>*]:flex-1"
                options={TTL_OPTIONS.map((v) => ({ value: v, label: `${Number(v) / 60} min` }))}
              />
            </div>
            <DialogFooter>
              <Button type="button" variant="secondary" disabled={creating} onClick={onClose}>
                Cancel
              </Button>
              <Button type="submit" disabled={creating || !scopes.length}>
                {creating ? <Spinner /> : <QrCodeIcon />}
                Create code
              </Button>
            </DialogFooter>
          </form>
        )}

        {step === "code" && issued && (
          <div className="flex flex-col gap-4">
            <div className="relative mx-auto">
              <div
                className={
                  "rounded-2xl bg-white p-3.5 shadow-[0_0_0_1px_rgb(0_0_0/0.06)] transition-opacity duration-300 " +
                  (expired ? "opacity-15" : "")
                }
              >
                <QRCodeSVG
                  value={payload}
                  size={208}
                  level="M"
                  marginSize={0}
                  title="Pairing code"
                  className="block size-[min(208px,60vw)]"
                />
              </div>
              {expired && (
                <div className="absolute inset-0 grid place-items-center">
                  <div className="flex flex-col items-center gap-2 text-center">
                    <span className="text-[14px] font-medium">This code expired</span>
                    <Button size="sm" disabled={creating} onClick={() => void create()}>
                      {creating ? <Spinner /> : <RotateCwIcon />}
                      New code
                    </Button>
                  </div>
                </div>
              )}
            </div>
            <p className="text-center text-[13px] text-muted-foreground" aria-live="off">
              {expired ? (
                "Nothing was paired."
              ) : (
                <>
                  Expires in <span className="font-figure tabular-nums">{fmtCountdown(remaining)}</span>
                </>
              )}
            </p>
            <DetailGroup title="Pairs with" className="mt-0">
              <DetailRow label="Relay" mono>
                {issued.pairing.origin}
              </DetailRow>
              <DetailRow label="Relay ID" mono>
                {shortId(issued.pairing.relay_id, 10, 5)}
              </DetailRow>
              <DetailRow label="Permissions">
                {scopes.length}
                {holdsRelayAdmin(scopes) && `, including ${RELAY_ADMIN_SCOPE.label.toLowerCase()}`}
              </DetailRow>
            </DetailGroup>
            {showText ? (
              <SecretText value={payload} />
            ) : (
              <button
                type="button"
                className="self-start rounded-md text-[13px] text-muted-foreground underline-offset-4 outline-none hover:text-foreground hover:underline focus-visible:ring-3 focus-visible:ring-ring/40 disabled:opacity-50"
                disabled={expired}
                onClick={() => setShowText(true)}
              >
                Can’t scan? Show the code as text
              </button>
            )}
            <DialogFooter className="flex-row max-sm:*:flex-1">
              <CopyButton value={payload} label="Copy pairing code" variant="outline" size="default" secret disabled={expired}>
                Copy code
              </CopyButton>
              <Button disabled={closing} onClick={() => void close()}>
                {closing && <Spinner />}
                Done
              </Button>
            </DialogFooter>
          </div>
        )}

        {step === "paired" && claimed && (
          <div className="flex flex-col gap-5">
            <div className="flex items-center gap-3.5 rounded-2xl bg-wash px-4 py-3.5">
              <span className="relative grid size-11 shrink-0 place-items-center rounded-xl bg-card text-muted-foreground [&>svg]:size-5">
                <ControllerIcon controller={claimed} />
                <span className="absolute -right-1 -bottom-1 grid size-5 place-items-center rounded-full bg-positive text-white ring-2 ring-wash">
                  <CheckIcon className="size-3" strokeWidth={3} />
                </span>
              </span>
              <div className="min-w-0">
                <div className="truncate text-[15px] font-medium">{claimed.name}</div>
                <div className="truncate text-[13px] text-muted-foreground">
                  {modelName(claimed)} can now connect.
                </div>
              </div>
            </div>
            <DialogFooter className="flex-row max-sm:*:flex-1">
              <Button
                variant="outline"
                onClick={() => {
                  onClose()
                  navigate({ page: "controllers", id: claimed.id })
                }}
              >
                Show controller
              </Button>
              <Button onClick={() => void close()}>Done</Button>
            </DialogFooter>
          </div>
        )}
      </ResponsiveDialog>

      <ConfirmDialog
        open={confirmAdmin}
        onOpenChange={setConfirmAdmin}
        pending={creating}
        title="Let this phone administer the relay?"
        description={RELAY_ADMIN_SCOPE.warning}
        confirmLabel="Create code"
        icon={<QrCodeIcon />}
        onConfirm={create}
      />
    </>
  )
}

/** "4:05" */
function fmtCountdown(sec: number): string {
  const m = Math.floor(sec / 60)
  const s = sec % 60
  return `${m}:${String(s).padStart(2, "0")}`
}
