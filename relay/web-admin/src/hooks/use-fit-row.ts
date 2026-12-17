import { useEffect, useLayoutEffect, useRef } from "react"

/** No figure goes below this; a longer one than this fits is cut instead. */
const SMALLEST_PX = 13

/**
 * Keeps a row of figures on one line each by lowering the size of all of
 * them together when one would not fit, as a long value in a narrow
 * column. One size for the row, so it reads as a row and not as figures of
 * assorted sizes, and the line keeps the height it has at the row's own
 * size, so nothing below it moves as the figures change.
 */
export function useFitRow<T extends HTMLElement>() {
  const ref = useRef<T>(null)
  // The figures as last fitted: the same elements with the same text fit
  // the same way, so a render that changed neither is not laid out again.
  const fitted = useRef<{ figures: HTMLElement[]; texts: string[] }>({
    figures: [],
    texts: [],
  })
  const lastWidth = useRef<number | null>(null)
  const fit = useRef((force: boolean) => {
    const row = ref.current
    if (!row) return
    const figures = [
      ...row.querySelectorAll<HTMLElement>('[data-slot="figure"]'),
    ]
    // Reading text does not lay the page out; measuring below does.
    const texts = figures.map((el) => el.textContent ?? "")
    const last = fitted.current
    if (
      !force &&
      figures.length === last.figures.length &&
      figures.every(
        (el, i) => el === last.figures[i] && texts[i] === last.texts[i]
      )
    )
      return
    fitted.current = { figures, texts }
    lastWidth.current = row.clientWidth
    if (!figures.length) return
    for (const el of figures) {
      if (el.style.fontSize) el.style.fontSize = ""
      if (el.style.height) el.style.height = ""
    }
    let ratio = 1
    let height = 0
    for (const el of figures) {
      height = Math.max(height, el.getBoundingClientRect().height)
      if (el.scrollWidth > el.clientWidth)
        ratio = Math.min(ratio, el.clientWidth / el.scrollWidth)
    }
    if (ratio === 1) return
    // Batch all style reads before writing to avoid per-element layout thrashing.
    const sizes = figures.map((el) => parseFloat(getComputedStyle(el).fontSize))
    for (let i = 0; i < figures.length; i++) {
      const el = figures[i]
      el.style.fontSize = `${Math.max(SMALLEST_PX, Math.floor(sizes[i] * ratio))}px`
      // The row's height is the one it has unshrunk: the page below stays.
      el.style.height = `${height}px`
    }
  })
  // After every render: the values may have changed.
  useLayoutEffect(() => {
    fit.current(false)
  })
  useEffect(() => {
    const row = ref.current
    if (!row) return
    let alive = true
    // A narrower or wider row fits the same text another way; skip the initial
    // observation when the width already matches what useLayoutEffect fitted.
    const observer = new ResizeObserver(() => {
      if (row.clientWidth === lastWidth.current) return
      fit.current(true)
    })
    observer.observe(row)
    // A web font that lands later changes the width of the same text.
    // Printing is left to the stylesheet: at "beforeprint" the page is
    // still laid out for the screen. (See index.css.)
    if (document.fonts && document.fonts.status !== "loaded") {
      void document.fonts.ready.then(() => {
        if (alive) fit.current(true)
      })
    }
    return () => {
      alive = false
      observer.disconnect()
    }
  }, [])
  return ref
}
