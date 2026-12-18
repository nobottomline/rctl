import {
  createContext,
  lazy,
  useCallback,
  Suspense,
  useContext,
  useEffect,
  useId,
  useLayoutEffect,
  useRef,
  useState,
  useSyncExternalStore,
  type ComponentType,
  type ReactNode,
} from "react"
import { XIcon } from "lucide-react"
import { Button } from "@/components/ui/button"
import { Skeleton } from "@/components/ui/skeleton"
import { rowFocusTarget } from "@/hooks/use-list-stepping"
import { modalOpen } from "@/lib/dialogs"
import { closeRecord, useRoute, type Page } from "@/lib/router"
import { cn } from "@/lib/utils"

/*
 * The inspector: one record (a device, a controller, a guest link, an
 * activity entry) beside the list it came from. It is not modal: the list
 * stays usable, ↑/↓ moves the selection, Esc closes it, and the address
 * names the record (/admin/devices/<id>), so a reload or a shared link
 * opens the same view.
 *
 * Where it goes depends on the room:
 *   dock    ≥ 1400 px  docked on the right, the page narrows beside it
 *   sheet   tablets and laptops   a right sheet over the page
 *   drawer  phones     a bottom drawer
 *
 * The shell renders the one InspectorHost. A page never renders the frame;
 * it only links rows to `{ page, id }` and registers what to draw for its
 * kind in src/inspectors.ts. That content draws itself with the pieces
 * below (InspectorHeader, InspectorBody, InspectorMissing, …).
 */

export type InspectorKind = "device" | "controller" | "guest" | "activity"

/** What a registered inspector content component receives. */
export type InspectorContentProps = {
  /** The record's id from the address. It may name a record that is gone. */
  id: string
  /** Closes the inspector (steps back when it opened one history entry). */
  onClose: () => void
}

export type InspectorContent = ComponentType<InspectorContentProps>

export type InspectorMode = "dock" | "sheet" | "drawer"

// ── Layout mode ─────────────────────────────────────────────────────────────

/** Wide enough to dock beside the list. */
export const DOCK_QUERY = "(min-width: 87.5rem) and (min-height: 30rem)"
/** The desktop layout; narrower (or a phone on its side) gets the drawer. */
const SHEET_QUERY = "(min-width: 48rem) and (min-height: 30rem)"

function subscribeMode(onChange: () => void) {
  const queries = [window.matchMedia(DOCK_QUERY), window.matchMedia(SHEET_QUERY)]
  for (const q of queries) q.addEventListener("change", onChange)
  return () => {
    for (const q of queries) q.removeEventListener("change", onChange)
  }
}

function readMode(): InspectorMode {
  if (window.matchMedia(DOCK_QUERY).matches) return "dock"
  if (window.matchMedia(SHEET_QUERY).matches) return "sheet"
  return "drawer"
}

/** How the inspector presents itself in this window. */
export function useInspectorMode(): InspectorMode {
  return useSyncExternalStore(subscribeMode, readMode, () => "sheet")
}

/**
 * Whether the page should leave room for a docked inspector: true from the
 * moment a record opens until the dock has slid away, so the page widens
 * once, together with the dock, and never twice.
 */
export function useDockedSpace(): boolean {
  const { id } = useRoute()
  const mode = useInspectorMode()
  return mode === "dock" && !!id
}

// ── Content pieces ──────────────────────────────────────────────────────────

type FrameContext = {
  mode: InspectorMode
  titleId: string
  onClose: () => void
  /** True once after a record opens from nothing: the title then takes focus. */
  consumeFocus: () => boolean
}
const Frame = createContext<FrameContext | null>(null)

function useFrame(): FrameContext {
  const ctx = useContext(Frame)
  if (!ctx) throw new Error("Inspector pieces render inside the InspectorHost")
  return ctx
}

/** Whether focus is in a field the person may be typing in. */
function typing(): boolean {
  const el = document.activeElement
  return el instanceof HTMLElement && (el.isContentEditable || /^(INPUT|TEXTAREA|SELECT)$/.test(el.tagName))
}

/**
 * The title's ref: takes focus when the inspector asked for it and the
 * content was not there yet (still loading). The request is used once; a
 * later render (the poll, a clock tick) never moves focus, and neither does
 * a title that arrives after the person started typing somewhere.
 */
function useTitleFocus() {
  const { consumeFocus } = useFrame()
  const ref = useRef<HTMLHeadingElement>(null)
  useEffect(() => {
    if (ref.current && consumeFocus() && !typing()) ref.current.focus({ preventScroll: true })
  })
  return ref
}

/**
 * The top of an inspector: an optional glyph, the title (one line, cut
 * short), a muted line under it, and the record's main actions. The close
 * button is part of it. Focus lands on the title when the inspector opens.
 */
export function InspectorHeader({
  title,
  subtitle,
  leading,
  actions,
}: {
  title: ReactNode
  subtitle?: ReactNode
  leading?: ReactNode
  /** Buttons for the record's main actions, under the title. */
  actions?: ReactNode
}) {
  const { titleId, onClose } = useFrame()
  const titleRef = useTitleFocus()
  const titleClass =
    "truncate text-[19px] leading-tight font-semibold tracking-[-0.02em] outline-none"
  return (
    <header className="relative px-5 pt-5 pb-4 md:px-6">
      <div className="flex min-w-0 items-center gap-3.5 pr-10">
        {leading}
        <div className="min-w-0 flex-1">
          <h2 ref={titleRef} id={titleId} tabIndex={-1} data-inspector-title className={titleClass}>
            {title}
          </h2>
          {subtitle && (
            <div className="mt-1 flex min-w-0 items-center gap-1.5 truncate text-[13px] text-muted-foreground">
              {subtitle}
            </div>
          )}
        </div>
      </div>
      {actions && <div className="mt-4 flex flex-wrap items-center gap-2">{actions}</div>}
      <Button
        variant="ghost"
        size="icon-sm"
        onClick={onClose}
        aria-label="Close"
        title="Close (Esc)"
        className="absolute top-4 right-4 text-muted-foreground hover:text-foreground md:right-5"
      >
        <XIcon />
      </Button>
    </header>
  )
}

/** The inspector's facts and sections, under the header. */
export function InspectorBody({ children, className }: { children: ReactNode; className?: string }) {
  return (
    <div className={cn("px-5 pb-[max(1.5rem,env(safe-area-inset-bottom))] md:px-6", className)}>
      {children}
    </div>
  )
}

/**
 * The record the address names is not there (deleted, or a link to
 * something long gone). Quiet, with the way out.
 */
export function InspectorMissing({
  title = "No longer enrolled",
  description = "It was removed from the relay. It may come back with a new enrollment.",
}: {
  title?: string
  description?: string
}) {
  const { titleId, onClose } = useFrame()
  const titleRef = useTitleFocus()
  const titleClass = "text-[15px] font-medium outline-none"
  return (
    <div className="flex flex-col items-start gap-1.5 px-5 pt-6 pb-8 md:px-6">
      <h2 ref={titleRef} id={titleId} tabIndex={-1} data-inspector-title className={titleClass}>
        {title}
      </h2>
      <p className="text-[13px] text-muted-foreground">{description}</p>
      <Button variant="secondary" size="sm" className="mt-3" onClick={onClose}>
        Close
      </Button>
    </div>
  )
}

/** Content still loading: the header's place and a few rows, at their heights. */
export function InspectorSkeleton() {
  return (
    <div className="flex flex-col gap-4 px-5 pt-6 md:px-6" aria-busy="true">
      <div className="flex items-center gap-3.5">
        <Skeleton className="size-11 rounded-xl" />
        <div className="flex flex-1 flex-col gap-2">
          <Skeleton className="h-5 w-2/3" />
          <Skeleton className="h-3.5 w-1/3" />
        </div>
      </div>
      <Skeleton className="mt-2 h-8 w-40 rounded-full" />
      <div className="mt-4 flex flex-col gap-2">
        {[0, 1, 2, 3, 4].map((i) => (
          <Skeleton key={i} className="h-9 rounded-lg" />
        ))}
      </div>
    </div>
  )
}

/** The current mode, for content that lays out differently in a drawer. */
export function useInspectorFrame(): { mode: InspectorMode } {
  return { mode: useFrame().mode }
}

// ── Host ────────────────────────────────────────────────────────────────────

// Phones only: the drawer's code is not loaded on a desktop.
const InspectorDrawer = lazy(() => import("./inspector-drawer").then((m) => ({ default: m.InspectorDrawer })))

/** Matches the dock/sheet slide in index.css (.inspector-panel). */
const SLIDE_MS = 420

/**
 * The single inspector of the console, rendered by the shell. `contents`
 * maps each page to the component that draws its records (src/inspectors.ts).
 */
export function InspectorHost({
  contents,
}: {
  contents: Record<Page, InspectorContent | null>
}) {
  const route = useRoute()
  const mode = useInspectorMode()
  const titleId = useId()
  const id = contents[route.page] ? route.id : undefined

  // What the panel shows: the open record, or while it slides away, the
  // one it showed last, so it never empties mid-motion.
  const [shown, setShown] = useState<{ id: string; page: Page } | null>(
    id ? { id, page: route.page } : null
  )
  const [present, setPresent] = useState(!!id)
  const [entered, setEntered] = useState(false)
  const lastRow = useRef<string | null>(null)
  const focusRequest = useRef(false)
  const panel = useRef<HTMLDivElement>(null)

  if (id && (shown?.id !== id || shown.page !== route.page)) setShown({ id, page: route.page })
  if (id && !present) setPresent(true)

  // Opening: mount off-screen, then slide in on the next frame. Closing:
  // slide out, then unmount.
  useLayoutEffect(() => {
    if (mode === "drawer") return
    if (id) {
      const frame = requestAnimationFrame(() => setEntered(true))
      return () => cancelAnimationFrame(frame)
    }
    const timer = window.setTimeout(() => {
      setPresent(false)
      setShown(null)
      setEntered(false)
    }, SLIDE_MS)
    return () => window.clearTimeout(timer)
  }, [id, mode])

  // Focus goes in when a record opens from nothing, and back to its row
  // when the inspector closes. Moving the selection keeps focus where it is.
  const wasOpen = useRef(!!id)
  useEffect(() => {
    const open = !!id
    if (open && !wasOpen.current) {
      // The title takes focus now, or, while the content still loads (or
      // the drawer has not drawn it yet), once it appears.
      const title = document.querySelector<HTMLElement>("[data-inspector-title]")
      title?.focus({ preventScroll: true })
      focusRequest.current = !title
    }
    if (!open) focusRequest.current = false
    if (!open && wasOpen.current && lastRow.current) {
      const inside = panel.current?.contains(document.activeElement) || document.activeElement === document.body
      if (inside) rowFocusTarget(lastRow.current)?.focus({ preventScroll: true })
    }
    if (id) lastRow.current = id
    wasOpen.current = open
  }, [id])

  // Esc closes a docked or sheet inspector. A dialog, a menu, or a field
  // that used the key itself (clearing a search) comes first.
  useEffect(() => {
    if (!id || mode === "drawer") return
    const onKey = (event: KeyboardEvent) => {
      if (event.key !== "Escape" || event.defaultPrevented) return
      if (modalOpen() || document.querySelector('[role="menu"], [role="listbox"]')) return
      event.preventDefault()
      closeRecord()
    }
    window.addEventListener("keydown", onKey)
    return () => window.removeEventListener("keydown", onKey)
  }, [id, mode])

  const ShownContent = shown ? contents[shown.page] : null
  const body =
    shown && ShownContent ? (
      <Suspense fallback={<InspectorSkeleton />}>
        <ShownContent key={`${shown.page}:${shown.id}`} id={shown.id} onClose={closeRecord} />
      </Suspense>
    ) : null
  const consumeFocus = useCallback(() => {
    const wanted = focusRequest.current
    focusRequest.current = false
    return wanted
  }, [])
  const frame: FrameContext = { mode, titleId, onClose: closeRecord, consumeFocus }

  if (mode === "drawer")
    return (
      <Suspense fallback={null}>
        <InspectorDrawer open={!!id} onClose={closeRecord} labelledBy={titleId}>
          <Frame.Provider value={frame}>{body}</Frame.Provider>
        </InspectorDrawer>
      </Suspense>
    )

  if (!present || !body) return null
  return (
    <Frame.Provider value={frame}>
      <div
        ref={panel}
        role="dialog"
        aria-modal="false"
        aria-labelledby={titleId}
        data-nonmodal
        data-mode={mode}
        data-open={entered && !!id ? "" : undefined}
        className="inspector-panel glass-panel"
      >
        <div className="min-h-0 flex-1 overflow-y-auto overscroll-contain">{body}</div>
      </div>
    </Frame.Provider>
  )
}
