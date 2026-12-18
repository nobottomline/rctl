import { useState } from "react"
import { DownloadIcon, KeyRoundIcon, TicketIcon } from "lucide-react"
import { Button } from "@/components/ui/button"
import { DialogFooter } from "@/components/ui/dialog"
import { Field, FieldContent, FieldDescription, FieldLabel, FieldTitle } from "@/components/ui/field"
import { Input } from "@/components/ui/input"
import { Label } from "@/components/ui/label"
import { RadioGroup, RadioGroupItem } from "@/components/ui/radio-group"
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from "@/components/ui/select"
import { Spinner } from "@/components/ui/spinner"
import { useAdminData } from "@/lib/admin-data"
import { api, ApiError } from "@/lib/api"
import { errorText } from "@/lib/errors"
import type { Enrollment } from "@/types"

/*
 * The first step of Add device: a name, how the device gets its token
 * (a personalized package for its jailbreak, or a bare token for a
 * package built by hand), and how long the token stays valid. Package
 * choices follow what this relay has (status.device_packages).
 */

export type Architecture = "iphoneos-arm" | "iphoneos-arm64"
type Method = Architecture | "token"

const TTLS = [
  { value: "1800", label: "30 minutes" },
  { value: "3600", label: "1 hour" },
  { value: "21600", label: "6 hours" },
  { value: "86400", label: "1 day" },
  { value: "604800", label: "7 days" },
  { value: "2592000", label: "30 days" },
  { value: "-1", label: "Never" },
]

export const ARCH_NAME: Record<Architecture, string> = {
  "iphoneos-arm": "Rootful",
  "iphoneos-arm64": "Rootless",
}

const ARCH_ABOUT: Record<Architecture, string> = {
  "iphoneos-arm": "For a rootful jailbreak",
  "iphoneos-arm64": "For a rootless jailbreak, such as Dopamine",
}

export type Created =
  | { kind: "token"; enrollment: Enrollment; name: string; known: string[] }
  | { kind: "package"; filename: string; architecture: Architecture; name: string; known: string[]; since: number; ttl: number }

export function EnrollForm({
  onCreated,
  onShowTokens,
}: {
  onCreated: (created: Created) => void
  onShowTokens: () => void
}) {
  const { status, enrollments, devices, reload, reloadAudit, handleError } = useAdminData()
  const packages =
    status?.device_packages ??
    (status?.device_package_available
      ? [{ architecture: "iphoneos-arm" as const, version: status.device_package_version ?? "" }]
      : [])
  const [name, setName] = useState("")
  const [method, setMethod] = useState<Method>(() => packages[0]?.architecture ?? "token")
  const [ttl, setTtl] = useState("3600")
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState("")

  // A package that disappeared from the relay (a downgrade) falls back to a token.
  const chosen: Method = method === "token" || packages.some((p) => p.architecture === method) ? method : "token"
  const active = enrollments.filter((e) => e.status === "active").length

  async function submit() {
    setBusy(true)
    setError("")
    const label = name.trim()
    const since = Math.floor(Date.now() / 1000)
    // Devices already here; any other that shows up next is the new one.
    const known = devices.map((d) => d.id)
    try {
      if (chosen === "token") {
        const enrollment = await api.createEnrollment({ label: label || undefined, ttl_seconds: Number(ttl) })
        onCreated({ kind: "token", enrollment, name: label, known })
      } else {
        const filename = await api.createDevicePackage({
          device_name: label || "Device",
          architecture: chosen,
          label: label || undefined,
          ttl_seconds: Number(ttl),
        })
        onCreated({ kind: "package", filename, architecture: chosen, name: label, known, since, ttl: Number(ttl) })
      }
      void reload({ silent: true })
      reloadAudit()
    } catch (err) {
      if (err instanceof ApiError && err.status === 401) handleError(err)
      else setError(errorText(err, chosen === "token" ? "Could not create the token." : "Could not build the package."))
    } finally {
      setBusy(false)
    }
  }

  return (
    <form
      onSubmit={(e) => {
        e.preventDefault()
        void submit()
      }}
    >
      <fieldset disabled={busy} className="flex min-w-0 flex-col gap-5">
        <div className="flex flex-col gap-2">
          <Label htmlFor="enroll-name">Device name</Label>
          <Input
            id="enroll-name"
            value={name}
            maxLength={80}
            placeholder="Kitchen iPad"
            autoComplete="off"
            className="h-10"
            onChange={(e) => setName(e.target.value)}
          />
        </div>

        {packages.length > 0 && (
          <div className="flex flex-col gap-2">
            <span id="enroll-method" className="text-sm font-medium">
              Install with
            </span>
            <RadioGroup aria-labelledby="enroll-method" value={chosen} onValueChange={(v) => setMethod(v as Method)}>
              {packages.map((p) => (
                <FieldLabel key={p.architecture} htmlFor={`enroll-${p.architecture}`}>
                  <Field orientation="horizontal">
                    <FieldContent>
                      <FieldTitle>{ARCH_NAME[p.architecture]} package</FieldTitle>
                      <FieldDescription className="text-[12.5px]">
                        {ARCH_ABOUT[p.architecture]}
                        {p.version ? ` · rctl ${p.version}` : ""}
                      </FieldDescription>
                    </FieldContent>
                    <RadioGroupItem value={p.architecture} id={`enroll-${p.architecture}`} />
                  </Field>
                </FieldLabel>
              ))}
              <FieldLabel htmlFor="enroll-token">
                <Field orientation="horizontal">
                  <FieldContent>
                    <FieldTitle>Token only</FieldTitle>
                    <FieldDescription className="text-[12.5px]">For a package you build yourself</FieldDescription>
                  </FieldContent>
                  <RadioGroupItem value="token" id="enroll-token" />
                </Field>
              </FieldLabel>
            </RadioGroup>
          </div>
        )}

        <div className="flex flex-col gap-2">
          <Label id="enroll-ttl">Token expires after</Label>
          <Select value={ttl} onValueChange={(v) => v && setTtl(String(v))} disabled={busy}>
            <SelectTrigger aria-labelledby="enroll-ttl" className="h-10! w-full sm:w-56">
              <SelectValue>{(v: string) => TTLS.find((t) => t.value === v)?.label}</SelectValue>
            </SelectTrigger>
            <SelectContent>
              {TTLS.map((t) => (
                <SelectItem key={t.value} value={t.value}>
                  {t.label}
                </SelectItem>
              ))}
            </SelectContent>
          </Select>
          <span className="text-[12.5px] text-muted-foreground">The device has to check in before then. A token works once.</span>
        </div>
      </fieldset>

      {error && (
        <p role="alert" className="mt-4 text-[13px] text-destructive">
          {error}
        </p>
      )}

      <DialogFooter className="mt-6 sm:items-center sm:justify-between">
        <Button type="button" variant="ghost" onClick={onShowTokens} className="sm:-ml-3">
          <TicketIcon />
          Tokens
          <span className="text-muted-foreground tabular-nums">{active ? `${active} active` : ""}</span>
        </Button>
        <Button type="submit" disabled={busy}>
          {busy ? <Spinner /> : chosen === "token" ? <KeyRoundIcon /> : <DownloadIcon />}
          {chosen === "token" ? "Create token" : "Download package"}
        </Button>
      </DialogFooter>
    </form>
  )
}
