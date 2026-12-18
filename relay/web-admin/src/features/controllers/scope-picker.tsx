import { useId, useState } from "react"
import { ShieldAlertIcon } from "lucide-react"
import { Segmented } from "@/components/app/segmented"
import { Checkbox } from "@/components/ui/checkbox"
import {
  applyPreset,
  holdsRelayAdmin,
  presetOf,
  RELAY_ADMIN_SCOPE,
  SCOPE_GROUPS,
  scopeLabel,
  unknownScopes,
  type ScopePreset,
} from "@/lib/scopes"
import { cn } from "@/lib/utils"
import type { ControllerScope } from "@/types"

/*
 * Choosing a controller's permissions: the Everyday / Owner presets, the
 * device scopes in groups, and, apart from them, relay administration. Used
 * by the pairing form and the inspector's permission editor alike.
 *
 * A preset sets the device scopes only. It never adds or removes
 * `relay.admin`: that is ticked on its own, here and nowhere else.
 */
export function ScopePicker({
  value,
  onChange,
  offerRelayAdmin,
  disabled = false,
  className,
}: {
  value: ControllerScope[]
  onChange: (next: ControllerScope[]) => void
  /** Show "Administer relay" (the relay supports it, or it is held). */
  offerRelayAdmin: boolean
  disabled?: boolean
  className?: string
}) {
  const id = useId()
  // "Custom" chosen by hand while the scopes still match a preset.
  const [customPicked, setCustomPicked] = useState(false)
  const matched = presetOf(value)
  const preset: ScopePreset = customPicked ? "custom" : matched
  const unknown = unknownScopes(value)

  function toggle(scope: ControllerScope, on: boolean) {
    setCustomPicked(false)
    onChange(on ? [...value.filter((s) => s !== scope), scope] : value.filter((s) => s !== scope))
  }

  function choose(next: ScopePreset) {
    if (next === "custom") return setCustomPicked(true)
    setCustomPicked(false)
    onChange(applyPreset(value, next))
  }

  const admin = holdsRelayAdmin(value)

  return (
    <fieldset disabled={disabled} className={cn("@container min-w-0", className)}>
      <legend className="sr-only">Permissions</legend>
      <Segmented
        label="Permission preset"
        value={preset}
        onChange={choose}
        className="w-full [&>*]:flex-1"
        options={[
          { value: "everyday", label: "Everyday" },
          { value: "owner", label: "Owner" },
          { value: "custom", label: "Custom" },
        ]}
      />
      <p className="mt-2 min-h-[2lh] text-[12.5px] leading-snug text-muted-foreground">
        {preset === "owner"
          ? "Everything on the device, including terminal, updates and destructive actions."
          : preset === "everyday"
            ? "Screen, input, sound, cameras and files. Nothing that changes the system."
            : "Only what is ticked below."}
      </p>
      <div className="mt-4 flex flex-col gap-3.5">
        {SCOPE_GROUPS.map((group) => (
          <div key={group.title} role="group" aria-labelledby={`${id}-${group.title}`}>
            <div id={`${id}-${group.title}`} className="mb-0.5 text-[12px] font-medium text-muted-foreground">
              {group.title}
            </div>
            <div className="grid grid-cols-1 gap-x-4 @[19rem]:grid-cols-2">
              {group.scopes.map((scope) => (
                <ScopeTile
                  key={scope.id}
                  label={scope.label}
                  checked={value.includes(scope.id)}
                  disabled={disabled}
                  onChange={(on) => toggle(scope.id, on)}
                />
              ))}
            </div>
          </div>
        ))}
        {unknown.length > 0 && (
          <p className="text-[12.5px] text-muted-foreground">
            Also kept: <span className="font-mono">{unknown.map(scopeLabel).join(", ")}</span>
          </p>
        )}
        {offerRelayAdmin && (
          <div role="group" aria-labelledby={`${id}-relay`}>
            <div id={`${id}-relay`} className="mb-1.5 text-[12px] font-medium text-muted-foreground">
              Relay
            </div>
            <label
              className={cn(
                "flex cursor-pointer items-start gap-3 rounded-xl border px-3 py-2.5 transition-colors duration-150",
                "has-data-disabled:cursor-default has-data-disabled:opacity-60",
                admin
                  ? "border-warning/35 bg-warning/8"
                  : "border-foreground/10 hover:border-foreground/18"
              )}
            >
              <Checkbox
                className="mt-0.5"
                checked={admin}
                disabled={disabled}
                onCheckedChange={(on) => toggle(RELAY_ADMIN_SCOPE.id, on)}
                aria-describedby={`${id}-relay-warning`}
              />
              <span className="min-w-0">
                <span className="flex items-center gap-1.5 text-[13.5px] font-medium">
                  {RELAY_ADMIN_SCOPE.label}
                  <ShieldAlertIcon className={cn("size-3.5", admin ? "text-warning" : "text-muted-foreground")} aria-hidden />
                </span>
                <span id={`${id}-relay-warning`} className="mt-0.5 block text-[12.5px] leading-snug text-muted-foreground">
                  {RELAY_ADMIN_SCOPE.warning}
                </span>
              </span>
            </label>
          </div>
        )}
      </div>
    </fieldset>
  )
}

function ScopeTile({
  label,
  checked,
  disabled,
  onChange,
}: {
  label: string
  checked: boolean
  disabled: boolean
  onChange: (on: boolean) => void
}) {
  return (
    <label
      className={cn(
        "-mx-2 flex min-h-9 cursor-pointer items-center gap-2.5 rounded-lg px-2 py-1.5 text-[13.5px] transition-colors duration-150 hover:bg-wash",
        "has-data-disabled:cursor-default has-data-disabled:opacity-60 has-data-disabled:hover:bg-transparent",
        !checked && "text-muted-foreground"
      )}
    >
      <Checkbox checked={checked} disabled={disabled} onCheckedChange={onChange} />
      <span className="min-w-0 leading-snug">{label}</span>
    </label>
  )
}
