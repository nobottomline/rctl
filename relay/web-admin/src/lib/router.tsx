import {
  useCallback,
  useSyncExternalStore,
  type ComponentProps,
  type MouseEvent,
} from "react"

/*
 * Path routing under the admin base (/admin/). The relay serves index.html
 * for any /admin/* path it has no file for, so every page has a real URL
 * that survives a reload. A handful of pages do not need a router library:
 * this is the history API, one store, and links that stay plain anchors
 * (middle click and ⌘-click still open a new tab).
 */

export type Page =
  | "overview"
  | "devices"
  | "controllers"
  | "guests"
  | "activity"
  | "enroll"
  | "settings"

export type SettingsSection = "appearance" | "relay" | "updates" | "sessions"

export type Route = {
  page: Page
  /** The settings section, when one is chosen. */
  section?: SettingsSection
}

const BASE = import.meta.env.BASE_URL.replace(/\/$/, "")
const PAGES = new Set<Page>([
  "overview",
  "devices",
  "controllers",
  "guests",
  "activity",
  "enroll",
  "settings",
])
const SECTIONS = new Set<SettingsSection>([
  "appearance",
  "relay",
  "updates",
  "sessions",
])

function parse(pathname: string): Route | null {
  const rest = pathname.startsWith(BASE) ? pathname.slice(BASE.length) : pathname
  const [first = "", second = ""] = rest.split("/").filter(Boolean)
  if (!first) return { page: "overview" }
  if (!PAGES.has(first as Page) || first === "overview") return null
  const page = first as Page
  if (page === "settings" && SECTIONS.has(second as SettingsSection))
    return { page, section: second as SettingsSection }
  if (second) return null
  return { page }
}

/** The URL of a route, base included. */
export function href(route: Route): string {
  if (route.page === "overview") return `${BASE}/`
  return `${BASE}/${route.page}${route.section ? `/${route.section}` : ""}`
}

const listeners = new Set<() => void>()
let current = window.location.pathname

function emit() {
  if (window.location.pathname === current) return
  current = window.location.pathname
  for (const listener of listeners) listener()
}

window.addEventListener("popstate", emit)

function subscribe(listener: () => void) {
  listeners.add(listener)
  return () => listeners.delete(listener)
}

export function navigate(to: Route, { replace = false } = {}) {
  const url = href(to)
  if (url === window.location.pathname) return
  if (replace) window.history.replaceState(null, "", url)
  else window.history.pushState(null, "", url)
  emit()
  // A new page starts at its top; Back restores the browser's own place.
  if (!replace) window.scrollTo({ top: 0 })
}

/** The route on screen. An unknown path reads as the overview. */
export function useRoute(): Route {
  const path = useSyncExternalStore(subscribe, () => current)
  return parse(path) ?? { page: "overview" }
}

/** Whether the address names a page this console has. */
export function isKnownPath(pathname = window.location.pathname) {
  return parse(pathname) !== null
}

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
