import {
  createContext,
  useCallback,
  useContext,
  useEffect,
  useMemo,
  useState,
  useSyncExternalStore,
  type ReactNode,
} from "react"
import {
  BUILTIN_THEMES,
  DEFAULT_THEME_IDS,
  normalizeCustomThemes,
  parseCustomTheme,
  resolveTheme,
  themeCssVars,
  THEME_CACHE_VERSION,
  type CustomTheme,
  type ResolvedTheme,
  type ThemeKind,
} from "@/lib/theme/theme"

export type ThemeMode = "light" | "dark" | "system"

/*
 * Everything here lives in this browser's storage: the relay keeps no
 * per-person preferences. public/theme-init.js reads the same keys to paint
 * the right palette before the app loads.
 */
const KEYS = {
  mode: "rctl.theme",
  light: "rctl.theme.light",
  dark: "rctl.theme.dark",
  custom: "rctl.theme.custom",
  cache: "rctl.theme.cache",
  effects: "rctl.effects",
  /** The console before this design system: "dark" or "warm" (light). */
  legacy: "rctl-theme",
}
const QUERY = "(prefers-color-scheme: dark)"

type ThemeState = {
  /** light / dark / system */
  theme: ThemeMode
  setTheme: (mode: ThemeMode) => void
  resolved: ThemeKind
  /** Theme ids chosen for each kind. */
  selection: Record<ThemeKind, string>
  selectTheme: (kind: ThemeKind, id: string) => void
  themes: ResolvedTheme[]
  active: ResolvedTheme
  /** This browser's own themes, as saved. */
  custom: CustomTheme[]
  setCustomThemes: (themes: CustomTheme[]) => void
  effects: boolean
  setEffects: (on: boolean) => void
}

const ThemeContext = createContext<ThemeState | null>(null)

function read(key: string): string | null {
  try {
    return localStorage.getItem(key)
  } catch {
    return null
  }
}
function write(key: string, value: string) {
  try {
    localStorage.setItem(key, value)
  } catch {
    /* storage unavailable */
  }
}

/** A fresh browser opens on the light theme (Frost). */
function initialMode(): ThemeMode {
  const v = read(KEYS.mode)
  if (v === "light" || v === "dark" || v === "system") return v
  return read(KEYS.legacy) === "dark" ? "dark" : "light"
}

function readCustom(): CustomTheme[] {
  try {
    const cached = JSON.parse(read(KEYS.custom) ?? "[]")
    // Local storage is untrusted: keep only themes that validate.
    return Array.isArray(cached)
      ? normalizeCustomThemes(
          cached.flatMap((t) => {
            const parsed = parseCustomTheme(t)
            return parsed && typeof t?.id === "string"
              ? [{ ...parsed, id: t.id }]
              : []
          })
        )
      : []
  } catch {
    return []
  }
}

function subscribeSystem(onChange: () => void) {
  const media = window.matchMedia(QUERY)
  media.addEventListener("change", onChange)
  return () => media.removeEventListener("change", onChange)
}

function matchesApplied(theme: ResolvedTheme): boolean {
  const root = document.documentElement
  const isDark = theme.kind === "dark"
  if (root.classList.contains("dark") !== isDark) return false
  if (root.classList.contains("light") === isDark) return false
  for (const [name, value] of Object.entries(themeCssVars(theme.tokens))) {
    if (root.style.getPropertyValue(name).trim() !== value) return false
  }
  for (const meta of document.querySelectorAll('meta[name="theme-color"]')) {
    const expected =
      meta.getAttribute("data-tone") === "chrome"
        ? theme.tokens.background
        : theme.tokens.surface
    if (meta.getAttribute("content") !== expected) return false
  }
  return true
}

function apply(theme: ResolvedTheme) {
  if (matchesApplied(theme)) return
  const root = document.documentElement
  root.classList.add("theme-switching")
  root.classList.toggle("dark", theme.kind === "dark")
  root.classList.toggle("light", theme.kind === "light")
  for (const [name, value] of Object.entries(themeCssVars(theme.tokens)))
    root.style.setProperty(name, value)
  // The browser's bar: the page's tone on a phone, the background around
  // the inset page on desktop (index.html).
  for (const meta of document.querySelectorAll('meta[name="theme-color"]'))
    meta.setAttribute(
      "content",
      meta.getAttribute("data-tone") === "chrome"
        ? theme.tokens.background
        : theme.tokens.surface
    )
  requestAnimationFrame(() =>
    requestAnimationFrame(() => root.classList.remove("theme-switching"))
  )
}

export function ThemeProvider({ children }: { children: ReactNode }) {
  const [mode, setMode] = useState<ThemeMode>(initialMode)
  const [selection, setSelection] = useState<Record<ThemeKind, string>>(() => ({
    light: read(KEYS.light) ?? DEFAULT_THEME_IDS.light,
    dark: read(KEYS.dark) ?? DEFAULT_THEME_IDS.dark,
  }))
  const [custom, setCustom] = useState<CustomTheme[]>(readCustom)
  const [effects, setEffectsState] = useState(
    () => read(KEYS.effects) !== "off"
  )
  const systemDark = useSyncExternalStore(
    subscribeSystem,
    () => window.matchMedia(QUERY).matches,
    () => false
  )
  const resolvedKind: ThemeKind =
    mode === "system" ? (systemDark ? "dark" : "light") : mode

  const themes = useMemo(
    () => [...BUILTIN_THEMES.map(resolveTheme), ...custom.map(resolveTheme)],
    [custom]
  )
  const pick = useCallback(
    (kind: ThemeKind) =>
      themes.find((t) => t.id === selection[kind] && t.kind === kind) ??
      themes.find((t) => t.id === DEFAULT_THEME_IDS[kind])!,
    [themes, selection]
  )
  const active = pick(resolvedKind)

  const setCustomThemes = useCallback((next: CustomTheme[]) => {
    const normalized = normalizeCustomThemes(next)
    write(KEYS.custom, JSON.stringify(normalized))
    setCustom((prev) =>
      JSON.stringify(prev) === JSON.stringify(normalized) ? prev : normalized
    )
  }, [])

  useEffect(() => {
    apply(active)
    // Both resolved palettes, so theme-init.js can paint the right one
    // before React loads.
    const serialized = JSON.stringify({
      v: THEME_CACHE_VERSION,
      light: { kind: "light", vars: themeCssVars(pick("light").tokens) },
      dark: { kind: "dark", vars: themeCssVars(pick("dark").tokens) },
    })
    if (read(KEYS.cache) !== serialized) write(KEYS.cache, serialized)
  }, [active, pick])

  const value = useMemo<ThemeState>(
    () => ({
      theme: mode,
      setTheme: (next) => {
        write(KEYS.mode, next)
        setMode(next)
      },
      resolved: resolvedKind,
      selection,
      selectTheme: (kind, id) => {
        write(kind === "light" ? KEYS.light : KEYS.dark, id)
        setSelection((s) => ({ ...s, [kind]: id }))
      },
      themes,
      active,
      custom,
      setCustomThemes,
      effects,
      setEffects: (on) => {
        write(KEYS.effects, on ? "on" : "off")
        setEffectsState(on)
      },
    }),
    [mode, resolvedKind, selection, themes, active, custom, setCustomThemes, effects]
  )

  return <ThemeContext.Provider value={value}>{children}</ThemeContext.Provider>
}

export function useTheme(): ThemeState {
  const ctx = useContext(ThemeContext)
  if (!ctx) throw new Error("useTheme must be used inside ThemeProvider")
  return ctx
}
