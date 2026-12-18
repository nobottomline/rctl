import { X } from 'lucide-react'
import { createContext, useContext, useEffect, useId, useRef, type KeyboardEvent as ReactKeyboardEvent, type ReactNode } from 'react'
import { cn } from '../lib/cn'
import { Button } from './ui/button'

// Shared dialog plumbing: topmost-dialog Escape rule, a Tab focus trap
// (including <summary> elements and native video controls), focus moved in on
// open, and focus restored on close to the opener — or, when the opener is
// already gone (menu items unmount with their overlay), to the nearest still-visible dialog's
// title, falling back to the docked panel's title and then the device screen.
function visibleDialogs(): HTMLElement[] {
  return [...document.querySelectorAll<HTMLElement>('[role="dialog"]:not([hidden])')]
    .filter((dialog) => !dialog.closest('[hidden]') && dialog.getClientRects().length > 0)
}

function restoreFocusTo(opener: HTMLElement | null) {
  if (opener && opener !== document.body && opener.isConnected && opener.getClientRects().length > 0) {
    opener.focus()
    return
  }
  // Effect cleanups flush after the DOM removal, so the dialog that just
  // closed is already detached: the last remaining visible dialog is the
  // sheet it was stacked on (or a sibling overlay above one).
  const dialogs = visibleDialogs()
  for (const dialog of [...dialogs].reverse()) {
    const title = dialog.querySelector<HTMLElement>('[data-sheet-title]')
    if (title) {
      title.focus()
      return
    }
    dialog.focus()
    if (document.activeElement !== document.body) return
  }
  // No dialog left: the docked panel, if one is open, then the device screen.
  ;(document.querySelector<HTMLElement>('[data-local-ui] [data-sheet-title]') ??
    document.querySelector<HTMLElement>('[aria-label="Device screen"]'))?.focus()
}

// Tab-cycle members: real interactive elements only. Full-screen backdrops
// and programmatic focus targets (title) carry tabIndex=-1 and are excluded
// from the cycle; the focus-in step selects them explicitly instead.
const FOCUSABLE = 'button:not(:disabled), a[href], input:not(:disabled), select:not(:disabled), textarea:not(:disabled), video[controls], summary, [tabindex="0"]'

// querySelectorAll matches CSS selectors, not the tabindex DOM property. The
// exclusion is the explicit tabindex="-1" ATTRIBUTE (backdrops, titles) — a
// WebKit <video controls> reports tabIndex -1 without any attribute and must
// stay in the cycle.
function focusCycle(surface: HTMLElement): HTMLElement[] {
  return [...surface.querySelectorAll<HTMLElement>(FOCUSABLE)]
    .filter((element) => element.getClientRects().length > 0 && element.getAttribute('tabindex') !== '-1')
}

function useDialogKeys(
  surface: React.RefObject<HTMLElement | null>,
  onClose: () => void,
  guardClose?: () => boolean,
  active = true,
) {
  // The listener is registered once while active; keep the callbacks current
  // across renders so guardClose sees the busy/deleting/removing state of the
  // render that actually matters, not the first one.
  const onCloseRef = useRef(onClose)
  onCloseRef.current = onClose
  const guardRef = useRef(guardClose)
  guardRef.current = guardClose
  useEffect(() => {
    if (!active) return
    const opener = document.activeElement as HTMLElement | null
    if (surface.current) {
      const focusables = focusCycle(surface.current)
      const heading = surface.current.querySelector<HTMLElement>('[data-sheet-title]')
      ;(heading ?? focusables[0] ?? surface.current).focus()
    }
    // Keyboard plumbing lives at document level (bubble phase): keys can
    // originate outside the dialog once focus falls to <body> after a control
    // unmounts (e.g. a Retry button that disappeared). Capture-phase
    // listeners — Radix menus consume Escape/Tab there — run first, and this
    // listener honors their preventDefault.
    const onKey = (event: KeyboardEvent) => {
      if (event.defaultPrevented) return // a child widget already consumed the key
      const current = surface.current
      if (!current || current.closest('[hidden]') || current.getClientRects().length === 0) return
      const dialogs = visibleDialogs()
      if (dialogs[dialogs.length - 1] !== current) return
      if (event.key === 'Escape') {
        // Nested overlays stack above their sheet: only the topmost visible
        // dialog reacts to Escape, so a confirm dialog closes by itself and
        // never its parent. The key is absorbed even when a destructive
        // request in flight refuses the close — no other layer may act on it.
        event.preventDefault()
        const guard = guardRef.current
        if (guard && !guard()) return
        onCloseRef.current()
        return
      }
      if (event.key !== 'Tab') return
      const elements = surface.current ? focusCycle(surface.current) : []
      if (!elements.length) {
        // Every control may be disabled while a destructive request runs: Tab
        // must not leave the modal, so the dialog container holds focus.
        event.preventDefault()
        surface.current?.focus()
        return
      }
      const first = elements[0]
      const last = elements[elements.length - 1]
      const active = document.activeElement as HTMLElement | null
      const inside = active !== null && elements.includes(active)
      if (event.shiftKey ? (active === first || !inside) : (active === last || !inside)) {
        event.preventDefault()
        ;(event.shiftKey ? last : first).focus()
      }
    }
    document.addEventListener('keydown', onKey)
    return () => {
      document.removeEventListener('keydown', onKey)
      restoreFocusTo(opener)
    }
    // The surface ref is stable for the lifetime of the overlay.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [active])
}

// A modal overlay stacked on top of a Sheet (confirm dialogs, media viewer,
// camera view): full dialog semantics so Escape and keyboard navigation stay
// inside the overlay and never leak to the parent sheet.
export function DialogOverlay({
  onClose,
  className,
  'aria-label': ariaLabel,
  guardClose,
  children,
}: {
  onClose: () => void
  className?: string
  'aria-label'?: string
  /** Return false to refuse Escape dismissal (e.g. while a destructive request is in flight). */
  guardClose?: () => boolean
  children: ReactNode
}) {
  const surface = useRef<HTMLDivElement>(null)
  useDialogKeys(surface, onClose, guardClose)
  return (
    <div
      ref={surface}
      role="dialog"
      aria-modal="true"
      aria-label={ariaLabel}
      tabIndex={-1}
      className={cn('outline-none', className)}
    >
      {children}
    </div>
  )
}

// Inside the owner's split view a Sheet is not an overlay: it fills the panel
// beside the live screen (components/StageLayout), so the device stays
// visible and usable while the panel is open. Docked, it is a labelled region,
// not a modal: no backdrop, no focus trap (the rail and the screen stay one
// Tab or tap away), and Escape closes it only while focus is inside it.
export const SheetDock = createContext(false)

function DockedSheet({
  title,
  onClose,
  toolbar,
  children,
  active,
}: {
  title: ReactNode
  onClose: () => void
  toolbar?: ReactNode
  children: ReactNode
  active: boolean
}) {
  const region = useRef<HTMLElement>(null)
  const titleId = useId()
  useEffect(() => {
    if (!active) return
    const opener = document.activeElement as HTMLElement | null
    region.current?.querySelector<HTMLElement>('[data-sheet-title]')?.focus({ preventScroll: true })
    return () => {
      if (opener && opener !== document.body && opener.isConnected && opener.getClientRects().length > 0) opener.focus({ preventScroll: true })
      else document.querySelector<HTMLElement>('[aria-label="Device screen"]')?.focus({ preventScroll: true })
    }
  }, [active])
  const onKeyDown = (event: ReactKeyboardEvent<HTMLElement>) => {
    if (event.key !== 'Escape' || event.defaultPrevented) return
    // A confirmation or viewer stacked on this panel owns its own Escape.
    const target = event.target as HTMLElement
    const overlay = target.closest('[role="dialog"]')
    if (overlay && region.current?.contains(overlay)) return
    event.preventDefault()
    onClose()
  }
  return (
    <section
      ref={region}
      aria-labelledby={titleId}
      data-local-ui
      tabIndex={-1}
      onKeyDown={onKeyDown}
      className="glass-panel animate-appear flex h-full min-h-0 w-full flex-col overflow-hidden rounded-2xl text-popover-foreground outline-none"
    >
      <header className="flex h-12 shrink-0 items-center gap-2 pr-2 pl-4">
        <div id={titleId} data-sheet-title tabIndex={-1} className="mr-auto min-w-0 truncate text-[15px] font-semibold tracking-[-0.015em] outline-none">{title}</div>
        <Button variant="ghost" size="icon" onClick={onClose} aria-label="Close panel" className="text-muted-foreground hover:text-foreground">
          <X />
        </Button>
      </header>
      {toolbar && <div className="shrink-0 border-b border-border px-3 pb-2.5">{toolbar}</div>}
      <div className="min-h-0 flex-1 overflow-y-auto overscroll-contain">{children}</div>
    </section>
  )
}

// Responsive overlay surface: a centered floating card on desktop, a full-height
// bottom sheet on mobile. Themed glass (lib/theme) so it follows the chosen
// theme; it never blurs the video beneath (index.css). Shared by every panel so
// they are consistent rather than ad-hoc fullscreen screens. Modal semantics
// follow the guest panels: role="dialog" + focus trap on Tab, Escape closes, and
// focus returns to the element that opened the sheet.
export function Sheet({
  title,
  onClose,
  toolbar,
  children,
  dim = true,
  wide = false,
  active = true,
}: {
  title: ReactNode
  onClose: () => void
  toolbar?: ReactNode
  children: ReactNode
  dim?: boolean // focused tasks dim the video
  wide?: boolean // content-dense panels (Console) get a wider desktop card
  active?: boolean // false while kept mounted inside a hidden container
}) {
  const docked = useContext(SheetDock)
  if (docked) return <DockedSheet title={title} onClose={onClose} toolbar={toolbar} active={active}>{children}</DockedSheet>
  return <OverlaySheet title={title} onClose={onClose} toolbar={toolbar} dim={dim} wide={wide} active={active}>{children}</OverlaySheet>
}

function OverlaySheet({
  title,
  onClose,
  toolbar,
  children,
  dim,
  wide,
  active,
}: {
  title: ReactNode
  onClose: () => void
  toolbar?: ReactNode
  children: ReactNode
  dim: boolean
  wide: boolean
  active: boolean
}) {
  const dialog = useRef<HTMLDivElement>(null)
  // Sheets stack (a control-center sheet under a task sheet), so each needs
  // its own title id for aria-labelledby.
  const titleId = useId()
  useDialogKeys(dialog, onClose, undefined, active)

  return (
    <div className="fixed inset-0 z-40 flex flex-col sm:items-center sm:justify-center sm:p-4">
      <button
        tabIndex={-1}
        aria-label="Close"
        onClick={onClose}
        className={cn('absolute inset-0 cursor-default', dim ? 'animate-appear bg-black/50' : 'bg-transparent')}
      />
      <div
        ref={dialog}
        role={active ? 'dialog' : undefined}
        aria-modal={active ? 'true' : undefined}
        aria-labelledby={active ? titleId : undefined}
        tabIndex={-1}
        className={cn(
          'glass-panel animate-rise relative z-10 mt-auto flex h-[88dvh] w-full flex-col overflow-hidden rounded-t-3xl text-popover-foreground outline-none',
          'sm:mt-0 sm:h-auto sm:max-h-[min(85dvh,720px)] sm:rounded-3xl',
          wide ? 'sm:w-[46rem]' : 'sm:w-[28rem]',
        )}
      >
        <header className="flex h-13 shrink-0 items-center gap-2 pr-2.5 pl-4">
          <div id={titleId} data-sheet-title tabIndex={-1} className="mr-auto min-w-0 truncate text-[15px] font-semibold tracking-[-0.015em] outline-none">{title}</div>
          <Button variant="ghost" size="icon" onClick={onClose} aria-label="Close" className="text-muted-foreground hover:text-foreground">
            <X />
          </Button>
        </header>
        {toolbar && <div className="shrink-0 border-b border-border px-3 pb-2.5">{toolbar}</div>}
        <div
          className="min-h-0 flex-1 overflow-y-auto overscroll-contain"
          style={{ paddingBottom: 'env(safe-area-inset-bottom)' }}
        >
          {children}
        </div>
      </div>
    </div>
  )
}

// A confirmation stacked on a sheet: the question, what it does, and the two
// answers. The destructive answer is tinted, never the default button; Escape
// and the backdrop cancel unless the request is already running.
export function ConfirmDialog({
  title,
  icon,
  children,
  error,
  busy,
  confirmLabel,
  busyLabel,
  onCancel,
  onConfirm,
  className,
  'aria-label': ariaLabel,
}: {
  title: ReactNode
  icon?: ReactNode
  children: ReactNode
  error?: string
  busy: boolean
  confirmLabel: string
  busyLabel: string
  onCancel: () => void
  onConfirm: () => void
  className?: string // stacking order above the sheet it belongs to
  'aria-label': string
}) {
  return (
    <DialogOverlay onClose={onCancel} guardClose={() => !busy} className={cn('fixed inset-0 z-[70] flex items-center justify-center p-5', className)} aria-label={ariaLabel}>
      <button tabIndex={-1} className="animate-appear absolute inset-0 cursor-default bg-black/45" aria-label="Cancel" onClick={onCancel} />
      <div className="glass-panel animate-pop relative z-10 w-full max-w-sm rounded-3xl p-5 text-popover-foreground">
        <div className="flex items-center gap-2.5">
          {icon && <span className="grid size-8 shrink-0 place-items-center rounded-full bg-destructive/12 text-destructive [&_svg]:size-4">{icon}</span>}
          <h2 className="min-w-0 text-[16px] leading-tight font-semibold tracking-[-0.015em] [overflow-wrap:anywhere]">{title}</h2>
        </div>
        <div className="mt-2.5 text-[13px] leading-relaxed text-muted-foreground">{children}</div>
        {error && <p role="alert" className="mt-3 font-figure text-[12px] text-destructive">{error}</p>}
        <div className="mt-5 flex flex-col-reverse gap-2 sm:flex-row sm:justify-end">
          <Button variant="secondary" onClick={onCancel} disabled={busy}>Cancel</Button>
          <Button variant="destructive" onClick={onConfirm} disabled={busy}>{busy ? busyLabel : confirmLabel}</Button>
        </div>
      </div>
    </DialogOverlay>
  )
}
