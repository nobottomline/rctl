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

/**
 * The presses the stage guard is swallowing (components/StageLayout): the
 * guard stays up until each has ended, so no part of the press that closed
 * an overlay reaches the device. It must never stay up for good: only a
 * press whose pointer the guard captured is tracked (its end is then
 * certain to be seen), and the caller ends presses from window-level
 * pointerup/pointercancel and clears them all when the window loses focus.
 * Ids left over anyway are dropped by the next press when nothing is open.
 */
export class SwallowedPresses {
  private ids = new Set<number>()
  private onChange: (swallowing: boolean) => void

  constructor(onChange: (swallowing: boolean) => void) {
    this.onChange = onChange
  }

  get swallowing() {
    return this.ids.size > 0
  }

  /** A press on the guard; `captured`: the guard holds its pointer; `overlayOpen`: something was open. */
  press(id: number, captured: boolean, overlayOpen: boolean) {
    if (!overlayOpen) this.ids.clear()
    if (captured) this.ids.add(id)
    this.onChange(this.swallowing)
  }

  end(id: number) {
    if (this.ids.delete(id)) this.onChange(this.swallowing)
  }

  clear() {
    if (!this.ids.size) return
    this.ids.clear()
    this.onChange(false)
  }
}

export function subscribeOverlays(listener: () => void) {
  listeners.add(listener)
  return () => {
    listeners.delete(listener)
  }
}
