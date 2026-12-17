import {
  createContext,
  Fragment,
  useCallback,
  useContext,
  useLayoutEffect,
  useRef,
  useState,
  type ReactNode,
} from "react"

/*
 * How a modal (dialog, alert dialog, sheet, drawer) behaves while it leaves
 * and while the next one takes its place. Every root provides its `open`
 * prop; every content component wraps its children in `OverlayContent`, and
 * every backdrop takes `useScrimHandoff`.
 */

/**
 * The `open` to give a modal root. Base UI shows a root that is already
 * open on its first render at once, without its entrance, as it would
 * markup that was open when the page loaded. Ours mount from something a
 * person did: a form whose code has just arrived, the first ⌘K, a detail
 * sheet opened for the first time. So the first
 * render is closed and the open follows in the same task, before anything
 * is painted, and the modal comes in like every later opening. Mounting
 * a root closed and opening it a frame later is not enough on its own:
 * React can still commit the mount and the open together. An uncontrolled
 * root (`defaultOpen`) is left to Base UI; none of ours mounts open.
 */
export function useEnteringOpen(open: boolean | undefined) {
  const [held, setHeld] = useState(open === true)
  useLayoutEffect(() => {
    // The point is the second render: Base UI must see closed, then open.
    // eslint-disable-next-line react-hooks/set-state-in-effect
    if (held) setHeld(false)
  }, [held])
  return held ? false : open
}

/** The `open` prop of the nearest modal root; undefined when uncontrolled. */
const OverlayOpenContext = createContext<boolean | undefined>(undefined)

export function OverlayOpen({
  open,
  children,
}: {
  open: boolean | undefined
  children: ReactNode
}) {
  return <OverlayOpenContext value={open}>{children}</OverlayOpenContext>
}

/**
 * A modal's content as it was when it was last open. Content is often built
 * from the state that opens it (`open={row !== null}`, `{row && <Form />}`,
 * `key={String(open)}`), and that state is cleared as the modal starts to
 * close, so the leaving panel lost its title or form, or reset it, on its
 * first frame and faded out empty. While closed it shows what it showed.
 * Each opening starts afresh: Base UI unmounts the content once the modal
 * has gone, and one that reopens while still leaving gets new content too.
 */
export function OverlayContent({ children }: { children: ReactNode }) {
  const open = useContext(OverlayOpenContext)
  // Track the latest committed open children in a ref instead of calling
  // setState on every open render (which forced a double render per keystroke).
  const latestRef = useRef<ReactNode>(children)
  useLayoutEffect(() => {
    if (open !== false) latestRef.current = children
  })
  const [state, setState] = useState<{
    open: boolean | undefined
    opening: number
    kept: ReactNode
  }>({ open, opening: 0, kept: children })
  if (state.open !== open) {
    setState({
      open,
      opening:
        state.open === false && open === true
          ? state.opening + 1
          : state.opening,
      // eslint-disable-next-line react-hooks/refs -- capture last open children for exit fade
      kept: open === false ? latestRef.current : null,
    })
  }
  return (
    <Fragment key={state.opening}>
      {open === false ? state.kept : children}
    </Fragment>
  )
}

/** A backdrop that is fading out and has not been hidden yet. */
const LEAVING =
  "[data-scrim]:is([data-closed],[data-ending-style]):not([hidden])"

/**
 * Two scrims never stack. A modal that opens while another is still leaving
 * (a command in ⌘K opening a form) takes the dim over instead of fading in
 * over a fading one: the leaving scrim holds at full strength under its
 * fading popup until Base UI hides it, and the new one shows in that same
 * frame (`index.css`, `data-scrim-handoff`). Crossfading the two dipped the
 * dim by up to half, a brightening of the whole page that read as a flash.
 * Base UI renders no backdrop for a nested modal, so only top-level modals
 * meet here.
 */
export function useScrimHandoff() {
  return useCallback((scrim: HTMLElement | null) => {
    if (!scrim) return
    const take = () => {
      if (
        !scrim.isConnected ||
        scrim.matches("[data-closed],[data-ending-style]")
      )
        return
      const leaving = [
        ...document.querySelectorAll<HTMLElement>(LEAVING),
      ].filter((other) => other !== scrim)
      if (!leaving.length) return
      for (const other of leaving) {
        if (other.dataset.scrimHandoff === "out") continue
        other.dataset.scrimHandoff = "out"
        // Opened again before it had gone: it is an ordinary scrim again,
        // with its own fade when it next closes.
        const reopened = new MutationObserver(() => {
          if (other.matches("[data-closed],[data-ending-style]")) return
          delete other.dataset.scrimHandoff
          reopened.disconnect()
        })
        reopened.observe(other, {
          attributeFilter: ["data-open", "data-closed", "data-ending-style"],
        })
      }
      scrim.dataset.scrimHandoff = "in"
    }
    take()
    // The leaving modal may mark itself closed later in the same commit
    // (Base UI syncs `open` in a layout effect); still before any paint.
    queueMicrotask(take)
  }, [])
}
