/** The hold that is running, if any: a new one replaces it. */
let release: (() => void) | null = null

/**
 * Keeps a control that was just pressed where it is on screen while the
 * page changes around it: content that appears, goes or changes height
 * above it scrolls the page by as much, so the control stays under the
 * pointer and what changed is what moves.
 *
 * Browsers anchor the scroll position to whatever is near the top of the
 * viewport, not to what was pressed, and Safari re-anchors on its own when
 * content is replaced, so either can move the control by hundreds of
 * pixels. This follows the control itself instead.
 *
 * The hold lasts while the content settles (data may still be loading)
 * and ends as soon as the person scrolls, presses or types, when the page
 * cannot keep the control in place (it got too short), when the control
 * leaves the page, or after `ms`. Only for controls in the page's own
 * scroll, not inside a dialog or another scrolling box.
 */
export function keepInPlace(element: Element, ms = 8000) {
  release?.()
  const root = document.scrollingElement ?? document.documentElement
  const at = element.getBoundingClientRect().top
  let place = at + root.scrollTop
  let frame = 0
  let adjusted = false
  let settledSince = 0
  const stop = () => {
    cancelAnimationFrame(frame)
    clearTimeout(timer)
    for (const type of INPUT) removeEventListener(type, stop, LISTEN)
    if (release === stop) release = null
  }
  const hold = (now: number) => {
    if (!element.isConnected) return stop()
    const top = element.getBoundingClientRect().top
    const nextPlace = top + root.scrollTop
    if (Math.abs(nextPlace - place) >= 1) {
      // The content moved the control: scroll by as much.
      place = nextPlace
      root.scrollTop += top - at
      adjusted = true
      settledSince = 0
    } else if (Math.abs(top - at) >= 1) {
      // The page scrolled with the control where it was in it (scrolled
      // by hand, or held at its end): nothing left to hold.
      return stop()
    } else {
      if (settledSince === 0) settledSince = now
      else if (now - settledSince >= (adjusted ? 600 : 1_000)) return stop()
    }
    frame = requestAnimationFrame(hold)
  }
  const timer = setTimeout(stop, ms)
  for (const type of INPUT) addEventListener(type, stop, LISTEN)
  frame = requestAnimationFrame(hold)
  release = stop
}

/** What the person does that ends a hold. */
const INPUT = ["wheel", "touchstart", "pointerdown", "keydown"] as const
const LISTEN = { capture: true, passive: true } as const
