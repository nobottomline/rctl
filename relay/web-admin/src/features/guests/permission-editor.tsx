import { useId, useMemo, useState } from "react"
import { ChevronRightIcon, TriangleAlertIcon } from "lucide-react"
import { FilterChips, SearchField } from "@/components/app/list"
import { Button } from "@/components/ui/button"
import { Checkbox } from "@/components/ui/checkbox"
import { GUEST_PERMISSIONS, type GuestPermission } from "@/lib/guestPermissions.generated"
import { cn } from "@/lib/utils"

/*
 * What a guest may do, chosen from the generated permission vocabulary
 * (protocol/guest-permissions.json): grouped as the protocol groups them,
 * searchable, with two presets. It only edits a list; the relay and the
 * device decide what a guest can actually do.
 *
 * A device without `guest.operations_v1` takes only the basic set (seeing
 * the screen, touch, keyboard, hardware buttons), and it must include
 * seeing the screen. Other rights show as needing an update; ones already
 * granted stay removable.
 */

/** What a device without guest operations accepts (relay: guestRequiresOperations). */
export const BASIC_PERMISSIONS: readonly GuestPermission[] = [
  "screen.view",
  "input.touch",
  "input.keyboard",
  "input.button.home",
  "input.button.lock",
  "input.button.volume",
  "input.button.system_ui",
]
const BASIC = new Set<string>(BASIC_PERMISSIONS)

export const OPERATIONS_FEATURE = "guest.operations_v1"

const GROUPS = [...new Set(GUEST_PERMISSIONS.map((p) => p.group))].map((group) => ({
  group,
  items: GUEST_PERMISSIONS.filter((p) => p.group === group),
}))
const LABEL = new Map<string, string>(GUEST_PERMISSIONS.map((p) => [p.id, p.label]))
const GROUP_OF = new Map<string, string>(GUEST_PERMISSIONS.map((p) => [p.id, p.group]))

export const permissionLabel = (id: string) => LABEL.get(id) ?? id

const PRESETS: { label: string; value: readonly GuestPermission[] }[] = [
  { label: "View only", value: ["screen.view"] },
  { label: "View and control", value: BASIC_PERMISSIONS },
]

const INPUT_RIGHTS = new Set<string>(["input.touch", "input.keyboard", "input.text", "input.pointer", "automation.macros"])

export function sameSet(a: readonly string[], b: readonly string[]) {
  if (a.length !== b.length) return false
  const s = new Set(a)
  return b.every((x) => s.has(x))
}

/** Rights in `value` that this device cannot take. */
export function unsupportedIn(value: readonly GuestPermission[], operations: boolean): GuestPermission[] {
  if (operations) return []
  return value.filter((p) => !BASIC.has(p))
}

/** In the vocabulary's order, so a saved list never depends on click order. */
function ordered(set: Set<string>): GuestPermission[] {
  return GUEST_PERMISSIONS.filter((p) => set.has(p.id)).map((p) => p.id)
}

type View = "all" | "selected"

export function PermissionEditor({
  value,
  onChange,
  operations,
  disabled = false,
  label = "Permissions",
}: {
  value: readonly GuestPermission[]
  onChange: (next: GuestPermission[]) => void
  /** The device supports guest operations (more than the basic set). */
  operations: boolean
  disabled?: boolean
  label?: string
}) {
  const id = useId()
  const selected = useMemo(() => new Set<string>(value), [value])
  const [query, setQuery] = useState("")
  const [view, setView] = useState<View>("all")
  // Groups holding a granted right start open; the rest start closed.
  const [open, setOpen] = useState<Set<string>>(
    () => new Set(GROUPS.filter((g) => g.items.some((p) => selected.has(p.id))).map((g) => g.group))
  )

  const supported = (p: string) => operations || BASIC.has(p)
  // A basic-only device must keep seeing the screen (the relay refuses otherwise).
  const locked = (p: string) => !operations && p === "screen.view" && selected.has(p)

  const set = (p: string, on: boolean) => {
    const next = new Set(selected)
    if (on) next.add(p)
    else next.delete(p)
    onChange(ordered(next))
  }
  const setGroup = (items: readonly { id: string }[], on: boolean) => {
    const next = new Set(selected)
    for (const p of items) {
      if (on && supported(p.id)) next.add(p.id)
      if (!on && !locked(p.id)) next.delete(p.id)
    }
    onChange(ordered(next))
  }

  const q = query.trim().toLowerCase()
  const flat =
    view === "selected"
      ? GUEST_PERMISSIONS.filter((p) => selected.has(p.id))
      : q
        ? GUEST_PERMISSIONS.filter((p) => `${p.label} ${p.group} ${p.id}`.toLowerCase().includes(q))
        : null

  const item = (p: (typeof GUEST_PERMISSIONS)[number], showGroup: boolean) => {
    const can = supported(p.id)
    const checked = selected.has(p.id)
    const lock = locked(p.id)
    const note = !can ? "Needs a device update" : lock ? "Needed on this device" : showGroup ? p.group : null
    return (
      <li key={p.id}>
        <label
          className={cn(
            "flex min-h-10 cursor-pointer items-start gap-3 rounded-lg py-2 pr-2 pl-2 transition-colors hover:bg-wash",
            (disabled || (!can && !checked) || lock) && "cursor-default hover:bg-transparent"
          )}
        >
          <Checkbox
            className="mt-0.5"
            checked={checked}
            disabled={disabled || lock || (!can && !checked)}
            onCheckedChange={(on) => set(p.id, on)}
          />
          <span className="min-w-0 text-[13.5px] leading-snug">
            <span className={cn(!can && !checked && "text-muted-foreground")}>{p.label}</span>
            {note && <span className="block text-[12px] text-muted-foreground">{note}</span>}
          </span>
        </label>
      </li>
    )
  }

  return (
    <section aria-labelledby={`${id}-title`} className="flex min-w-0 flex-col gap-3">
      <div className="flex flex-wrap items-center justify-between gap-x-3 gap-y-2">
        <h3 id={`${id}-title`} className="text-[13px] font-medium">
          {label}{" "}
          <span className="font-normal text-muted-foreground tabular-nums" aria-live="polite">
            {value.length} of {GUEST_PERMISSIONS.length}
          </span>
        </h3>
        <div className="flex gap-1.5">
          {PRESETS.map((preset) => {
            const on = sameSet(value, preset.value)
            return (
              <Button
                key={preset.label}
                type="button"
                size="sm"
                variant={on ? "default" : "outline"}
                aria-pressed={on}
                disabled={disabled}
                onClick={() => onChange([...preset.value])}
              >
                {preset.label}
              </Button>
            )
          })}
        </div>
      </div>
      <div className="flex flex-col gap-2 sm:flex-row sm:items-center">
        <SearchField
          value={query}
          onChange={(v) => {
            setQuery(v)
            if (v) setView("all")
          }}
          placeholder="Search permissions"
          className="sm:max-w-none sm:flex-1"
        />
        <FilterChips
          label="Show permissions"
          value={view}
          onChange={setView}
          className="sm:ml-0"
          options={[
            { value: "all", label: "All" },
            { value: "selected", label: "Selected", count: value.length },
          ]}
        />
      </div>

      <div className="rounded-xl border border-foreground/8">
        {flat ? (
          flat.length ? (
            <ul className="flex flex-col p-1">{flat.map((p) => item(p, true))}</ul>
          ) : (
            <p className="px-3 py-6 text-center text-[13px] text-muted-foreground">
              {view === "selected" ? "Nothing chosen yet." : "No permission matches."}
            </p>
          )
        ) : (
          <ul className="divide-y divide-foreground/8">
            {GROUPS.map(({ group, items }) => {
              const count = items.filter((p) => selected.has(p.id)).length
              const expanded = open.has(group)
              const anySupported = items.some((p) => supported(p.id))
              return (
                <li key={group}>
                  <div className="flex items-center gap-2 pr-3">
                    <button
                      type="button"
                      aria-expanded={expanded}
                      aria-controls={`${id}-${group}`}
                      onClick={() =>
                        setOpen((o) => {
                          const n = new Set(o)
                          if (n.has(group)) n.delete(group)
                          else n.add(group)
                          return n
                        })
                      }
                      className="flex min-h-11 min-w-0 flex-1 items-center gap-2 rounded-lg pl-3 text-left text-[13.5px] font-medium outline-none focus-visible:ring-3 focus-visible:ring-ring/40"
                    >
                      <ChevronRightIcon
                        aria-hidden
                        className={cn(
                          "size-3.5 shrink-0 text-muted-foreground transition-transform duration-200 motion-reduce:transition-none",
                          expanded && "rotate-90"
                        )}
                      />
                      <span className="truncate">{group}</span>
                      <span className="ml-auto shrink-0 pl-2 text-[12px] font-normal text-muted-foreground tabular-nums">
                        {count} of {items.length}
                      </span>
                    </button>
                    <Checkbox
                      aria-label={`All ${group} permissions`}
                      checked={count > 0 && count === items.length}
                      indeterminate={count > 0 && count < items.length}
                      disabled={disabled || (!anySupported && count === 0)}
                      onCheckedChange={(on) => setGroup(items, on)}
                    />
                  </div>
                  {expanded && (
                    <ul id={`${id}-${group}`} className="flex flex-col px-1 pb-1.5 pl-5">
                      {items.map((p) => item(p, false))}
                    </ul>
                  )}
                </li>
              )
            })}
          </ul>
        )}
      </div>

      <PermissionNotes value={value} />
    </section>
  )
}

/** What the chosen rights mean beyond their names. */
function PermissionNotes({ value }: { value: readonly GuestPermission[] }) {
  const root = value.includes("terminal.root")
  const input = value.some((p) => INPUT_RIGHTS.has(p))
  if (!value.length)
    return (
      <p role="alert" className="text-[12.5px] text-destructive">
        Choose at least one permission.
      </p>
    )
  if (!root && !input) return null
  return (
    <div className="flex flex-col gap-1.5 text-[12.5px] leading-relaxed">
      {root && (
        <p className="flex gap-2 rounded-lg bg-destructive/10 px-3 py-2 text-destructive">
          <TriangleAlertIcon aria-hidden className="mt-0.5 size-3.5 shrink-0" />
          Root terminal is full control of the device, including changes that outlast this link.
        </p>
      )}
      {input && (
        <p className="text-muted-foreground">
          Touch and typing reach every app on the device, Settings included.
        </p>
      )}
    </div>
  )
}

/** Granted rights as quiet chips, grouped, for a link that no longer works. */
export function PermissionSummary({ value }: { value: readonly GuestPermission[] }) {
  const byGroup = GROUPS.map(({ group }) => ({
    group,
    items: value.filter((p) => GROUP_OF.get(p) === group),
  })).filter((g) => g.items.length)
  return (
    <dl className="flex flex-col divide-y divide-foreground/8 border-y border-foreground/8">
      {byGroup.map(({ group, items }) => (
        <div key={group} className="grid grid-cols-[minmax(0,8rem)_minmax(0,1fr)] gap-4 py-2 text-[13px]">
          <dt className="truncate text-muted-foreground">{group}</dt>
          <dd className="min-w-0 text-right break-words">{items.map(permissionLabel).join(", ")}</dd>
        </div>
      ))}
    </dl>
  )
}
