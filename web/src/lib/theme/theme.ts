// A copy of relay/web-admin/src/lib/theme/theme.ts, so the device client and
// the relay admin share one theme model and storage format. Everything below
// this note must stay identical to that file (tests/themeModel.test.mjs).

/*
 * Theme model
 * -----------
 * A theme is a small, closed set of color roles. Built-in themes are
 * immutable; a custom theme names a built-in `base` and overrides any subset
 * of its roles. Only six-digit hex values for known roles are accepted, and
 * they are applied through fixed CSS custom properties, so a theme file can
 * never inject CSS or markup.
 */

export const THEME_ROLES = [
  "background",
  "surface",
  "raised",
  "popover",
  "border",
  "controlBorder",
  "text",
  "secondaryText",
  "mutedText",
  "primary",
  "onPrimary",
  "accent",
  "onAccent",
  "positive",
  "negative",
  "warning",
  "focus",
  "chart1",
  "chart2",
  "chart3",
  "chart4",
  "chart5",
] as const

export type ThemeRole = (typeof THEME_ROLES)[number]
export type ThemeTokens = Record<ThemeRole, string>
export type ThemeKind = "light" | "dark"

export type BuiltinTheme = {
  id: string
  name: string
  kind: ThemeKind
  tokens: ThemeTokens
}

/*
 * Built-in ids are stable storage keys; display names may change.
 * Frost and Smoke: neutral glass, the defaults; their floating layers are
 * translucent (the glass utilities in index.css). Ink and Paper: warm
 * ink and sand. Onyx and Chalk: strict monochrome. Every theme carries the
 * ember signal or its own. `primary` paints buttons; `accent` is the
 * signal color.
 */
export const BUILTIN_THEMES: BuiltinTheme[] = [
  {
    id: "frost",
    name: "Frost",
    kind: "light",
    tokens: {
      background: "#F3F3F5",
      surface: "#FFFFFF",
      raised: "#EBEBEE",
      popover: "#FFFFFF",
      border: "#E3E3E8",
      controlBorder: "#BDBDC6",
      text: "#17171A",
      secondaryText: "#3D3D44",
      mutedText: "#66666E",
      primary: "#17171A",
      onPrimary: "#FFFFFF",
      accent: "#B4532A",
      onAccent: "#FFFFFF",
      positive: "#1D7A4C",
      negative: "#C42B2B",
      warning: "#985A00",
      focus: "#B4532A",
      chart1: "#B4532A",
      chart2: "#3561C4",
      chart3: "#2F8A57",
      chart4: "#8A4FB0",
      chart5: "#8A8A93",
    },
  },
  {
    id: "smoke",
    name: "Smoke",
    kind: "dark",
    tokens: {
      background: "#0F0F11",
      surface: "#17171A",
      raised: "#232327",
      popover: "#1C1C20",
      border: "#2A2A2F",
      controlBorder: "#45454D",
      text: "#F3F3F5",
      secondaryText: "#D2D2D8",
      mutedText: "#9E9EA7",
      primary: "#F3F3F5",
      onPrimary: "#0F0F11",
      accent: "#F0A07A",
      onAccent: "#1E0F06",
      positive: "#6FD39B",
      negative: "#FF8A80",
      warning: "#F2C55C",
      focus: "#F0A07A",
      chart1: "#F0A07A",
      chart2: "#8FB0F2",
      chart3: "#6FD39B",
      chart4: "#CFA2EC",
      chart5: "#9E9EA7",
    },
  },
  {
    id: "graphite",
    name: "Ink",
    kind: "dark",
    tokens: {
      background: "#0C0B0A",
      surface: "#12110F",
      raised: "#1B1916",
      popover: "#181614",
      border: "#262320",
      controlBorder: "#423C35",
      text: "#F6F1EA",
      secondaryText: "#CFC6BA",
      mutedText: "#A59D91",
      primary: "#F6F1EA",
      onPrimary: "#0C0B0A",
      accent: "#EC9468",
      onAccent: "#1E0F06",
      positive: "#8FBF8A",
      negative: "#F4868F",
      warning: "#E5C36B",
      focus: "#EC9468",
      chart1: "#EC9468",
      chart2: "#9DB4E6",
      chart3: "#8FBF8A",
      chart4: "#D7A3D3",
      chart5: "#A59D91",
    },
  },
  {
    id: "porcelain",
    name: "Paper",
    kind: "light",
    tokens: {
      background: "#F6F2EA",
      surface: "#FBF8F2",
      raised: "#ECE6DB",
      popover: "#FFFDF9",
      border: "#E2DACD",
      controlBorder: "#BDB3A4",
      text: "#1E1A15",
      secondaryText: "#4F473D",
      mutedText: "#675E50",
      primary: "#1E1A15",
      onPrimary: "#F6F1EA",
      accent: "#A94F2A",
      onAccent: "#FFFFFF",
      positive: "#3D6B38",
      negative: "#A8323F",
      warning: "#855610",
      focus: "#A94F2A",
      chart1: "#A94F2A",
      chart2: "#3E5FA8",
      chart3: "#4F7F49",
      chart4: "#86488A",
      chart5: "#857D72",
    },
  },
  {
    id: "onyx",
    name: "Onyx",
    kind: "dark",
    tokens: {
      background: "#000000",
      surface: "#0A0A0A",
      raised: "#161616",
      popover: "#121212",
      border: "#1F1F1F",
      controlBorder: "#3D3D3D",
      text: "#EDEDED",
      secondaryText: "#B4B4B4",
      mutedText: "#8F8F8F",
      primary: "#EDEDED",
      onPrimary: "#0A0A0A",
      accent: "#EDEDED",
      onAccent: "#0A0A0A",
      positive: "#3DD68C",
      negative: "#FF9592",
      warning: "#FFCA16",
      focus: "#70B8FF",
      chart1: "#EDEDED",
      chart2: "#70B8FF",
      chart3: "#3DD68C",
      chart4: "#FFCA16",
      chart5: "#FF977D",
    },
  },
  {
    id: "chalk",
    name: "Chalk",
    kind: "light",
    tokens: {
      background: "#FDFDFD",
      surface: "#FFFFFF",
      raised: "#F2F2F2",
      popover: "#FFFFFF",
      border: "#E8E8E8",
      controlBorder: "#C2C2C2",
      text: "#111111",
      secondaryText: "#474747",
      mutedText: "#646464",
      primary: "#111111",
      onPrimary: "#FFFFFF",
      accent: "#111111",
      onAccent: "#FFFFFF",
      positive: "#18794E",
      negative: "#CE2C31",
      warning: "#AB6400",
      focus: "#0D74CE",
      chart1: "#111111",
      chart2: "#0D74CE",
      chart3: "#18794E",
      chart4: "#AB6400",
      chart5: "#8E4EC6",
    },
  },
]

export const DEFAULT_THEME_IDS: Record<ThemeKind, string> = {
  dark: "smoke",
  light: "frost",
}

/** A theme id as stored: lowercase letters, digits and dashes. */
export const THEME_ID = /^[a-z0-9][a-z0-9-]{0,39}$/
const HEX = /^#[0-9A-Fa-f]{6}$/
const THEME_FILE_KEYS = new Set(["version", "id", "name", "base", "tokens"])

/** A custom theme file, as exported and imported. */
export type CustomThemeFile = {
  version: 1
  id?: string
  name: string
  base: string
  tokens: Partial<Record<ThemeRole, string>>
}

export type CustomTheme = CustomThemeFile & { id: string }

const isRecord = (value: unknown): value is Record<string, unknown> =>
  typeof value === "object" && value !== null && !Array.isArray(value)

/**
 * Reads a custom theme from untrusted data (an imported file, the local
 * cache) without a schema library, so the bundle carries none. Unknown keys,
 * unknown roles and anything but six-digit hex colors are refused. Null when
 * the value is not a valid theme.
 */
export function parseCustomTheme(value: unknown): CustomThemeFile | null {
  if (!isRecord(value)) return null
  if (Object.keys(value).some((key) => !THEME_FILE_KEYS.has(key))) return null
  if (value.version !== 1) return null
  const { id, base, tokens } = value
  if (id !== undefined && (typeof id !== "string" || !THEME_ID.test(id)))
    return null
  if (typeof value.name !== "string") return null
  const name = value.name.trim()
  if (name.length < 1 || name.length > 40) return null
  if (typeof base !== "string" || !BUILTIN_THEMES.some((t) => t.id === base))
    return null
  if (!isRecord(tokens)) return null
  const roles = new Set<string>(THEME_ROLES)
  const read: Partial<Record<ThemeRole, string>> = {}
  for (const [role, color] of Object.entries(tokens)) {
    if (!roles.has(role)) return null
    if (color === undefined) continue
    if (typeof color !== "string" || !HEX.test(color)) return null
    read[role as ThemeRole] = color
  }
  return {
    version: 1,
    ...(id === undefined ? {} : { id }),
    name,
    base,
    tokens: read,
  }
}

/**
 * Custom themes saved before a built-in with the same id existed keep
 * working under a free id (`onyx` becomes `onyx-2`).
 */
export function normalizeCustomThemes<T extends { id: string }>(
  list: T[]
): T[] {
  const builtin = new Set(BUILTIN_THEMES.map((b) => b.id))
  const taken = new Set([...builtin, ...list.map((t) => t.id)])
  return list.map((theme) => {
    if (!builtin.has(theme.id)) return theme
    let n = 2
    while (taken.has(`${theme.id}-${n}`)) n++
    const id = `${theme.id}-${n}`
    taken.add(id)
    return { ...theme, id }
  })
}

/** Bumped when built-in palettes change, so stale pre-paint caches are ignored. */
export const THEME_CACHE_VERSION = 3

/** File size cap for imported theme files. */
export const MAX_THEME_BYTES = 16 * 1024

/** `base` is the built-in theme this one derives from (itself when built in). */
export type ResolvedTheme = {
  id: string
  name: string
  kind: ThemeKind
  base: string
  tokens: ThemeTokens
  builtin: boolean
}

export function resolveTheme(theme: BuiltinTheme | CustomTheme): ResolvedTheme {
  if ("kind" in theme) return { ...theme, base: theme.id, builtin: true }
  const base =
    BUILTIN_THEMES.find((t) => t.id === theme.base) ?? BUILTIN_THEMES[0]
  const tokens = { ...base.tokens }
  for (const role of THEME_ROLES) {
    const value = theme.tokens[role]
    if (value) tokens[role] = value.toUpperCase()
  }
  return {
    id: theme.id,
    name: theme.name,
    kind: base.kind,
    base: base.id,
    tokens,
    builtin: false,
  }
}

/* ------------------------------- Contrast -------------------------------- */

function channel(c: number): number {
  const s = c / 255
  return s <= 0.04045 ? s / 12.92 : ((s + 0.055) / 1.055) ** 2.4
}

export function luminance(color: string): number {
  const n = Number.parseInt(color.slice(1), 16)
  return (
    0.2126 * channel((n >> 16) & 255) +
    0.7152 * channel((n >> 8) & 255) +
    0.0722 * channel(n & 255)
  )
}

export function contrast(a: string, b: string): number {
  const [x, y] = [luminance(a), luminance(b)].sort((p, q) => q - p)
  return (x + 0.05) / (y + 0.05)
}

/** WCAG checks a theme must pass before it can be applied. */
export function themeProblems(tokens: ThemeTokens): string[] {
  const checks: [ThemeRole, ThemeRole, number][] = [
    ["text", "background", 4.5],
    ["text", "surface", 4.5],
    ["secondaryText", "background", 4.5],
    ["mutedText", "background", 4.5],
    ["mutedText", "surface", 4.5],
    ["onAccent", "accent", 4.5],
    ["onPrimary", "primary", 4.5],
    ["text", "popover", 4.5],
    ["text", "raised", 4.5],
    ["secondaryText", "surface", 4.5],
    ["mutedText", "popover", 3],
    ["accent", "background", 3],
    ["primary", "background", 3],
    ["controlBorder", "background", 1.6],
    ["focus", "background", 3],
  ]
  return checks
    .filter(([fg, bg, min]) => contrast(tokens[fg], tokens[bg]) < min)
    .map(
      ([fg, bg, min]) =>
        `${fg} on ${bg}: ${contrast(tokens[fg], tokens[bg]).toFixed(2)} < ${min}`
    )
}

/**
 * CSS custom properties for a resolved theme. Property names are fixed here;
 * values are validated hex colors, so the output is always safe to apply
 * with `style.setProperty`.
 */
export function themeCssVars(tokens: ThemeTokens): Record<string, string> {
  const vars: Record<string, string> = {
    "--background": tokens.background,
    "--foreground": tokens.text,
    "--card": tokens.surface,
    "--card-foreground": tokens.text,
    "--popover": tokens.popover,
    "--popover-foreground": tokens.text,
    "--primary": tokens.primary,
    "--primary-foreground": tokens.onPrimary,
    "--secondary": tokens.raised,
    "--secondary-foreground": tokens.text,
    "--muted": tokens.raised,
    "--muted-foreground": tokens.mutedText,
    "--accent": tokens.raised,
    "--accent-foreground": tokens.text,
    "--destructive": tokens.negative,
    "--border": tokens.border,
    "--input": tokens.controlBorder,
    "--ring": tokens.focus,
    "--surface": tokens.surface,
    "--raised": tokens.raised,
    "--text-2": tokens.secondaryText,
    "--brand": tokens.accent,
    "--brand-foreground": tokens.onAccent,
    "--positive": tokens.positive,
    "--negative": tokens.negative,
    "--warning": tokens.warning,
    "--chart-1": tokens.chart1,
    "--chart-2": tokens.chart2,
    "--chart-3": tokens.chart3,
    "--chart-4": tokens.chart4,
    "--chart-5": tokens.chart5,
    "--sidebar": tokens.background,
    "--sidebar-foreground": tokens.secondaryText,
    "--sidebar-primary": tokens.primary,
    "--sidebar-primary-foreground": tokens.onPrimary,
    "--sidebar-accent": tokens.raised,
    "--sidebar-accent-foreground": tokens.text,
    "--sidebar-border": tokens.border,
    "--sidebar-ring": tokens.focus,
  }
  // Each color's channels, for translucent colors in browsers without
  // color-mix().
  for (const [name, value] of Object.entries(vars))
    if (/^#[0-9a-f]{6}$/i.test(value)) vars[`${name}-rgb`] = hexChannels(value)
  return vars
}

/** "#A94F2A" (or "#FFF") as "169 79 42". */
export function hexChannels(hex: string): string {
  const digits = hex.length === 4 ? hex.replace(/\w/g, "$&$&") : hex
  const n = Number.parseInt(digits.slice(1), 16)
  return `${(n >> 16) & 255} ${(n >> 8) & 255} ${n & 255}`
}
