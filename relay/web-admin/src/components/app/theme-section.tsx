import {
  CheckIcon,
  CopyIcon,
  DownloadIcon,
  MoreHorizontalIcon,
  PencilIcon,
  PlusIcon,
  Trash2Icon,
  UploadIcon,
} from "lucide-react"
import {
  memo,
  useDeferredValue,
  useId,
  useMemo,
  useRef,
  useState,
  type CSSProperties,
} from "react"
import { toast } from "@/lib/toast"
import {
  BUILTIN_THEMES,
  DEFAULT_THEME_IDS,
  MAX_THEME_BYTES,
  THEME_ROLES,
  parseCustomTheme,
  resolveTheme,
  themeCssVars,
  themeProblems,
  type CustomTheme,
  type ResolvedTheme,
  type ThemeKind,
  type ThemeRole,
} from "@/lib/theme/theme"
import { useTheme } from "@/components/theme-provider"
import { Button } from "@/components/ui/button"
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuSeparator,
  DropdownMenuTrigger,
} from "@/components/ui/dropdown-menu"
import { Input } from "@/components/ui/input"
import {
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select"
import { cn } from "@/lib/utils"
import { ResponsiveDialog } from "./responsive-dialog"

const GROUPS: { label: string; roles: ThemeRole[] }[] = [
  {
    label: "Surfaces",
    roles: [
      "background",
      "surface",
      "raised",
      "popover",
      "border",
      "controlBorder",
    ],
  },
  { label: "Text", roles: ["text", "secondaryText", "mutedText"] },
  {
    label: "Accent",
    roles: ["primary", "onPrimary", "accent", "onAccent", "focus"],
  },
  { label: "Status", roles: ["positive", "negative", "warning"] },
  {
    label: "Charts",
    roles: ["chart1", "chart2", "chart3", "chart4", "chart5"],
  },
]

const slug = (name: string) =>
  name
    .toLowerCase()
    .normalize("NFKD")
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "")
    .slice(0, 32) || "theme"

export function ThemeSection() {
  const { themes, selection, selectTheme, custom, setCustomThemes } =
    useTheme()
  const [editing, setEditing] = useState<CustomTheme | null>(null)
  const file = useRef<HTMLInputElement>(null)

  const uniqueId = (name: string, except?: string) => {
    const taken = new Set([
      ...BUILTIN_THEMES.map((b) => b.id),
      ...custom.filter((c) => c.id !== except).map((c) => c.id),
    ])
    let id = slug(name)
    for (let n = 2; taken.has(id); n++) id = `${slug(name).slice(0, 28)}-${n}`
    return id
  }

  /** Saves a theme in this browser and picks it. */
  const upsert = async (theme: CustomTheme) => {
    const others = custom.filter((c) => c.id !== theme.id)
    const at = custom.findIndex((c) => c.id === theme.id)
    setCustomThemes(
      at === -1
        ? [...others, theme]
        : [...others.slice(0, at), theme, ...others.slice(at)]
    )
    selectTheme(resolveTheme(theme).kind, theme.id)
    toast.success("Saved")
    return true
  }

  const duplicate = (from: ResolvedTheme) =>
    setEditing({
      version: 1,
      id: "",
      name: `${from.name} 2`,
      base: from.base,
      tokens: { ...from.tokens },
    })

  const exportTheme = (theme: ResolvedTheme) => {
    const doc = theme.builtin
      ? { version: 1, name: theme.name, base: theme.id, tokens: theme.tokens }
      : (({ id: _id, ...rest }) => rest)(custom.find((c) => c.id === theme.id)!)
    const blob = new Blob([JSON.stringify(doc, null, 2)], {
      type: "application/json",
    })
    const a = document.createElement("a")
    a.href = URL.createObjectURL(blob)
    a.download = `${slug(theme.name)}.rctl-theme.json`
    a.click()
    URL.revokeObjectURL(a.href)
  }

  const importTheme = async (f: File) => {
    if (f.size > MAX_THEME_BYTES) return toast.error("Theme files are limited to 16 KB")
    try {
      const parsed = parseCustomTheme(JSON.parse(await f.text()))
      if (!parsed) return toast.error("This is not a valid theme file")
      const theme: CustomTheme = { ...parsed, id: uniqueId(parsed.name) }
      const problems = themeProblems(resolveTheme(theme).tokens)
      if (problems.length)
        return toast.error(`Not enough contrast: ${problems[0]}`)
      await upsert(theme)
    } catch {
      toast.error("This is not a valid theme file")
    }
  }

  return (
    <div className="flex flex-col gap-6">
      {(["dark", "light"] as ThemeKind[]).map((kind) => (
        <section key={kind}>
          <div className="mb-3 flex items-center justify-between">
            <h3 className="text-[14px] font-semibold">
              {kind === "dark" ? "Dark theme" : "Light theme"}
            </h3>
          </div>
          <div className="grid grid-cols-2 gap-3 lg:grid-cols-3">
            {themes
              .filter((th) => th.kind === kind)
              .map((th) => (
                <ThemeCard
                  key={th.id}
                  theme={th}
                  selected={selection[kind] === th.id}
                  onSelect={() => selectTheme(kind, th.id)}
                  menu={
                    <DropdownMenu>
                      <DropdownMenuTrigger
                        render={
                          <Button
                            variant="ghost"
                            size="icon-xs"
                            aria-label={`${th.name}, theme actions`}
                            className="text-muted-foreground"
                          />
                        }
                      >
                        <MoreHorizontalIcon />
                      </DropdownMenuTrigger>
                      <DropdownMenuContent align="end" className="w-48">
                        {!th.builtin && (
                          <DropdownMenuItem
                            onClick={() =>
                              setEditing(custom.find((c) => c.id === th.id)!)
                            }
                          >
                            <PencilIcon /> Edit
                          </DropdownMenuItem>
                        )}
                        <DropdownMenuItem onClick={() => duplicate(th)}>
                          <CopyIcon /> Duplicate
                        </DropdownMenuItem>
                        <DropdownMenuItem onClick={() => exportTheme(th)}>
                          <DownloadIcon /> Export
                        </DropdownMenuItem>
                        {!th.builtin && (
                          <>
                            <DropdownMenuSeparator />
                            <DropdownMenuItem
                              variant="destructive"
                              onClick={() => {
                                if (selection[kind] === th.id)
                                  selectTheme(kind, DEFAULT_THEME_IDS[kind])
                                setCustomThemes(
                                  custom.filter((c) => c.id !== th.id)
                                )
                              }}
                            >
                              <Trash2Icon /> Delete
                            </DropdownMenuItem>
                          </>
                        )}
                      </DropdownMenuContent>
                    </DropdownMenu>
                  }
                />
              ))}
          </div>
        </section>
      ))}

      <div className="flex flex-wrap gap-2">
        <Button
          variant="outline"
          onClick={() =>
            duplicate(
              themes.find((th) => th.id === selection.dark) ?? themes[0]
            )
          }
        >
          <PlusIcon /> Create theme
        </Button>
        <Button variant="outline" onClick={() => file.current?.click()}>
          <UploadIcon /> Import theme
        </Button>
        <input
          ref={file}
          type="file"
          accept=".json,application/json"
          className="hidden"
          onChange={(e) => {
            const f = e.target.files?.[0]
            e.target.value = ""
            if (f) void importTheme(f)
          }}
        />
      </div>

      <ThemeEditor
        theme={editing}
        onClose={() => setEditing(null)}
        onSave={async (theme) => {
          // A failed save keeps the editor open with the changes.
          if (await upsert({ ...theme, id: theme.id || uniqueId(theme.name) }))
            setEditing(null)
        }}
      />
    </div>
  )
}

/**
 * A miniature of the console painted with the theme's own colors: the
 * floating tab pill, the headline, the relay field and a row of devices.
 */
const ThemePreview = memo(function ThemePreview({
  tokens,
  className,
}: {
  tokens: ResolvedTheme["tokens"]
  className?: string
}) {
  const ember =
    tokens.accent.toLowerCase() === tokens.text.toLowerCase() ? tokens.warning : tokens.accent
  return (
    <div
      aria-hidden
      className={cn("relative overflow-hidden rounded-md border", className)}
      style={{ background: tokens.background, borderColor: tokens.border }}
    >
      {/* The tab pill, floating. */}
      <div
        className="absolute top-[7%] left-1/2 flex h-[13%] w-[78%] -translate-x-1/2 items-center gap-[4%] rounded-full px-[3%]"
        style={{
          background: alpha(tokens.popover, "E6"),
          boxShadow: `0 0 0 0.5px ${tokens.border}, 0 2px 6px -2px rgb(0 0 0 / 0.18)`,
        }}
      >
        <div className="aspect-square h-[58%] rounded-[2px]" style={{ background: tokens.text }} />
        <div className="flex h-[62%] flex-1 items-center gap-[6%] rounded-full px-[3%]" style={{ background: alpha(tokens.text, "0D") }}>
          <div className="h-[78%] w-[26%] rounded-full" style={{ background: tokens.surface }} />
          {[0, 1, 2].map((i) => (
            <div key={i} className="h-[2px] w-[14%] rounded-full" style={{ background: tokens.mutedText }} />
          ))}
        </div>
        <div className="h-[56%] w-[16%] rounded-full" style={{ background: tokens.primary }} />
      </div>
      {/* The hero card: headline left, the relay field right. */}
      <div
        className="absolute top-[27%] right-[7%] left-[7%] h-[42%] rounded-[4px]"
        style={{ background: tokens.surface, boxShadow: `0 0 0 0.5px ${tokens.border}` }}
      >
        <div className="absolute top-[22%] left-[7%] h-[13%] w-[28%] rounded-[2px]" style={{ background: tokens.text }} />
        <div className="absolute top-[44%] left-[7%] h-[6%] w-[22%] rounded-full" style={{ background: tokens.mutedText }} />
        <svg viewBox="0 0 100 50" className="absolute top-0 right-0 h-full w-[60%]" aria-hidden>
          {[14, 26, 38].map((r) => (
            <ellipse key={r} cx="52" cy="25" rx={r} ry={r * 0.42} fill="none" stroke={tokens.text} strokeOpacity="0.14" strokeWidth="0.7" />
          ))}
          <line x1="52" y1="25" x2="62" y2="20" stroke={tokens.positive} strokeOpacity="0.6" strokeWidth="0.7" />
          <line x1="52" y1="25" x2="76" y2="31" stroke={ember} strokeOpacity="0.6" strokeWidth="0.7" strokeDasharray="1.5 1.5" />
          <circle cx="62" cy="20" r="2.2" fill={tokens.positive} />
          <circle cx="42" cy="30" r="2.2" fill={tokens.positive} />
          <circle cx="76" cy="31" r="2.2" fill={ember} />
          <circle cx="20" cy="22" r="2" fill="none" stroke={tokens.text} strokeOpacity="0.4" strokeWidth="0.7" />
          <circle cx="52" cy="25" r="2.8" fill={tokens.text} />
        </svg>
      </div>
      {/* A ruled list of devices. */}
      <div className="absolute top-[75%] right-[7%] left-[7%] flex flex-col">
        {[0, 1].map((i) => (
          <div
            key={i}
            className="flex h-[0.55rem] items-center gap-[4%] border-t"
            style={{ borderColor: tokens.border }}
          >
            <div className="h-[60%] w-[4%] rounded-[1px]" style={{ background: tokens.text }} />
            <div className="h-[2px] w-[30%] rounded-full" style={{ background: tokens.secondaryText }} />
            <div className="ml-auto size-[4px] rounded-full" style={{ background: i ? tokens.positive : ember }} />
          </div>
        ))}
      </div>
    </div>
  )
})

const ROLE_LABELS: Record<ThemeRole, string> = {
  background: "Background",
  surface: "Surface",
  raised: "Raised",
  popover: "Menus",
  border: "Lines",
  controlBorder: "Control border",
  text: "Text",
  secondaryText: "Secondary text",
  mutedText: "Muted text",
  primary: "Buttons",
  onPrimary: "On buttons",
  accent: "Accent",
  onAccent: "On accent",
  focus: "Focus ring",
  positive: "Positive",
  negative: "Negative",
  warning: "Warning",
  chart1: "Chart 1",
  chart2: "Chart 2",
  chart3: "Chart 3",
  chart4: "Chart 4",
  chart5: "Chart 5",
}

/** A token color with an alpha byte appended (#RRGGBB + AA). */
const alpha = (hex: string, aa: string) =>
  /^#[0-9a-f]{6}$/i.test(hex) ? `${hex}${aa}` : hex

function ThemeCard({
  theme,
  selected,
  onSelect,
  menu,
}: {
  theme: ResolvedTheme
  selected: boolean
  onSelect: () => void
  menu: React.ReactNode
}) {
  // One toggle per theme, named by the theme: the preview and the name
  // are its face. The actions menu sits beside it, not inside it.
  return (
    <div
      className={cn(
        "group relative rounded-2xl border bg-card p-2 shadow-lift transition-[border-color,box-shadow] duration-150",
        selected
          ? "border-transparent ring-2 ring-ring"
          : "hover:border-foreground/15"
      )}
    >
      <button
        type="button"
        onClick={onSelect}
        aria-pressed={selected}
        className="block w-full rounded-lg text-left outline-none focus-visible:ring-3 focus-visible:ring-ring/40"
      >
        <ThemePreview tokens={theme.tokens} className="aspect-[16/9]" />
        <span className="mt-2 flex min-h-6 items-center gap-1.5 px-0.5 pr-7">
          {selected && <CheckIcon className="size-3.5 shrink-0 text-brand" aria-hidden />}
          <span className="min-w-0 flex-1 truncate text-[13px] font-medium">{theme.name}</span>
        </span>
      </button>
      <div className="absolute right-2 bottom-2">{menu}</div>
    </div>
  )
}

function ThemeEditor({
  theme,
  onClose,
  onSave,
}: {
  theme: CustomTheme | null
  onClose: () => void
  onSave: (theme: CustomTheme) => Promise<void>
}) {
  return (
    <ResponsiveDialog
      open={theme !== null}
      onOpenChange={(o) => !o && onClose()}
      title={theme?.id ? "Edit theme" : "Create theme"}
      className="sm:max-w-3xl"
    >
      {theme && (
        <EditorBody
          key={theme.id || "new"}
          initial={theme}
          onCancel={onClose}
          onSave={onSave}
        />
      )}
    </ResponsiveDialog>
  )
}

function EditorBody({
  initial,
  onCancel,
  onSave,
}: {
  initial: CustomTheme
  onCancel: () => void
  onSave: (theme: CustomTheme) => Promise<void>
}) {
  const [name, setName] = useState(initial.name)
  const [base, setBase] = useState(initial.base)
  const [tokens, setTokens] = useState<Partial<Record<ThemeRole, string>>>({
    ...resolveTheme(initial).tokens,
  })
  const deferredTokens = useDeferredValue(tokens)
  const [saving, setSaving] = useState(false)
  const resolved = useMemo(
    () =>
      resolveTheme({
        ...initial,
        base,
        tokens: tokens as CustomTheme["tokens"],
      }),
    [initial, base, tokens]
  )
  const previewResolved = useMemo(
    () =>
      deferredTokens === tokens
        ? resolved
        : resolveTheme({
            ...initial,
            base,
            tokens: deferredTokens as CustomTheme["tokens"],
          }),
    [deferredTokens, tokens, resolved, initial, base]
  )
  const problems = themeProblems(resolved.tokens)
  const previewVars = useMemo(
    () => themeCssVars(previewResolved.tokens) as CSSProperties,
    [previewResolved.tokens]
  )

  const setRole = (role: ThemeRole, value: string) => {
    const v = value.startsWith("#") ? value : `#${value}`
    setTokens((prev) => ({ ...prev, [role]: v }))
  }
  const id = useId()

  return (
    <div className="grid gap-6 md:grid-cols-[minmax(0,1fr)_17rem]">
      <div className="flex flex-col gap-4">
        <div className="grid grid-cols-[1fr_9rem] gap-3">
          <Input
            value={name}
            onChange={(e) => setName(e.target.value)}
            placeholder="Name"
            aria-label="Theme name"
            maxLength={40}
          />
          <Select value={base} onValueChange={(v) => setBase(v as string)}>
            <SelectTrigger className="w-full" aria-label="Based on">
              <SelectValue>
                {(v: string) => BUILTIN_THEMES.find((b) => b.id === v)?.name}
              </SelectValue>
            </SelectTrigger>
            <SelectContent>
              {BUILTIN_THEMES.map((b) => (
                <SelectItem key={b.id} value={b.id}>
                  {b.name}
                </SelectItem>
              ))}
            </SelectContent>
          </Select>
        </div>
        {GROUPS.map((group) => (
          <div key={group.label}>
            <div className="mb-1.5 text-[12px] font-medium text-muted-foreground">
              {group.label}
            </div>
            <div className="grid grid-cols-1 gap-x-4 gap-y-1.5 sm:grid-cols-2">
              {group.roles.map((role) => (
                <div key={role} className="flex items-center gap-2 text-[13px]">
                  <input
                    type="color"
                    value={resolved.tokens[role].toLowerCase()}
                    onChange={(e) => setRole(role, e.target.value)}
                    aria-label={`${ROLE_LABELS[role]}, color picker`}
                    className="size-7 shrink-0 cursor-pointer rounded-lg border border-foreground/12 bg-transparent p-0.5"
                  />
                  <label htmlFor={`${id}-${role}`} className="min-w-0 flex-1 truncate">
                    {ROLE_LABELS[role]}
                  </label>
                  <HexInput
                    id={`${id}-${role}`}
                    value={resolved.tokens[role]}
                    onCommit={(v) => setRole(role, v)}
                  />
                </div>
              ))}
            </div>
          </div>
        ))}
      </div>
      <div className="flex flex-col gap-3">
        <div className="text-[12px] font-medium text-muted-foreground">
          Preview
        </div>
        {/* The preview paints real components with the edited variables. */}
        <div
          style={previewVars}
          className="rounded-2xl border bg-background p-3 text-foreground"
        >
          <div className="text-[11px] text-muted-foreground">
            Devices online
          </div>
          <div className="font-display text-[26px] leading-tight">5 of 8</div>
          <div className="mt-2 flex gap-1.5">
            <span className="rounded-full bg-primary px-2.5 py-1 text-[11px] font-medium text-primary-foreground">
              Add device
            </span>
            <span className="rounded-full bg-wash px-2.5 py-1 text-[11px]">
              Cancel
            </span>
          </div>
          <div className="mt-3 divide-y border-y text-[12px]">
            {["Devices online", "Controllers", "Guest links"].map(
              (row, i) => (
                <div key={row} className="flex justify-between py-1.5">
                  <span>{row}</span>
                  <span
                    className={cn(
                      "font-figure",
                      i === 2 ? "text-positive" : "text-text-2"
                    )}
                  >
                    {["5", "2", "1"][i]}
                  </span>
                </div>
              )
            )}
          </div>
          <ThemePreview
            tokens={previewResolved.tokens}
            className="mt-3 aspect-[16/9]"
          />
        </div>
        {problems.length > 0 ? (
          <div className="rounded-lg bg-negative/10 px-3 py-2.5 text-[12px] text-negative">
            <div className="mb-1 font-medium">Not enough contrast</div>
            {problems.map((p) => (
              <div key={p} className="font-figure">
                {p}
              </div>
            ))}
          </div>
        ) : (
          <div className="text-[12px] text-positive">
            Contrast checks passed
          </div>
        )}
        <div className="mt-auto flex justify-end gap-2">
          <Button variant="secondary" onClick={onCancel}>
            Cancel
          </Button>
          <Button
            disabled={problems.length > 0 || !name.trim() || saving}
            onClick={async () => {
              setSaving(true)
              try {
                const overrides = Object.fromEntries(
                  THEME_ROLES.filter(
                    (r) =>
                      tokens[r] &&
                      tokens[r]!.toUpperCase() !==
                        BUILTIN_THEMES.find((b) => b.id === base)!.tokens[r]
                  ).map((r) => [r, tokens[r]!.toUpperCase()])
                )
                await onSave({
                  version: 1,
                  id: initial.id,
                  name: name.trim(),
                  base,
                  tokens: overrides,
                })
              } finally {
                setSaving(false)
              }
            }}
          >
            Save
          </Button>
        </div>
      </div>
    </div>
  )
}

/**
 * A hex color typed by hand. What is typed stays as typed while the field
 * has focus (a half-typed value is not a color yet); each complete value is
 * applied as it is reached, and leaving the field shows the applied one.
 */
function HexInput({
  id,
  value,
  onCommit,
}: {
  id: string
  value: string
  onCommit: (hex: string) => void
}) {
  const [draft, setDraft] = useState<string | null>(null)
  return (
    <input
      id={id}
      value={draft ?? value}
      inputMode="text"
      autoComplete="off"
      spellCheck={false}
      maxLength={7}
      onChange={(e) => {
        const next = e.target.value.trim()
        if (!/^#?[0-9a-fA-F]{0,6}$/.test(next)) return
        setDraft(next)
        if (next.replace("#", "").length === 6) onCommit(next)
      }}
      onBlur={() => setDraft(null)}
      className="w-20 rounded-lg border border-foreground/12 bg-transparent px-2 py-1 font-figure text-[12px] uppercase outline-hidden transition-[color,background-color,border-color,box-shadow] focus-visible:border-ring focus-visible:ring-1 focus-visible:ring-ring dark:bg-wash"
    />
  )
}
