import {
  defaultRangeExtractor,
  useWindowVirtualizer,
  type Range,
} from "@tanstack/react-virtual"
import { useCallback, useEffect, useLayoutEffect, useState } from "react"

/**
 * A list rendered virtually against the window's scroll: only the rows on
 * screen are in the DOM, however long it is. Attach `ref` to the list and
 * offset each row by `item.start - margin`.
 */
export function useWindowList(options: {
  count: number
  estimateSize: (index: number) => number
  /** What a row stands for (an id), so rows keep their DOM when others move. */
  getItemKey: (index: number) => string
  /**
   * One row that stays in the DOM wherever the window stands: a row
   * something outside the list points at (a row opened by a link), which
   * has to be there to be pointed at even before the list is scrolled to it.
   */
  pin?: number | null
  overscan?: number
}) {
  // Where the list starts on the page, measured on mount, on layout or width
  // changes, and when the list count changes. Because `measure()` guards
  // `prev === next`, pure self-resizes of the virtualized container bail out
  // without re-rendering or looping.
  const [margin, setMargin] = useState(0)
  const [element, ref] = useState<HTMLDivElement | null>(null)
  useLayoutEffect(() => {
    if (!element) return
    let frame = 0
    const measure = () => {
      frame = 0
      const next = Math.round(
        element.getBoundingClientRect().top + window.scrollY
      )
      setMargin((prev) => (prev === next ? prev : next))
    }
    const schedule = () => {
      if (!frame) frame = requestAnimationFrame(measure)
    }
    measure()
    // Do not observe `element` itself: scrolling measures rows and changes
    // the virtualizer's total height, which would trigger forced layout on
    // every scroll frame.
    const observer = new ResizeObserver(schedule)
    observer.observe(document.body)
    // Under min-h-svh, body height can stay floored at 100svh while content
    // above a short list grows inside <main>; observe the page wrapper too.
    const pageRoot = element.closest("main")?.firstElementChild
    if (pageRoot && pageRoot !== element && pageRoot !== document.body)
      observer.observe(pageRoot)
    window.addEventListener("resize", schedule)
    return () => {
      if (frame) cancelAnimationFrame(frame)
      observer.disconnect()
      window.removeEventListener("resize", schedule)
    }
  }, [element])
  useEffect(() => {
    if (!element) return
    const frame = requestAnimationFrame(() =>
      setMargin((prev) => {
        const next = Math.round(
          element.getBoundingClientRect().top + window.scrollY
        )
        return prev === next ? prev : next
      })
    )
    return () => cancelAnimationFrame(frame)
  }, [element, options.count])
  const pin = options.pin
  const rangeExtractor = useCallback(
    (range: Range) => {
      const rows = defaultRangeExtractor(range)
      if (pin == null || pin < 0 || pin >= range.count || rows.includes(pin))
        return rows
      return [...rows, pin].sort((a, b) => a - b)
    },
    [pin]
  )
  const virtual = useWindowVirtualizer({
    count: options.count,
    estimateSize: options.estimateSize,
    getItemKey: options.getItemKey,
    overscan: options.overscan ?? 5,
    scrollMargin: margin,
    rangeExtractor,
  })
  return { virtual, margin, ref }
}
