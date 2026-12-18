import { useLayoutEffect, useRef, useState, type ComponentProps, type ComponentType, type ReactNode } from 'react'
import { Ellipsis, PanelBottomClose, PanelRightClose, type LucideProps } from 'lucide-react'
import { cn } from '../../lib/cn'
import { fitRail, RAIL_GAP } from '../../lib/railFit'
import type { LinkHealth } from '../../lib/link'
import type { RailSide } from '../StageLayout'
import { Popover, PopoverContent, PopoverTitle, PopoverTrigger } from '../ui/popover'
import { Menu, MenuContent, MenuItem, MenuSeparator, MenuTrigger } from '../ui/menu'
import { Tooltip } from '../ui/tooltip'

// The control rail: a slim glass strip beside the stage. Primary device
// actions first, then the tools, then the overflow menu and the connection
// indicator at the rail's end. When the rail is too short (a phone), actions
// move into the overflow menu by priority (lib/railFit) and keep working from
// there; a flyout opened from the menu anchors to the menu button.
//
// The rail sits beside the video, never on it, so it wears the theme's glass
// like the admin's docked inspector. Flyouts are brief and themed; they may
// overlap the stage edge while open, and close on a tap on the screen.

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

type Open = { id: string; fromMenu: boolean } | null

const END_LENGTH = 40 + RAIL_GAP + 44 // overflow button + indicator
const COLLAPSE_LENGTH = 40 + RAIL_GAP
const SEPARATOR_LENGTH = 13 + RAIL_GAP
/** Below this rail length the collapse control moves into the menu. */
const ROOMY = 560

export function Rail({
  side,
  label,
  actions,
  menu,
  link,
  onCollapse,
  moreRef,
}: {
  side: RailSide
  label: string
  actions: RailAction[]
  /** Settings at the end of the overflow menu (quality, appearance, …). */
  menu: ReactNode
  link: { health: LinkHealth; details: ReactNode; onOpenChange: (open: boolean) => void }
  onCollapse: () => void
  /** The overflow button, for things opened from its menu (the theme picker). */
  moreRef?: React.RefObject<HTMLButtonElement | null>
}) {
  const vertical = side === 'right'
  const rail = useRef<HTMLElement>(null)
  const ownMore = useRef<HTMLButtonElement>(null)
  const overflow = moreRef ?? ownMore
  const [length, setLength] = useState(0)
  const [open, setOpen] = useState<Open>(null)

  useLayoutEffect(() => {
    const el = rail.current
    if (!el) return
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
  }, [vertical])

  const roomy = length >= ROOMY
  const available = length - END_LENGTH - SEPARATOR_LENGTH - (roomy ? COLLAPSE_LENGTH : 0)
  const shown = length ? fitRail(actions, available) : new Set(actions.map((action) => action.id))
  const visible = actions.filter((action) => shown.has(action.id))
  const hidden = actions.filter((action) => !shown.has(action.id))
  const flyoutSide = vertical ? 'left' : 'top'
  const select = (action: RailAction, fromMenu: boolean) => {
    if (action.flyout) setOpen(open?.id === action.id ? null : { id: action.id, fromMenu })
    else action.onSelect?.()
  }

  return (
    <nav
      ref={rail}
      aria-label={label}
      className={cn(
        'glass flex items-center rounded-[20px] p-1.5 text-popover-foreground',
        vertical ? 'h-full w-[52px] flex-col' : 'h-[52px] w-full flex-row',
      )}
      style={{ gap: RAIL_GAP }}
    >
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
                  <PopoverTrigger render={<RailButton action={action} />} />
                </Tooltip>
                <Flyout action={action} side={flyoutSide} />
              </Popover>
            ) : (
              <Tooltip label={action.label} side={flyoutSide}>
                <RailButton action={action} onClick={() => select(action, false)} />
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

      <span aria-hidden className="flex-1" />

      <Menu>
        <Tooltip label="More" side={flyoutSide}>
          <MenuTrigger ref={overflow} render={<RailButton action={{ id: 'more', label: 'More', icon: Ellipsis, group: '', priority: 0 }} />} />
        </Tooltip>
        <MenuContent side={flyoutSide} align="end" sideOffset={10} className="w-60">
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
          {hidden.length > 0 && <MenuSeparator />}
          {menu}
          {!roomy && (
            <>
              <MenuSeparator />
              <MenuItem onClick={onCollapse}>
                {vertical ? <PanelRightClose /> : <PanelBottomClose />}
                Hide controls
              </MenuItem>
            </>
          )}
        </MenuContent>
      </Menu>

      {roomy && (
        <Tooltip label="Hide controls" side={flyoutSide}>
          <RailButton
            action={{ id: 'collapse', label: 'Hide controls', icon: vertical ? PanelRightClose : PanelBottomClose, group: '', priority: 0 }}
            onClick={onCollapse}
          />
        </Tooltip>
      )}

      <LinkIndicator side={side} {...link} />
    </nav>
  )
}

function RailSlot({ separator, vertical, children }: { separator: boolean; vertical: boolean; children: ReactNode }) {
  return (
    <>
      {separator && <span aria-hidden className={cn('shrink-0 bg-border', vertical ? 'mx-auto my-1.5 h-px w-6' : 'mx-1.5 h-6 w-px')} />}
      {children}
    </>
  )
}

function RailButton({ action, className, ...props }: { action: RailAction } & ComponentProps<'button'>) {
  const Icon = action.icon
  return (
    <button
      type="button"
      aria-label={action.label}
      aria-pressed={action.pressed ?? undefined}
      disabled={action.disabled}
      {...props}
      className={cn(
        'relative grid size-10 shrink-0 place-items-center rounded-[13px] text-foreground/75 outline-none transition-[background-color,color,scale] duration-150 ease-out',
        'hover:bg-wash hover:text-foreground active:scale-[0.94] focus-visible:ring-3 focus-visible:ring-ring/40 disabled:pointer-events-none disabled:opacity-40',
        'aria-expanded:bg-wash-strong aria-expanded:text-foreground aria-pressed:bg-primary aria-pressed:text-primary-foreground aria-pressed:hover:bg-primary/88',
        className,
      )}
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
    </button>
  )
}

function Flyout({ action, side, anchor }: { action: RailAction; side: 'left' | 'top'; anchor?: React.RefObject<HTMLElement | null> }) {
  return (
    <PopoverContent side={side} align="center" sideOffset={12} anchor={anchor} className={cn('w-64 gap-2.5 p-2.5', action.flyout!.className)}>
      <PopoverTitle className="px-1 pt-0.5">{action.flyout!.title}</PopoverTitle>
      {action.flyout!.content}
    </PopoverContent>
  )
}

const LEVEL_DOT: Record<LinkHealth['level'], string> = {
  connecting: 'bg-muted-foreground/60 animate-pulse',
  good: 'bg-positive',
  fair: 'bg-warning',
  poor: 'bg-negative',
  down: 'bg-negative',
}

// The rail's end: how the link is doing, in two short lines (route, latency).
// Opens the numbers behind it.
function LinkIndicator({ side, health, details, onOpenChange }: { side: RailSide; health: LinkHealth; details: ReactNode; onOpenChange: (open: boolean) => void }) {
  const vertical = side === 'right'
  const tone = health.level === 'fair' ? 'text-warning' : health.level === 'poor' || health.level === 'down' ? 'text-negative' : 'text-foreground'
  return (
    <Popover onOpenChange={onOpenChange}>
      <PopoverTrigger
        aria-label={`${health.summary}${health.latency ? `, ${health.latency}` : ''}. Connection details`}
        className={cn(
          'flex shrink-0 flex-col items-center justify-center gap-[3px] rounded-[13px] outline-none transition-colors duration-150 hover:bg-wash focus-visible:ring-3 focus-visible:ring-ring/40 aria-expanded:bg-wash-strong',
          vertical ? 'h-11 w-10' : 'h-10 w-11',
        )}
      >
        <span className="flex items-center gap-1 text-[9.5px] leading-none font-semibold tracking-[0.02em] text-muted-foreground uppercase">
          <span aria-hidden className={cn('size-[6px] rounded-full', LEVEL_DOT[health.level])} />
          {health.route}
        </span>
        <span className={cn('font-figure text-[10.5px] leading-none', tone)}>
          {health.latency ?? (health.level === 'down' ? 'off' : health.level === 'connecting' ? '···' : 'live')}
        </span>
      </PopoverTrigger>
      <PopoverContent side={vertical ? 'left' : 'top'} align="end" sideOffset={12} className="w-64 gap-2 p-3">
        {details}
      </PopoverContent>
    </Popover>
  )
}

/** Rows for the connection details popover. */
export function LinkDetails({ health, rows, footer }: { health: LinkHealth; rows: [string, ReactNode][]; footer?: ReactNode }) {
  return (
    <>
      <div className="flex items-center gap-2 px-0.5">
        <span aria-hidden className={cn('size-2 rounded-full', LEVEL_DOT[health.level])} />
        <PopoverTitle className="min-w-0 flex-1 truncate">{health.summary}</PopoverTitle>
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
