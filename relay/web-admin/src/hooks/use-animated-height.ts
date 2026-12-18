import { useCallback } from "react"

/**
 * Glides a dialog from one height to the next instead of snapping.
 *
 * The dialog always keeps its natural height (height: auto under its
 * max-height); nothing here ever pins a size, so it can never end up shorter
 * than what it holds. When the content changes size, a Web Animation plays
 * the height from what is on screen to the new natural height and then
 * lets go. It starts in the ResizeObserver callback, after layout and
 * before paint, so the new size never shows for a frame first; a change
 * mid-flight starts again from wherever the dialog is.
 *
 * Opening never plays a resize: until the dialog's own open animation ends,
 * changes (a web font, data that arrives quickly) apply at once. Layout
 * sizes are read with offsetHeight and computed styles, which the opening
 * zoom does not scale. `prefers-reduced-motion` turns the motion off.
 */
export function useAnimatedHeight<T extends HTMLElement>(
  duration = 220,
  easing = "cubic-bezier(0.32, 0.72, 0, 1)"
) {
  return useCallback(
    (el: T | null) => {
      if (!el) return
      const motion = matchMedia("(prefers-reduced-motion: reduce)")
      let height = 0
      let glide: Animation | null = null
      // Glides play only while the dialog is open and settled: not during
      // its entrance, and never while it leaves (Base UI waits for every
      // animation on the popup before unmounting it, so a glide would
      // outlast the exit fade and bring the popup back for a moment).
      let opening = true
      let closing = false
      let fallback = 0
      const opened = () => {
        if (!opening) return
        opening = false
        clearTimeout(fallback)
        height = el.offsetHeight
      }
      const enter = () => {
        opening = true
        clearTimeout(fallback)
        fallback = window.setTimeout(opened, 400)
      }
      enter()
      const onAnimationEnd = (event: AnimationEvent) => {
        if (event.target === el && !closing) opened()
      }

      const body = () =>
        el.querySelector<HTMLElement>("[data-slot=dialog-body]")
      const settle = () => {
        glide = null
        const scroller = body()
        if (scroller) scroller.style.overflowY = ""
      }
      const stop = () => {
        const running = glide
        glide = null
        running?.cancel()
        settle()
      }
      const update = () => {
        // Bail before reading layout (offsetHeight) while opening, leaving, or
        // with reduced motion so dialog entrance/exit never forces layout.
        const leaving = closing || el.hasAttribute("data-closed")
        if (opening || leaving || motion.matches) {
          if (glide) stop()
          else settle()
          return
        }
        // What is on screen now: the glide's current frame, if one is on.
        let from = height
        if (glide) {
          from = Number.parseFloat(getComputedStyle(el).height) || height
          stop()
        }
        const to = el.offsetHeight
        height = to
        if (Math.abs(to - from) < 1) {
          settle()
          return
        }
        // While the box is between sizes its content is too, so the body
        // would show a scrollbar for a moment; it scrolls again after. A
        // body that scrolls at its new size keeps its scrollbar, so hiding
        // it never changes the width the content wraps to.
        const scroller = body()
        if (scroller && scroller.scrollHeight <= scroller.clientHeight + 1)
          scroller.style.overflowY = "hidden"
        const animation = el.animate(
          [{ height: `${from}px` }, { height: `${to}px` }],
          { duration, easing }
        )
        glide = animation
        animation.onfinish = () => {
          if (glide === animation) settle()
        }
      }

      // The dialog's own size is what moves, so watch what it holds: the
      // header and every block in the scrolling body.
      const resize = new ResizeObserver(update)
      let watched: Element[] = []
      let observedScroller: HTMLElement | null = null
      // A block taken away resizes nothing that is still watched. Observe only
      // direct children of the dialog and its scrolling body (not the whole
      // subtree) so inner input/picker mutations never wake this observer.
      const content = new MutationObserver(() => {
        if (watch()) update()
      })
      const observeContent = (scroller: HTMLElement | null) => {
        if (scroller === observedScroller) return
        content.disconnect()
        content.observe(el, { childList: true })
        if (scroller && scroller !== el)
          content.observe(scroller, { childList: true })
        observedScroller = scroller
      }
      const watch = () => {
        const scroller = body()
        observeContent(scroller)
        const next = [
          ...el.querySelectorAll(":scope > [data-slot=dialog-header]"),
          ...(scroller?.children ?? []),
        ]
        if (
          next.length === watched.length &&
          next.every((node, i) => node === watched[i])
        )
          return false
        resize.disconnect()
        for (const node of next) resize.observe(node)
        watched = next
        return true
      }
      // Leaving drops any glide at once; coming back (reopened before the
      // exit finished) is an entrance again.
      const state = new MutationObserver(() => {
        const closed = el.hasAttribute("data-closed")
        if (closed && !closing) {
          closing = true
          stop()
        } else if (!closed && closing) {
          closing = false
          enter()
        }
      })
      // A window resized moves the max-height, which no watched block
      // reports: start the next glide from the size the dialog has now.
      const rebase = () => {
        stop()
        height = el.offsetHeight
      }
      content.observe(el, { childList: true })
      watch()
      state.observe(el, { attributes: true, attributeFilter: ["data-closed"] })
      el.addEventListener("animationend", onAnimationEnd)
      window.addEventListener("resize", rebase)
      return () => {
        clearTimeout(fallback)
        el.removeEventListener("animationend", onAnimationEnd)
        window.removeEventListener("resize", rebase)
        resize.disconnect()
        content.disconnect()
        state.disconnect()
        stop()
      }
    },
    [duration, easing]
  )
}
