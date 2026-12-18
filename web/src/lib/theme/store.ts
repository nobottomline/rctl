import { useSyncExternalStore } from 'react'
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
} from './theme'

// The theme lives in this browser's storage under the same keys as the relay
// admin. On a relay the control page shares the admin's origin, so a theme
// picked in either one applies to both; on a direct LAN connection the device
// origin keeps its own choice. The video stage stays black whatever the theme:
// only the chrome (control center, sheets, menus, toasts) follows it.
//
// A plain external store rather than a React context: the owner client and
// the guest client are separate roots, and the theme must apply before the
// first render (main.tsx) without a provider.
export type ThemeMode = 'light' | 'dark' | 'system'

const KEYS = {
  mode: 'rctl.theme',
  light: 'rctl.theme.light',
  dark: 'rctl.theme.dark',
  custom: 'rctl.theme.custom',
  /** Resolved palettes the admin's pre-paint script reads (public/theme-init.js). */
  cache: 'rctl.theme.cache',
}
const QUERY = '(prefers-color-scheme: dark)'

export type ThemeSnapshot = {
  mode: ThemeMode
  resolved: ThemeKind
  selection: Record<ThemeKind, string>
  themes: ResolvedTheme[]
  active: ResolvedTheme
  custom: CustomTheme[]
}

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
    /* storage unavailable: the choice lasts for this page only */
  }
}

/**
 * A fresh browser opens on the light theme (Frost). The control client before
 * this design system stored 'rctl-control-theme', but it wrote 'dark' on every
 * load whether or not anyone chose it, so that key says nothing about the
 * person's preference and is deliberately ignored: existing clients start on
 * Frost too.
 */
function readMode(): ThemeMode {
  const value = read(KEYS.mode)
  return value === 'light' || value === 'dark' || value === 'system' ? value : 'light'
}

function readCustom(): CustomTheme[] {
  try {
    const cached: unknown = JSON.parse(read(KEYS.custom) ?? '[]')
    // Storage is untrusted (and shared with the admin): keep only valid themes.
    return Array.isArray(cached)
      ? normalizeCustomThemes(cached.flatMap((item: unknown) => {
          const parsed = parseCustomTheme(item)
          const id = (item as { id?: unknown } | null)?.id
          return parsed && typeof id === 'string' ? [{ ...parsed, id }] : []
        }))
      : []
  } catch {
    return []
  }
}

function systemDark(): boolean {
  try {
    return window.matchMedia(QUERY).matches
  } catch {
    return false
  }
}

function compute(): ThemeSnapshot {
  const mode = readMode()
  const custom = readCustom()
  const selection: Record<ThemeKind, string> = {
    light: read(KEYS.light) ?? DEFAULT_THEME_IDS.light,
    dark: read(KEYS.dark) ?? DEFAULT_THEME_IDS.dark,
  }
  const themes = [...BUILTIN_THEMES.map(resolveTheme), ...custom.map(resolveTheme)]
  const resolved: ThemeKind = mode === 'system' ? (systemDark() ? 'dark' : 'light') : mode
  const active =
    themes.find((theme) => theme.id === selection[resolved] && theme.kind === resolved) ??
    themes.find((theme) => theme.id === DEFAULT_THEME_IDS[resolved])!
  return { mode, resolved, selection, themes, active, custom }
}

let snapshot: ThemeSnapshot | null = null
const listeners = new Set<() => void>()

function apply(theme: ResolvedTheme) {
  const root = document.documentElement
  root.classList.add('theme-switching')
  root.classList.toggle('dark', theme.kind === 'dark')
  root.classList.toggle('light', theme.kind === 'light')
  root.style.colorScheme = theme.kind
  for (const [name, value] of Object.entries(themeCssVars(theme.tokens))) root.style.setProperty(name, value)
  // Transitions stay off for the switch itself, so nothing animates through
  // in-between colors.
  requestAnimationFrame(() => requestAnimationFrame(() => root.classList.remove('theme-switching')))
}

function refresh() {
  const next = compute()
  const changed = !snapshot || JSON.stringify(next) !== JSON.stringify(snapshot)
  if (!changed) return
  const previous = snapshot
  snapshot = next
  if (!previous || JSON.stringify(previous.active) !== JSON.stringify(next.active)) apply(next.active)
  // Keep the admin's pre-paint cache current, so a theme picked here does not
  // flash the old palette the next time the admin opens on this origin.
  const pick = (kind: ThemeKind) => next.themes.find((t) => t.id === next.selection[kind] && t.kind === kind) ??
    next.themes.find((t) => t.id === DEFAULT_THEME_IDS[kind])!
  const cache = JSON.stringify({
    v: THEME_CACHE_VERSION,
    light: { kind: 'light', vars: themeCssVars(pick('light').tokens) },
    dark: { kind: 'dark', vars: themeCssVars(pick('dark').tokens) },
  })
  if (read(KEYS.cache) !== cache) write(KEYS.cache, cache)
  for (const listener of listeners) listener()
}

let watching = false
function watch() {
  if (watching) return
  watching = true
  try {
    window.matchMedia(QUERY).addEventListener('change', refresh)
  } catch {
    /* no media queries: system mode resolves once */
  }
  // Another tab (or the admin on the same relay origin) changed the theme.
  window.addEventListener('storage', (event) => {
    if (event.key === null || event.key.startsWith('rctl.theme')) refresh()
  })
}

/** Applies the saved theme. Call once before the first render. */
export function initTheme() {
  watch()
  refresh()
}

export function getTheme(): ThemeSnapshot {
  if (!snapshot) refresh()
  return snapshot!
}

function subscribe(listener: () => void) {
  watch()
  listeners.add(listener)
  return () => listeners.delete(listener)
}

export function useTheme(): ThemeSnapshot {
  return useSyncExternalStore(subscribe, getTheme, getTheme)
}

export function setThemeMode(mode: ThemeMode) {
  write(KEYS.mode, mode)
  refresh()
}

/** Picks the theme used for one kind (light or dark). */
export function selectTheme(kind: ThemeKind, id: string) {
  write(kind === 'light' ? KEYS.light : KEYS.dark, id)
  refresh()
}

export function setCustomThemes(themes: CustomTheme[]) {
  write(KEYS.custom, JSON.stringify(normalizeCustomThemes(themes)))
  refresh()
}
