import { useSyncExternalStore } from "react"

/**
 * The desktop layout (sidebar, inset page): a window regular in both width
 * and height. A phone on its side is wide but short, so it keeps the phone
 * layout and its tab bar, as native iPhone apps do; rotating it then never
 * swaps the whole layout mid-rotation, which iOS home-screen apps answer by
 * leaving fixed bars at stale positions. Matches the `md` variant in
 * src/index.css; keep the two in step.
 */
export const DESKTOP_QUERY = "(min-width: 48rem) and (min-height: 30rem)"

function subscribe(onChange: () => void) {
  const mql = window.matchMedia(DESKTOP_QUERY)
  mql.addEventListener("change", onChange)
  return () => mql.removeEventListener("change", onChange)
}

/** True outside the desktop layout (DESKTOP_QUERY). */
export function useIsMobile(): boolean {
  return useSyncExternalStore(
    subscribe,
    () => !window.matchMedia(DESKTOP_QUERY).matches,
    () => false
  )
}
