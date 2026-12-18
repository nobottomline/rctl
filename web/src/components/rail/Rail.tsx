import { useEffect, useLayoutEffect, useRef, useState, type ComponentProps, type ComponentType, type ReactNode } from 'react'
import { Ellipsis, PanelBottomClose, PanelRightClose, type LucideProps } from 'lucide-react'
import { cn } from '../../lib/cn'
import { fitRail, railOpenStill, RAIL_GAP, RAIL_SLOT, RAIL_SLOT_TOUCH, type RailOpen } from '../../lib/railFit'
import { deviceScreen } from '../../lib/modality'
import type { LinkHealth } from '../../lib/link'
import type { RailSide } from '../StageLayout'
import { Popover, PopoverContent, PopoverTitle, PopoverTrigger } from '../ui/popover'
import { Menu, MenuContent, MenuItem, MenuSeparator, MenuTrigger } from '../ui/menu'
import { Tooltip } from '../ui/tooltip'

// The control rail: a slim strip beside the stage. A guest's identity first,
// then the device actions, then the tools, then the overflow menu and the
// connection status at the rail's foot. When the rail is too short (a phone),
// actions move into the overflow menu by priority (lib/railFit) and keep
// working from there; a flyout opened from the menu anchors to the menu
// button.
//
// The rail sits beside the video, never on it, so it wears the theme's glass
// like the admin's docked inspector. Flyouts open from the rail towards the
// stage, aligned with their button. While one is open, a press on the stage
// only closes it (StageLayout's guard, lib/overlays): it never reaches the
// device. Labels show on hover with a mouse and on a long press with touch.

export type RailAction = {
  id: string
  label: string
  icon: ComponentType<LucideProps>
  /** Groups are separated by a hairline: 'live' (a running recording), 'device', 'tools'. */
  group: string
  /** Higher stays on the rail longer when space runs out. */
  priority: number
  /** A toggle that is on, or a tool whose panel is open. */
  pressed?: boolean
  /** A small dot: something is running ('on') or recording ('rec'). */
  live?: 'on' | 'rec'
  disabled?: boolean
  onSelect?: () => void
  flyout?: { title: string; content: ReactNode; className?: string }
}

/** Who is using the rail, at its head: a guest's access. */
export type RailIdentity = {
  /** Accessible name of the button. */
  label: string
  face: ReactNode
  live?: boolean
  content: ReactNode
}

const SEPARATOR_LENGTH = 13 + RAIL_GAP
/** The status block's length along the rail. */
const STATUS_LENGTH = { right: 50, bottom: 56 }
/** Below this rail length the collapse control moves into the menu. */
const ROOMY = 560

// After a click or tap, focus goes to the device screen so keys keep reaching
// the device; keyboard users get their control back. Neither happens when
// focus has already moved on, e.g. to the sheet or picker the click opened
// (overlayFinalFocus in hooks/useOverlay).
const finalFocus = (type: string) => (type === 'keyboard' ? true : deviceScreen())

export function Rail({
  side,
  coarse,
  label,
  actions,
  menu,
  identity,
  link,
  onCollapse,
  compact = false,
  moreRef,
  identityRef,
}: {
  side: RailSide
  coarse: boolean
  label: string
  actions: RailAction[]
  /** Settings at the end of the overflow menu; the menu hides when it would be empty. */
  menu?: ReactNode
  identity?: RailIdentity
  link: { health: LinkHealth; details: ReactNode; onOpenChange: (open: boolean) => void }
  /** Omitted for a compact rail, which cannot hide. */
  onCollapse?: () => void
  /** Sized to its content: a few actions, no overflow. */
  compact?: boolean
  /** The overflow button, for things opened from its menu (the theme picker). */
  moreRef?: React.RefObject<HTMLButtonElement | null>
  /** The identity button, for things opened from its card (the theme picker). */
  identityRef?: React.RefObject<HTMLButtonElement | null>
}) {
  const vertical = side === 'right'
  const slot = coarse ? RAIL_SLOT_TOUCH : RAIL_SLOT
  const rail = useRef<HTMLElement>(null)
  const ownMore = useRef<HTMLButtonElement>(null)
  const overflow = moreRef ?? ownMore
  const [length, setLength] = useState(0)
  const [openState, setOpen] = useState<RailOpen>(null)
  const [menuState, setMenuOpen] = useState(false)
  const [linkOpen, setLinkOpen] = useState(false)

  useLayoutEffect(() => {
    const el = rail.current
    if (!el || compact) return
    const measure = () => {
      const style = getComputedStyle(el)
      const padding = vertical
        ? parseFloat(style.paddingTop) + parseFloat(style.paddingBottom)
        : parseFloat(style.paddingLeft) + parseFloat(style.paddingRight)
      setLength((vertical ? el.clientHeight : el.clientWidth) - padding)
    }
    measure()
    const observer = new ResizeObserver(measure)
    observer.observe(el)
    return () => observer.disconnect()
  }, [vertical, compact])

  const roomy = length >= ROOMY
  const head = identity ? slot + RAIL_GAP + SEPARATOR_LENGTH : 0
  const foot = STATUS_LENGTH[side] + RAIL_GAP + SEPARATOR_LENGTH + (roomy && onCollapse ? slot + RAIL_GAP : 0)
  const withMore = slot + RAIL_GAP
  let shown = new Set(actions.map((action) => action.id))
  if (!compact && length) {
    const needsMenu = !!menu || (!!onCollapse && !roomy)
    shown = fitRail(actions, length - head - foot - (needsMenu ? withMore : 0), slot)
    if (!needsMenu && shown.size < actions.length) shown = fitRail(actions, length - head - foot - withMore, slot)
  }
  const visible = actions.filter((action) => shown.has(action.id))
  const hidden = actions.filter((action) => !shown.has(action.id))
  const showMore = hidden.length > 0 || !!menu || (!!onCollapse && !roomy)
  // What is open follows what is there: a flyout whose action left its place,
  // or the menu once it is gone, is closed, never kept as invisible state.
  const open = railOpenStill(openState, visible, hidden, !!identity)
  const menuOpen = menuState && showMore
  useEffect(() => {
    if (openState && !open) setOpen(null)
  }, [openState, open])
  useEffect(() => {
    if (menuState && !showMore) setMenuOpen(false)
  }, [menuState, showMore])
  const flyoutSide = vertical ? 'left' : 'top'
  const select = (action: RailAction, fromMenu: boolean) => {
    if (action.flyout) setOpen(open?.id === action.id ? null : { id: action.id, fromMenu })
    else action.onSelect?.()
  }

  return (
    <nav
      ref={rail}
      aria-label={label}
      data-rail
      className={cn(
        'glass flex items-center rounded-[20px] p-1.5 text-popover-foreground',
        vertical ? 'flex-col' : 'flex-row',
        vertical ? (compact ? 'h-auto' : 'h-full') : compact ? 'w-auto' : 'w-full',
      )}
      style={{ gap: RAIL_GAP, [vertical ? 'width' : 'height']: slot + 12 }}
    >
      {identity && (
        <>
          <Popover open={open?.id === 'identity'} onOpenChange={(next) => setOpen(next ? { id: 'identity', fromMenu: false } : null)}>
            <PopoverTrigger
              ref={identityRef}
              data-identity
              aria-label={identity.label}
              className={cn(
                'relative grid shrink-0 place-items-center rounded-[13px] text-foreground outline-none transition-[background-color,scale] duration-150 ease-out',
                'hover:bg-wash active:scale-[0.96] focus-visible:ring-3 focus-visible:ring-ring/40 aria-expanded:bg-wash-strong',
              )}
              style={{ width: slot, height: slot }}
            >
              {identity.face}
              {identity.live && <span aria-hidden className="absolute top-[6px] right-[6px] size-[7px] rounded-full bg-brand ring-2 ring-popover" />}
            </PopoverTrigger>
            <PopoverContent side={flyoutSide} align="start" sideOffset={12} finalFocus={finalFocus} className="w-72 gap-3 p-3">
              {identity.content}
            </PopoverContent>
          </Popover>
          {(visible.length > 0 || !compact) && <Separator vertical={vertical} />}
        </>
      )}

      {visible.map((action, index) => {
        const previous = visible[index - 1]
        return (
          <RailSlot key={action.id} separator={!!previous && previous.group !== action.group} vertical={vertical}>
            {action.flyout ? (
              <Popover
                open={open?.id === action.id && !open.fromMenu}
                onOpenChange={(next) => setOpen(next ? { id: action.id, fromMenu: false } : null)}
              >
                <Tooltip label={action.label} side={flyoutSide}>
                  <PopoverTrigger render={<RailButton action={action} extent={slot} side={side} />} />
                </Tooltip>
                <Flyout action={action} side={flyoutSide} />
              </Popover>
            ) : (
              <Tooltip label={action.label} side={flyoutSide}>
                <RailButton action={action} extent={slot} side={side} keepFocus onClick={() => select(action, false)} />
              </Tooltip>
            )}
          </RailSlot>
        )
      })}

      {/* Flyouts of actions that live in the menu: anchored to its button. */}
      {hidden.filter((action) => action.flyout).map((action) => (
        <Popover key={action.id} open={open?.id === action.id && open.fromMenu} onOpenChange={(next) => !next && setOpen(null)}>
          <Flyout action={action} side={flyoutSide} anchor={overflow} />
        </Popover>
      ))}

      {!compact && <span aria-hidden className="flex-1" />}
      {compact && <Separator vertical={vertical} />}

      {showMore && (
        <Menu open={menuOpen} onOpenChange={setMenuOpen}>
          <Tooltip label="More" side={flyoutSide}>
            <MenuTrigger ref={overflow} render={<RailButton action={{ id: 'more', label: 'More', icon: Ellipsis, group: '', priority: 0 }} extent={slot} side={side} noPress />} />
          </Tooltip>
          <MenuContent side={flyoutSide} align="end" sideOffset={12} finalFocus={finalFocus} className="w-60">
            {hidden.map((action) => {
              const Icon = action.icon
              return (
                <MenuItem key={action.id} disabled={action.disabled} onClick={() => select(action, true)}>
                  <Icon />
                  <span className="min-w-0 flex-1 truncate">{action.label}</span>
                  {action.pressed && <span className="text-[11px] text-muted-foreground">Open</span>}
                  {action.live && <span className={cn('size-1.5 rounded-full', action.live === 'rec' ? 'bg-negative' : 'bg-brand')} />}
                </MenuItem>
              )
            })}
            {hidden.length > 0 && menu && <MenuSeparator />}
            {menu}
            {onCollapse && !roomy && (
              <>
                {(hidden.length > 0 || menu) && <MenuSeparator />}
                <MenuItem onClick={onCollapse}>
                  {vertical ? <PanelRightClose /> : <PanelBottomClose />}
                  Hide controls
                </MenuItem>
              </>
            )}
          </MenuContent>
        </Menu>
      )}

      {onCollapse && roomy && (
        <Tooltip label="Hide controls" side={flyoutSide}>
          <RailButton
            action={{ id: 'collapse', label: 'Hide controls', icon: vertical ? PanelRightClose : PanelBottomClose, group: '', priority: 0 }}
            extent={slot}
            side={side}
            keepFocus
            onClick={onCollapse}
          />
        </Tooltip>
      )}

      <LinkStatus
        side={side}
        {...link}
        open={linkOpen}
        onOpenChange={(next) => {
          setLinkOpen(next)
          link.onOpenChange(next)
        }}
      />
    </nav>
  )
}

function Separator({ vertical }: { vertical: boolean }) {
  return <span aria-hidden className={cn('shrink-0 bg-border', vertical ? 'mx-auto my-1.5 h-px w-6' : 'mx-1.5 h-6 w-px')} />
}

function RailSlot({ separator, vertical, children }: { separator: boolean; vertical: boolean; children: ReactNode }) {
  return (
    <>
      {separator && <Separator vertical={vertical} />}
      {children}
    </>
  )
}

const LONG_PRESS_MS = 450

// A rail button. With touch, a long press shows its label instead of acting.
// `keepFocus`: a plain action never takes focus from the device screen on a
// click, so typing keeps reaching the device.
function RailButton({
  action,
  extent,
  side,
  keepFocus,
  noPress,
  className,
  onClick,
  onPointerDown,
  onPointerMove,
  onPointerUp,
  onPointerCancel,
  onMouseDown,
  onClickCapture,
  ...props
}: { action: RailAction; extent: number; side: RailSide; keepFocus?: boolean; noPress?: boolean } & ComponentProps<'button'>) {
  const Icon = action.icon
  const [label, setLabel] = useState(false)
  const press = useRef<{ timer: number; x: number; y: number; shown: boolean } | null>(null)
  const hide = useRef(0)
  useEffect(() => () => {
    if (press.current) clearTimeout(press.current.timer)
    clearTimeout(hide.current)
  }, [])
  const cancel = () => {
    if (!press.current) return
    clearTimeout(press.current.timer)
    if (press.current.shown) hide.current = window.setTimeout(() => setLabel(false), 900)
  }
  return (
    <button
      type="button"
      aria-label={action.label}
      aria-pressed={action.pressed ?? undefined}
      disabled={action.disabled}
      {...props}
      onMouseDown={(event) => {
        onMouseDown?.(event)
        if (keepFocus) event.preventDefault()
      }}
      onContextMenu={(event) => event.preventDefault()}
      onPointerDown={(event) => {
        onPointerDown?.(event)
        if (event.pointerType !== 'touch' || noPress) return
        clearTimeout(hide.current)
        const state = { timer: 0, x: event.clientX, y: event.clientY, shown: false }
        state.timer = window.setTimeout(() => {
          state.shown = true
          setLabel(true)
        }, LONG_PRESS_MS)
        press.current = state
      }}
      onPointerMove={(event) => {
        onPointerMove?.(event)
        const state = press.current
        if (state && !state.shown && Math.hypot(event.clientX - state.x, event.clientY - state.y) > 8) {
          clearTimeout(state.timer)
          press.current = null
        }
      }}
      onPointerUp={(event) => {
        onPointerUp?.(event)
        cancel()
      }}
      onPointerCancel={(event) => {
        onPointerCancel?.(event)
        cancel()
      }}
      onClickCapture={(event) => {
        onClickCapture?.(event)
        // The press showed the label: it does not also act.
        if (press.current?.shown) {
          event.preventDefault()
          event.stopPropagation()
        }
        press.current = null
      }}
      onClick={onClick}
      className={cn(
        'relative grid shrink-0 place-items-center rounded-[13px] text-foreground/75 outline-none transition-[background-color,color,scale] duration-150 ease-out [-webkit-touch-callout:none]',
        'hover:bg-wash hover:text-foreground active:scale-[0.94] focus-visible:ring-3 focus-visible:ring-ring/40 disabled:pointer-events-none disabled:opacity-40',
        'aria-expanded:bg-wash-strong aria-expanded:text-foreground aria-pressed:bg-primary aria-pressed:text-primary-foreground aria-pressed:hover:bg-primary/88',
        className,
      )}
      style={{ width: extent, height: extent }}
    >
      <Icon className="size-[19px]" strokeWidth={1.75} />
      {action.live && (
        <span
          aria-hidden
          className={cn(
            'absolute top-[7px] right-[7px] size-[7px] rounded-full ring-2 ring-popover',
            action.live === 'rec' ? 'animate-pulse bg-negative' : 'bg-brand',
          )}
        />
      )}
      {label && (
        <span
          aria-hidden
          className={cn(
            'animate-pop pointer-events-none absolute z-50 rounded-lg bg-foreground px-2.5 py-1 text-xs leading-snug whitespace-nowrap text-background',
            side === 'right' ? 'top-1/2 right-[calc(100%+12px)] -translate-y-1/2' : 'bottom-[calc(100%+12px)] left-1/2 -translate-x-1/2',
          )}
        >
          {action.label}
        </span>
      )}
    </button>
  )
}

function Flyout({ action, side, anchor }: { action: RailAction; side: 'left' | 'top'; anchor?: React.RefObject<HTMLElement | null> }) {
  return (
    <PopoverContent side={side} align="center" sideOffset={12} anchor={anchor} finalFocus={finalFocus} className={cn('w-64 gap-2.5 p-2.5', action.flyout!.className)}>
      <PopoverTitle className="px-1 pt-0.5">{action.flyout!.title}</PopoverTitle>
      {action.flyout!.content}
    </PopoverContent>
  )
}

export const LEVEL_DOT: Record<LinkHealth['level'], string> = {
  connecting: 'bg-muted-foreground/60 animate-pulse',
  good: 'bg-positive',
  fair: 'bg-warning',
  poor: 'bg-warning',
  down: 'bg-negative',
}
const LEVEL_TEXT: Record<LinkHealth['level'], string> = {
  connecting: 'text-muted-foreground',
  good: 'text-positive',
  fair: 'text-warning',
  poor: 'text-warning',
  down: 'text-negative',
}

// The rail's foot: how the link is doing (dot, route coloured by state, round
// trip), readable at a glance. Opens the numbers behind it.
function LinkStatus({
  side,
  health,
  details,
  open,
  onOpenChange,
}: {
  side: RailSide
  health: LinkHealth
  details: ReactNode
  open: boolean
  onOpenChange: (open: boolean) => void
}) {
  const vertical = side === 'right'
  const value = health.latency ?? (health.level === 'down' ? 'Off' : health.level === 'connecting' ? '···' : 'Live')
  return (
    <Popover open={open} onOpenChange={onOpenChange}>
      <PopoverTrigger
        aria-label={`${health.summary}${health.latency ? `, ${health.latency} round trip` : ''}${health.reason ? `. ${health.reason}` : ''}. Connection details`}
        data-link-status
        data-level={health.level}
        className={cn(
          'flex shrink-0 items-center justify-center rounded-[13px] outline-none transition-colors duration-150 hover:bg-wash focus-visible:ring-3 focus-visible:ring-ring/40 aria-expanded:bg-wash-strong',
          vertical ? 'w-full flex-col gap-[3px] py-1.5' : 'h-full flex-row gap-1.5 px-2',
        )}
        style={vertical ? { height: STATUS_LENGTH.right } : { width: STATUS_LENGTH.bottom }}
      >
        <span aria-hidden className={cn('size-[7px] shrink-0 rounded-full', LEVEL_DOT[health.level])} />
        <span className={cn('flex flex-col leading-none', vertical ? 'items-center gap-[3px]' : 'items-start gap-[3px]')}>
          <span className={cn('text-[11px] font-semibold tracking-[-0.005em]', LEVEL_TEXT[health.level])}>{health.route ?? '—'}</span>
          <span className="font-figure text-[11px] whitespace-nowrap text-foreground/80">{value}</span>
        </span>
      </PopoverTrigger>
      <PopoverContent side={vertical ? 'left' : 'top'} align="end" sideOffset={12} finalFocus={finalFocus} className="w-72 gap-3 p-3">
        {details}
      </PopoverContent>
    </Popover>
  )
}

/** The connection details card: what the status says, why, and the numbers. */
export function LinkDetails({ health, rows, footer }: { health: LinkHealth; rows: [string, ReactNode][]; footer?: ReactNode }) {
  return (
    <>
      <div className="flex flex-col gap-1 px-0.5">
        <div className="flex items-center gap-2">
          <span aria-hidden className={cn('size-2 shrink-0 rounded-full', LEVEL_DOT[health.level])} />
          <PopoverTitle className="min-w-0 flex-1 truncate">{health.summary}</PopoverTitle>
        </div>
        {health.reason && <p className={cn('pl-4 text-[12px] leading-snug', health.level === 'down' ? 'text-negative' : 'text-warning')}>{health.reason}</p>}
      </div>
      <dl className="grid grid-cols-[auto_1fr] gap-x-4 gap-y-1 px-0.5 text-[12px]">
        {rows.map(([key, value]) => (
          <div key={key} className="contents">
            <dt className="text-muted-foreground">{key}</dt>
            <dd className="text-right font-figure">{value}</dd>
          </div>
        ))}
      </dl>
      {footer}
    </>
  )
}

/** The collapsed rail's tab face: the connection dot. */
export function LinkDot({ health }: { health: LinkHealth }) {
  return <span aria-hidden data-link-dot className={cn('size-[7px] rounded-full', LEVEL_DOT[health.level])} />
}
