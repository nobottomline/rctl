import {
  useCallback,
  useSyncExternalStore,
  type ComponentProps,
  type MouseEvent,
} from "react"

/*
 * Path routing under the admin base (/admin/). The relay serves index.html
 * for any /admin/* path it has no file for, so every page and every opened
 * record has a real URL that survives a reload. A handful of pages do not
 * need a router library: this is the history API, one store, and links that
 * stay plain anchors (middle click and ⌘-click still open a new tab).
 *
 *   /admin/                     overview
 *   /admin/?device=<id>         overview with a device's inspector open
 *   /admin/devices[/<id>]       devices, optionally one open in the inspector
 *   /admin/controllers[/<id>]
 *   /admin/guests[/<id>]
 *   /admin/activity[/<id>]      an audit entry by its numeric id
 *
 * Settings and Add device are dialogs over whatever page is open, not pages.
 * Navigating to them opens the dialog and leaves the address alone; the old
 * /admin/settings/<section> and /admin/enroll addresses still work and land
 * on the overview with the dialog open.
 */

/** The places in the tab bar, in its order. */
export type Page = "overview" | "devices" | "controllers" | "guests" | "activity"

export type SettingsSection = "appearance" | "relay" | "updates" | "sessions"

export type Route = {
  page: Page
  /**
   * The record open in the inspector: an id on a list page, a device id on
   * the overview.
   */
  id?: string
}

/** Where a navigation may go: a page, or one of the two dialogs. */
export type Destination =
  | Route
  | { page: "settings"; section?: SettingsSection }
  | { page: "enroll" }

const BASE = import.meta.env.BASE_URL.replace(/\/$/, "")
export const PAGES: readonly Page[] = ["overview", "devices", "controllers", "guests", "activity"]
const LIST_PAGES = new Set<string>(["devices", "controllers", "guests", "activity"])
const SECTIONS = new Set<string>(["appearance", "relay", "updates", "sessions"])

type Parsed =
  | { kind: "route"; route: Route }
  | { kind: "settings"; section?: SettingsSection }
  | { kind: "enroll" }

function parse(pathname: string, search: string): Parsed | null {
  const rest = pathname.startsWith(BASE) ? pathname.slice(BASE.length) : pathname
  const parts = rest.split("/").filter(Boolean).map(safeDecode)
  const [first = "", second = "", third] = parts
  if (third !== undefined) return null
  if (!first) {
    const device = new URLSearchParams(search).get("device")
    return { kind: "route", route: device ? { page: "overview", id: device } : { page: "overview" } }
  }
  if (first === "settings") {
    if (second && !SECTIONS.has(second)) return null
    return { kind: "settings", section: (second || undefined) as SettingsSection | undefined }
  }
  if (first === "enroll") return second ? null : { kind: "enroll" }
  if (!LIST_PAGES.has(first)) return null
  return { kind: "route", route: second ? { page: first as Page, id: second } : { page: first as Page } }
}

function safeDecode(part: string) {
  try {
    return decodeURIComponent(part)
  } catch {
    return part
  }
}

/** The URL of a route, base included. */
export function href(route: Route): string {
  if (route.page === "overview")
    return route.id ? `${BASE}/?device=${encodeURIComponent(route.id)}` : `${BASE}/`
  return `${BASE}/${route.page}${route.id ? `/${encodeURIComponent(route.id)}` : ""}`
}

// ── Store ───────────────────────────────────────────────────────────────────

type Overlay = { settings: SettingsSection | null; enroll: boolean }

const listeners = new Set<() => void>()
const location = () => window.location.pathname + window.location.search
let currentUrl = location()
let currentRoute: Route = { page: "overview" }
let overlay: Overlay = { settings: null, enroll: false }

const sameRoute = (a: Route, b: Route) => a.page === b.page && (a.id ?? "") === (b.id ?? "")

function notify() {
  for (const listener of listeners) listener()
}

/** Reads the address; legacy dialog addresses are rewritten to the overview. */
function sync() {
  currentUrl = location()
  const parsed = parse(window.location.pathname, window.location.search)
  if (!parsed) {
    currentRoute = { page: "overview" }
    window.history.replaceState(null, "", href(currentRoute))
    currentUrl = location()
  } else if (parsed.kind === "route") {
    if (!sameRoute(parsed.route, currentRoute)) currentRoute = parsed.route
  } else {
    currentRoute = { page: "overview" }
    window.history.replaceState(null, "", href(currentRoute))
    currentUrl = location()
    overlay =
      parsed.kind === "settings"
        ? { settings: parsed.section ?? "appearance", enroll: false }
        : { settings: null, enroll: true }
  }
}

sync()

window.addEventListener("popstate", () => {
  if (location() === currentUrl) return
  sync()
  notify()
})

function subscribe(listener: () => void) {
  listeners.add(listener)
  return () => listeners.delete(listener)
}

/** History entries an inspector pushed, so closing it can step back. */
type EntryState = { inspector?: true } | null

export function navigate(to: Destination, { replace = false } = {}) {
  if (to.page === "settings") return openSettings(to.section ?? "appearance")
  if (to.page === "enroll") return openAddDevice()
  const url = href(to)
  if (url === location()) return
  const samePage = to.page === currentRoute.page
  // Opening a record on the page already shown is an inspector step: Back
  // closes it again, and closing it steps back instead of adding an entry.
  const state: EntryState = samePage && to.id && !currentRoute.id ? { inspector: true } : null
  if (replace) window.history.replaceState(window.history.state as EntryState, "", url)
  else window.history.pushState(state, "", url)
  const pageChanged = !samePage
  sync()
  notify()
  // A new page starts at its top; Back restores the browser's own place.
  // Opening or closing a record keeps the list where it is.
  if (pageChanged && !replace) window.scrollTo({ top: 0 })
}

/**
 * Closes the inspector on the current page. When the open record pushed its
 * own history entry, this steps back over it, so Back never reopens it.
 */
export function closeRecord() {
  if (!currentRoute.id) return
  const state = window.history.state as EntryState
  if (state?.inspector) window.history.back()
  else navigate({ page: currentRoute.page }, { replace: true })
}

/** The route on screen. */
export function useRoute(): Route {
  return useSyncExternalStore(subscribe, () => currentRoute)
}

/** The route now, outside React. */
export const currentRouteNow = () => currentRoute

// ── Dialog overlays ─────────────────────────────────────────────────────────

export function openSettings(section: SettingsSection = "appearance") {
  overlay = { settings: section, enroll: false }
  notify()
}

export function closeSettings() {
  if (overlay.settings === null) return
  overlay = { ...overlay, settings: null }
  notify()
}

export function openAddDevice() {
  overlay = { settings: null, enroll: true }
  notify()
}

export function closeAddDevice() {
  if (!overlay.enroll) return
  overlay = { ...overlay, enroll: false }
  notify()
}

/** Which dialog the address or a navigation asked for. */
export function useOverlay(): Overlay {
  return useSyncExternalStore(subscribe, () => overlay)
}

// ── Links ───────────────────────────────────────────────────────────────────

/**
 * A link to a route: a real anchor, so it can be opened in a new tab, that
 * navigates in place on a plain click.
 */
export function Link({
  to,
  onClick,
  replace,
  ...props
}: Omit<ComponentProps<"a">, "href"> & { to: Route; replace?: boolean }) {
  const handle = useCallback(
    (event: MouseEvent<HTMLAnchorElement>) => {
      onClick?.(event)
      if (
        event.defaultPrevented ||
        event.button !== 0 ||
        event.metaKey ||
        event.ctrlKey ||
        event.shiftKey ||
        event.altKey ||
        props.target
      )
        return
      event.preventDefault()
      navigate(to, { replace })
    },
    [onClick, to, replace, props.target]
  )
  return <a href={href(to)} onClick={handle} {...props} />
}
