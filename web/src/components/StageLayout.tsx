import { useCallback, useEffect, useId, useLayoutEffect, useRef, useState, type CSSProperties, type KeyboardEvent, type PointerEvent, type ReactNode, type Ref } from 'react'
import { cn } from '../lib/cn'
import { SheetDock } from './Sheet'

// The Rail layout. The live screen never has chrome on it: the control rail
// docks beside the stage (right edge in landscape, bottom edge in portrait)
// and a panel opens as a split between them, so the stage shrinks instead of
// being covered. ControlEngine measures the stage's own rect, so input maps
// exactly whatever the split (lib/stageGeometry).
//
// The stage size changes in one step, never animated: every intermediate size
// would relayout the hardware video overlay. Only the rail and the panel fade.

export type RailSide = 'right' | 'bottom'

/** Landscape windows dock the rail on the right, portrait ones at the bottom. */
export function useRailSide(): RailSide {
  const query = '(orientation: landscape)'
  const read = () => (typeof matchMedia === 'function' && matchMedia(query).matches ? 'right' : 'bottom')
  const [side, setSide] = useState<RailSide>(read)
  useEffect(() => {
    const media = matchMedia(query)
    const update = () => setSide(media.matches ? 'right' : 'bottom')
    media.addEventListener('change', update)
    return () => media.removeEventListener('change', update)
  }, [])
  return side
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

const MIN_PANE = { right: 300, bottom: 180 }
const MIN_STAGE = { right: 240, bottom: 140 }
const DEFAULT_SHARE = { right: 0.36, bottom: 0.5 }
const SPLITTER = 12
const KEY = 'rctl.split.'

function readShare(side: RailSide): number {
  try {
    const value = Number(localStorage.getItem(KEY + side))
    return value > 0 && value < 1 ? value : DEFAULT_SHARE[side]
  } catch {
    return DEFAULT_SHARE[side]
  }
}
function writeShare(side: RailSide, share: number) {
  try {
    localStorage.setItem(KEY + side, share.toFixed(4))
  } catch {
    /* a per-browser convenience; the default applies next time */
  }
}

function clampPane(side: RailSide, size: number, container: number): number {
  const max = Math.max(MIN_PANE[side], container - SPLITTER - MIN_STAGE[side])
  return Math.round(Math.min(max, Math.max(MIN_PANE[side], size)))
}

export function StageLayout({
  side,
  stageRef,
  stageProps,
  stage,
  overStage,
  stageVisible = true,
  pane,
  paneOpen,
  paneLabel,
  rail,
  collapsed,
  onExpand,
  className,
}: {
  className?: string
  side: RailSide
  stageRef: Ref<HTMLDivElement>
  stageProps?: { tabIndex?: number; style?: CSSProperties; className?: string; onPointerDown?: () => void }
  /** The canvas/video the engine draws into. */
  stage: ReactNode
  /** Quiet status on the stage edge (guest chip), and empty states. */
  overStage?: ReactNode
  /** False when no screen is shared (guest tools only): the panel takes the room. */
  stageVisible?: boolean
  /** Kept mounted while closed when the caller needs its state (guest tools). */
  pane: ReactNode
  paneOpen: boolean
  paneLabel?: string
  /** Null once there is nothing left to control (a guest session ended). */
  rail: ReactNode
  collapsed: boolean
  onExpand: () => void
}) {
  const viewport = useViewportBox()
  const split = useRef<HTMLDivElement>(null)
  const paneId = useId()
  const [container, setContainer] = useState(0)
  const [share, setShare] = useState(() => readShare(side))
  useEffect(() => setShare(readShare(side)), [side])

  useLayoutEffect(() => {
    const el = split.current
    if (!el) return
    const measure = () => setContainer(side === 'right' ? el.clientWidth : el.clientHeight)
    measure()
    const observer = new ResizeObserver(measure)
    observer.observe(el)
    return () => observer.disconnect()
  }, [side])

  const paneSize = container ? clampPane(side, share * container, container) : 0
  const fullPane = paneOpen && !stageVisible

  // Toasts sit above whatever owns the bottom edge.
  const hasRail = !!rail
  useEffect(() => {
    const inset = !hasRail ? 0 : collapsed ? 14 : side === 'bottom' ? 68 : 0
    document.documentElement.style.setProperty('--rail-inset-bottom', `${inset}px`)
  }, [side, collapsed, hasRail])

  // Dragging the splitter: one size per animation frame, saved on release.
  const drag = useRef<{ frame: number; size: number } | null>(null)
  const sizeFrom = (event: PointerEvent) => {
    const rect = split.current!.getBoundingClientRect()
    const raw = side === 'right' ? rect.right - event.clientX - SPLITTER / 2 : rect.bottom - event.clientY - SPLITTER / 2
    return clampPane(side, raw, container)
  }
  const onPointerDown = (event: PointerEvent<HTMLDivElement>) => {
    if (event.button !== 0) return
    event.currentTarget.setPointerCapture(event.pointerId)
    drag.current = { frame: 0, size: paneSize }
    event.preventDefault()
  }
  const onPointerMove = (event: PointerEvent<HTMLDivElement>) => {
    const state = drag.current
    if (!state) return
    state.size = sizeFrom(event)
    if (state.frame) return
    state.frame = requestAnimationFrame(() => {
      state.frame = 0
      if (container) setShare(state.size / container)
    })
  }
  const onPointerUp = () => {
    const state = drag.current
    if (!state) return
    cancelAnimationFrame(state.frame)
    drag.current = null
    if (!container) return
    setShare(state.size / container)
    writeShare(side, state.size / container)
  }
  const nudge = useCallback((size: number) => {
    if (!container) return
    const next = clampPane(side, size, container)
    setShare(next / container)
    writeShare(side, next / container)
  }, [container, side])
  const onKeyDown = (event: KeyboardEvent<HTMLDivElement>) => {
    const grow = side === 'right' ? 'ArrowLeft' : 'ArrowUp'
    const shrink = side === 'right' ? 'ArrowRight' : 'ArrowDown'
    const step = event.shiftKey ? 96 : 24
    if (event.key === grow) nudge(paneSize + step)
    else if (event.key === shrink) nudge(paneSize - step)
    else if (event.key === 'Home') nudge(0)
    else if (event.key === 'End') nudge(container)
    else return
    event.preventDefault()
  }

  const row = side === 'right'
  return (
    <div
      className={cn('fixed inset-x-0 flex overflow-hidden bg-black', className)}
      style={{ top: viewport.top, height: viewport.height ?? '100dvh', flexDirection: row ? 'row' : 'column' }}
    >
      <div ref={split} className="flex min-h-0 min-w-0 flex-1" style={{ flexDirection: row ? 'row' : 'column' }}>
        <div className={cn('relative min-h-0 min-w-0 flex-1 overflow-hidden', fullPane && 'hidden')}>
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
        </div>
        {paneOpen && !fullPane && (
          <div
            role="separator"
            aria-orientation={row ? 'vertical' : 'horizontal'}
            aria-label="Resize panel"
            aria-controls={paneId}
            aria-valuemin={0}
            aria-valuemax={100}
            aria-valuenow={container ? Math.round((paneSize / container) * 100) : 0}
            tabIndex={0}
            data-local-ui
            onPointerDown={onPointerDown}
            onPointerMove={onPointerMove}
            onPointerUp={onPointerUp}
            onPointerCancel={onPointerUp}
            onDoubleClick={() => nudge(DEFAULT_SHARE[side] * container)}
            onKeyDown={onKeyDown}
            className={cn(
              'group/split relative z-10 grid shrink-0 touch-none place-items-center outline-none',
              row ? 'w-3 cursor-col-resize' : 'h-3 cursor-row-resize',
            )}
          >
            <span
              className={cn(
                'rounded-full bg-white/22 transition-[background-color,scale] duration-150 group-hover/split:bg-white/50 group-focus-visible/split:bg-white/70 group-active/split:bg-white/70',
                row ? 'h-10 w-1' : 'h-1 w-10',
              )}
            />
          </div>
        )}
        <div
          id={paneId}
          aria-label={paneLabel}
          hidden={!paneOpen}
          className={cn('min-h-0 min-w-0', row ? 'py-2' : 'px-2', fullPane ? 'flex-1 p-2' : 'shrink-0', !row && !fullPane && 'pt-0')}
          style={fullPane ? undefined : row ? { width: paneSize } : { height: paneSize }}
        >
          <SheetDock.Provider value={true}>{pane}</SheetDock.Provider>
        </div>
      </div>
      {!rail ? null : collapsed ? (
        <button
          type="button"
          onClick={onExpand}
          aria-label="Show controls"
          title="Show controls"
          className={cn(
            'group/hair grid shrink-0 place-items-center outline-none',
            row ? 'w-3.5' : 'h-3.5',
          )}
        >
          <span
            className={cn(
              'rounded-full bg-white/25 transition-colors duration-150 group-hover/hair:bg-white/60 group-focus-visible/hair:bg-white/80',
              row ? 'h-12 w-1' : 'h-1 w-12',
            )}
          />
        </button>
      ) : (
        <div
          className="animate-appear flex shrink-0"
          style={
            row
              ? { padding: '8px max(8px, env(safe-area-inset-right)) 8px 8px' }
              : { padding: '8px max(8px, env(safe-area-inset-right)) max(8px, env(safe-area-inset-bottom)) max(8px, env(safe-area-inset-left))' }
          }
        >
          {rail}
        </div>
      )}
    </div>
  )
}
