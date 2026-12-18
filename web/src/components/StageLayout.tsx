import { createContext, useCallback, useContext, useEffect, useId, useLayoutEffect, useRef, useState, type CSSProperties, type KeyboardEvent, type PointerEvent, type ReactNode, type Ref } from 'react'
import { cn } from '../lib/cn'
import { clampSplit, detentSlot, panelMode, railSide, isPhone, settleDetent, SPLIT_DEFAULT, SPLITTER, type Detent, type PanelMode, type RailSide } from '../lib/panelLayout'
import { closeOverlays, SwallowedPresses } from '../lib/overlays'
import { deviceScreen } from '../lib/modality'
import { useOverlayOpen } from '../hooks/useOverlay'

// The Rail layout. The live screen never has chrome on it: the control rail
// docks beside the stage and a panel opens beside it or over it, per window
// shape (lib/panelLayout): a resizable split in landscape, a detented sheet
// in portrait, a full-height sheet on a landscape phone. ControlEngine
// measures the stage's own rect, so input maps exactly whatever the layout
// (lib/stageGeometry).
//
// The stage changes size in one step, never animated: every intermediate size
// would relayout the hardware video overlay. The panel element keeps one DOM
// parent in every mode, so rotating an iPad (split <-> sheet) never remounts
// it: a terminal session or a Files folder survives.

export type { RailSide } from '../lib/panelLayout'

export type Layout = { side: RailSide; mode: PanelMode; phone: boolean; coarse: boolean }

function readLayout(): Layout {
  const width = window.innerWidth
  const height = window.innerHeight
  const coarse = typeof matchMedia === 'function' && matchMedia('(pointer: coarse)').matches
  return { side: railSide(width, height), mode: panelMode(width, height), phone: isPhone(width, height), coarse }
}

/** The window's layout class; changes on rotation and window resizes across a breakpoint. */
export function useLayout(): Layout {
  const [layout, setLayout] = useState<Layout>(readLayout)
  useEffect(() => {
    const update = () => setLayout((current) => {
      const next = readLayout()
      return next.side === current.side && next.mode === current.mode && next.phone === current.phone && next.coarse === current.coarse ? current : next
    })
    window.addEventListener('resize', update)
    const pointer = matchMedia('(pointer: coarse)')
    pointer.addEventListener('change', update)
    return () => {
      window.removeEventListener('resize', update)
      pointer.removeEventListener('change', update)
    }
  }, [])
  return layout
}

// The visible viewport. On a phone or iPad the soft keyboard shrinks it while
// the layout viewport stays put; following it keeps the terminal prompt and
// the stage above the keyboard. Pinch zoom (scale != 1) keeps the layout size.
function useViewportBox(): { top: number; height: number | null } {
  const [box, setBox] = useState<{ top: number; height: number | null }>({ top: 0, height: null })
  useEffect(() => {
    const vv = window.visualViewport
    if (!vv) return
    const update = () => {
      const zoomed = Math.abs(vv.scale - 1) > 0.01
      setBox(zoomed ? { top: 0, height: null } : { top: Math.round(vv.offsetTop), height: Math.round(vv.height) })
    }
    update()
    vv.addEventListener('resize', update)
    vv.addEventListener('scroll', update)
    return () => {
      vv.removeEventListener('resize', update)
      vv.removeEventListener('scroll', update)
    }
  }, [])
  return box
}

const KEY = 'rctl.split.width'

function readSplit(): number {
  try {
    const value = Number(localStorage.getItem(KEY))
    return value >= 200 && value <= 4000 ? value : SPLIT_DEFAULT
  } catch {
    return SPLIT_DEFAULT
  }
}
function writeSplit(width: number) {
  try {
    localStorage.setItem(KEY, String(Math.round(width)))
  } catch {
    /* a per-browser convenience; the default applies next time */
  }
}

/**
 * What a panel needs from the layout it sits in. `null` outside StageLayout.
 * In `sheet` mode the panel draws a grabber that moves between detents.
 */
export type PanelPlacement = {
  mode: PanelMode | 'card'
  detent: Detent
  setDetent: (detent: Detent) => void
  /** Live drag of the grabber, in px (negative is up); `end` settles or closes. */
  drag: { move: (dy: number) => void; end: (dy: number) => void }
}
export const PanelPlacementContext = createContext<PanelPlacement | null>(null)
export const usePanelPlacement = () => useContext(PanelPlacementContext)

export function StageLayout({
  layout,
  stageRef,
  stageProps,
  stage,
  overStage,
  stageVisible = true,
  pane,
  paneOpen,
  paneLabel,
  onPaneClose,
  rail,
  railCompact = false,
  collapsed,
  onExpand,
  collapsedTab,
  className,
}: {
  className?: string
  layout: Layout
  stageRef: Ref<HTMLDivElement>
  stageProps?: { tabIndex?: number; style?: CSSProperties; className?: string; onPointerDown?: () => void }
  /** The canvas/video the engine draws into. */
  stage: ReactNode
  /** Transient notices on the stage. Never anything persistent. */
  overStage?: ReactNode
  /** False when no screen is shared (guest tools only): the panel is a card in the room. */
  stageVisible?: boolean
  /** Kept mounted while closed when the caller needs its state (guest tools). */
  pane: ReactNode
  paneOpen: boolean
  paneLabel?: string
  /** A sheet dragged down past its lowest detent closes. */
  onPaneClose: () => void
  /** Null once there is nothing left to control (a guest session ended). */
  rail: ReactNode
  /** A short rail sized to its content (view-only and tools-only guests). */
  railCompact?: boolean
  collapsed: boolean
  onExpand: () => void
  /** What the collapsed rail's tab shows (the connection dot). */
  collapsedTab?: ReactNode
}) {
  const { side, coarse } = layout
  const mode: PanelMode | 'card' = stageVisible ? layout.mode : 'card'
  const viewport = useViewportBox()
  const root = useRef<HTMLDivElement>(null)
  const split = useRef<HTMLDivElement>(null)
  const railBox = useRef<HTMLDivElement>(null)
  const paneId = useId()
  const [container, setContainer] = useState(0)
  const [railThickness, setRailThickness] = useState(0)
  const [width, setWidth] = useState(readSplit)
  const [detent, setDetent] = useState<Detent>('peek')
  const [dragDy, setDragDy] = useState(0)
  // The stage guard: up while any flyout, menu or popover is open
  // (lib/overlays), and for the rest of the press that closed them, so no
  // part of that press (a touch's move or lift, a mouse up) reaches the device.
  const overlayOpen = useOverlayOpen()
  const [swallowing, setSwallowing] = useState(false)
  const [swallowed] = useState(() => new SwallowedPresses(setSwallowing))
  const guard = overlayOpen || swallowing
  const guardPress = (event: PointerEvent<HTMLDivElement>) => {
    event.preventDefault()
    let captured = false
    try {
      event.currentTarget.setPointerCapture(event.pointerId)
      captured = true
    } catch {
      /* the pointer already ended: there is nothing left of it to swallow */
    }
    swallowed.press(event.pointerId, captured, overlayOpen)
    // The press meant the device: keys typed while the overlays fade out go
    // there too, not back to whichever trigger opened them.
    deviceScreen()?.focus({ preventScroll: true })
    closeOverlays(true)
  }
  const guardRelease = (event: PointerEvent<HTMLDivElement>) => swallowed.end(event.pointerId)
  // The end of a swallowed press is seen even when it misses the guard (the
  // guard re-mounted, the capture was lost), and leaving the window drops
  // them all: the stage must never stay guarded.
  useEffect(() => {
    if (!swallowing) return
    const end = (event: globalThis.PointerEvent) => swallowed.end(event.pointerId)
    const clear = () => swallowed.clear()
    window.addEventListener('pointerup', end, true)
    window.addEventListener('pointercancel', end, true)
    window.addEventListener('blur', clear)
    return () => {
      window.removeEventListener('pointerup', end, true)
      window.removeEventListener('pointercancel', end, true)
      window.removeEventListener('blur', clear)
    }
  }, [swallowing, swallowed])

  // Each panel opens at peek.
  useEffect(() => {
    if (paneOpen) return
    setDetent('peek')
    setDragDy(0)
  }, [paneOpen])

  useLayoutEffect(() => {
    const el = split.current
    const bar = railBox.current
    if (!el) return
    const measure = () => {
      setContainer(side === 'right' ? el.clientWidth : el.clientHeight)
      setRailThickness(bar ? (side === 'right' ? bar.offsetWidth : bar.offsetHeight) : 0)
    }
    measure()
    const observer = new ResizeObserver(measure)
    observer.observe(el)
    if (bar) observer.observe(bar)
    return () => observer.disconnect()
  }, [side, collapsed, !!rail])

  const open = paneOpen
  const splitWidth = container ? clampSplit(width, container) : 0
  const slot = container ? detentSlot(detent, container) : 0
  // A phone sheet at full and the landscape phone's sheet cover the rail too.
  const coversRail = open && ((mode === 'sheet' && detent === 'full' && layout.phone) || mode === 'cover')

  // Toasts sit above whatever owns the bottom edge.
  useEffect(() => {
    const inset = side === 'bottom' && rail ? railThickness : 0
    document.documentElement.style.setProperty('--rail-inset-bottom', `${inset}px`)
  }, [side, railThickness, rail])

  // Dragging the splitter: one size per animation frame, saved on release.
  const drag = useRef<{ frame: number; size: number } | null>(null)
  const sizeFrom = (event: PointerEvent) => {
    const rect = split.current!.getBoundingClientRect()
    return clampSplit(rect.right - event.clientX - SPLITTER / 2, container)
  }
  const onPointerDown = (event: PointerEvent<HTMLDivElement>) => {
    if (event.button !== 0) return
    event.currentTarget.setPointerCapture(event.pointerId)
    drag.current = { frame: 0, size: splitWidth }
    event.preventDefault()
  }
  const onPointerMove = (event: PointerEvent<HTMLDivElement>) => {
    const state = drag.current
    if (!state) return
    state.size = sizeFrom(event)
    if (state.frame) return
    state.frame = requestAnimationFrame(() => {
      state.frame = 0
      setWidth(state.size)
    })
  }
  const onPointerUp = () => {
    const state = drag.current
    if (!state) return
    cancelAnimationFrame(state.frame)
    drag.current = null
    setWidth(state.size)
    writeSplit(state.size)
  }
  const nudge = useCallback((size: number) => {
    if (!container) return
    const next = clampSplit(size, container)
    setWidth(next)
    writeSplit(next)
  }, [container])
  const onKeyDown = (event: KeyboardEvent<HTMLDivElement>) => {
    const step = event.shiftKey ? 96 : 24
    if (event.key === 'ArrowLeft') nudge(splitWidth + step)
    else if (event.key === 'ArrowRight') nudge(splitWidth - step)
    else if (event.key === 'Home') nudge(0)
    else if (event.key === 'End') nudge(container)
    else return
    event.preventDefault()
  }

  // The sheet's grabber: the surface follows the finger over the stage; the
  // stage itself changes once, when the drag settles on a detent.
  const placement: PanelPlacement = {
    mode,
    detent,
    setDetent: (next) => {
      setDragDy(0)
      setDetent(next)
    },
    drag: {
      move: (dy) => setDragDy(dy),
      end: (dy) => {
        setDragDy(0)
        const next = settleDetent(detent, dy)
        if (next) setDetent(next)
        else onPaneClose()
      },
    },
  }

  const row = side === 'right'
  const gutter = 8
  let surface: CSSProperties
  if (mode === 'split') {
    surface = { top: gutter, bottom: gutter, right: railThickness || gutter, width: splitWidth }
  } else if (mode === 'card') {
    surface = row
      ? { top: gutter, bottom: gutter, left: gutter, right: railThickness || gutter }
      : { top: gutter, left: gutter, right: gutter, bottom: railThickness || gutter }
  } else if (coversRail) {
    surface = {
      top: 'max(8px, env(safe-area-inset-top))',
      bottom: 'max(8px, env(safe-area-inset-bottom))',
      left: 'max(8px, env(safe-area-inset-left))',
      right: 'max(8px, env(safe-area-inset-right))',
    }
  } else if (detent === 'full') {
    surface = { top: 'max(8px, env(safe-area-inset-top))', left: gutter, right: gutter, bottom: railThickness }
  } else {
    // Peek and half: the slot's height plus the live drag, never past the room above.
    const height = Math.max(120, Math.min(container, slot - dragDy))
    surface = { left: gutter, right: gutter, bottom: railThickness, height }
  }
  // At full there is no room above: a drag down moves the whole sheet with
  // the finger until it settles on a lower detent.
  if (mode === 'sheet' && detent === 'full' && dragDy > 0) surface = { ...surface, transform: `translateY(${dragDy}px)` }

  return (
    <div
      ref={root}
      className={cn('fixed inset-x-0 flex overflow-hidden bg-black', className)}
      style={{ top: viewport.top, height: viewport.height ?? '100dvh', flexDirection: row ? 'row' : 'column' }}
    >
      <div ref={split} className="relative flex min-h-0 min-w-0 flex-1" style={{ flexDirection: row ? 'row' : 'column' }}>
        <div className="relative min-h-0 min-w-0 flex-1 overflow-hidden">
          <div
            ref={stageRef}
            aria-label="Device screen"
            tabIndex={stageProps?.tabIndex ?? -1}
            onPointerDown={stageProps?.onPointerDown}
            className={cn('absolute inset-0 grid place-items-center overflow-hidden outline-none', !stageVisible && 'invisible', stageProps?.className)}
            style={stageProps?.style}
          >
            {stage}
          </div>
          {overStage}
          {/* Swallows the press that closes a flyout or menu, so it never becomes a touch. */}
          {guard && (
            <div
              aria-hidden
              data-stage-guard
              className="absolute inset-0 z-10 touch-none"
              onPointerDown={guardPress}
              onPointerUp={guardRelease}
              onPointerCancel={guardRelease}
              onLostPointerCapture={guardRelease}
              onContextMenu={(event) => event.preventDefault()}
            />
          )}
        </div>
        {open && mode === 'split' && (
          <div
            role="separator"
            aria-orientation="vertical"
            aria-label="Resize panel"
            aria-controls={paneId}
            aria-valuemin={0}
            aria-valuemax={100}
            aria-valuenow={container ? Math.round((splitWidth / container) * 100) : 0}
            tabIndex={0}
            data-local-ui
            onPointerDown={onPointerDown}
            onPointerMove={onPointerMove}
            onPointerUp={onPointerUp}
            onPointerCancel={onPointerUp}
            onDoubleClick={() => nudge(SPLIT_DEFAULT)}
            onKeyDown={onKeyDown}
            className="group/split relative z-10 grid w-3 shrink-0 cursor-col-resize touch-none place-items-center outline-none"
          >
            <span className="h-10 w-1 rounded-full bg-white/22 transition-colors duration-150 group-hover/split:bg-white/50 group-focus-visible/split:bg-white/70 group-active/split:bg-white/70" />
          </div>
        )}
        {/* The panel's slot: the room the stage gives up. */}
        {open && mode === 'split' && <div aria-hidden className="shrink-0" style={{ width: splitWidth }} />}
        {open && mode === 'sheet' && <div aria-hidden className="shrink-0" style={{ height: slot }} />}
      </div>
      {!rail ? null : collapsed ? (
        <div ref={railBox} className={cn('flex shrink-0 items-center justify-center', row ? 'flex-col' : 'flex-row')} style={row ? { width: coarse ? 44 : 24 } : { height: coarse ? 44 : 24 }}>
          <button
            type="button"
            onClick={onExpand}
            aria-label="Show controls"
            title="Show controls"
            className={cn(
              'group/tab flex items-center justify-center gap-1.5 outline-none',
              row ? 'h-[72px] w-full flex-col' : 'h-full w-[72px] flex-row',
            )}
          >
            <span
              className={cn(
                'glass flex items-center justify-center gap-1.5 rounded-full transition-[background-color,scale] duration-150 group-hover/tab:bg-popover group-active/tab:scale-95 group-focus-visible/tab:ring-3 group-focus-visible/tab:ring-ring/40',
                row ? 'h-14 w-6 flex-col' : 'h-6 w-14 flex-row',
              )}
            >
              {collapsedTab}
            </span>
          </button>
        </div>
      ) : (
        <div
          ref={railBox}
          inert={coversRail || undefined}
          aria-hidden={coversRail || undefined}
          className={cn('animate-appear flex shrink-0', railCompact && (row ? 'items-start' : 'justify-center'))}
          style={
            row
              ? { padding: '8px max(8px, env(safe-area-inset-right)) 8px 8px' }
              : { padding: '8px max(8px, env(safe-area-inset-right)) max(8px, env(safe-area-inset-bottom)) max(8px, env(safe-area-inset-left))' }
          }
        >
          {rail}
        </div>
      )}
      <div
        id={paneId}
        aria-label={paneLabel}
        hidden={!open}
        data-panel-mode={mode}
        data-detent={mode === 'sheet' ? detent : undefined}
        className={cn('absolute z-20 flex min-h-0 min-w-0', mode === 'card' && 'justify-center')}
        style={surface}
      >
        <div className={cn('flex h-full min-h-0 w-full min-w-0', mode === 'card' && 'max-w-[46rem]')}>
          <PanelPlacementContext.Provider value={placement}>{pane}</PanelPlacementContext.Provider>
        </div>
      </div>
    </div>
  )
}
