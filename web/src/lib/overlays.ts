// Every open flyout, menu and popover, wherever it lives (the rail, a panel,
// the theme picker). While any is open the stage is guarded: the next press
// on the device screen only closes them and never reaches the device
// (components/StageLayout). Each overlay registers while it is open, with
// the way to close it, so the guard follows what is actually open instead of
// a copy of that state: an overlay that unmounts (its action left the rail,
// its menu went away) releases the guard with it. React bindings live in
// hooks/useOverlay.

const open = new Map<symbol, () => void>()
const listeners = new Set<() => void>()
const notify = () => listeners.forEach((listener) => listener())
let stagePressAt = -Infinity

/** Marks an overlay open until the returned release is called (idempotent). */
export function holdOverlay(close: () => void): () => void {
  const token = Symbol('overlay')
  open.set(token, close)
  notify()
  return () => {
    if (open.delete(token)) notify()
  }
}

/** How many overlays are open. */
export const openOverlays = () => open.size

/**
 * Closes every open overlay: a press on the guarded stage, mouse capture.
 * `fromStage`: the press was on the device screen, so focus stays there.
 */
export function closeOverlays(fromStage = false) {
  if (fromStage) stagePressAt = performance.now()
  for (const [token, close] of [...open]) {
    open.delete(token)
    close()
  }
  notify()
}

/** True for a moment after a press on the stage closed the overlays. */
export const closedFromStage = () => performance.now() - stagePressAt < 1000

export function subscribeOverlays(listener: () => void) {
  listeners.add(listener)
  return () => {
    listeners.delete(listener)
  }
}
