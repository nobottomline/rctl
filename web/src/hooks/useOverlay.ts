import { useCallback, useEffect, useRef, useSyncExternalStore, type RefObject } from 'react'
import { holdOverlay, openOverlays, subscribeOverlays, closedFromStage } from '../lib/overlays'
import { deviceScreen, focusMovedOn } from '../lib/modality'

/** True while any flyout, menu or popover is open (lib/overlays). */
export function useOverlayOpen(): boolean {
  return useSyncExternalStore(subscribeOverlays, () => openOverlays() > 0, () => false)
}

/** Holds the stage guard while `isOpen`; `close` is how a press on the stage closes this overlay. */
export function useOverlay(isOpen: boolean, close: () => void) {
  const closeRef = useRef(close)
  closeRef.current = close
  useEffect(() => {
    if (!isOpen) return
    return holdOverlay(() => closeRef.current())
  }, [isOpen])
}

type Focus = boolean | HTMLElement | null | void

/**
 * Where focus goes when an overlay closes, read once its exit has finished:
 * - the device screen when a press on the stage closed it (keys belong to
 *   the device again);
 * - nowhere when focus has already moved on to something outside the popup
 *   (a field clicked in a panel, the sheet or picker the overlay's item
 *   opened): taking it back would steal it;
 * - otherwise what the overlay asked for (Base UI's default: its trigger).
 * `popup` is the overlay's popup element, kept after it unmounts.
 */
export function overlayFinalFocus<T>(requested: boolean | RefObject<HTMLElement | null> | ((type: T) => Focus) | undefined, popup: RefObject<HTMLElement | null>) {
  return (type: T): Focus => {
    if (closedFromStage()) return deviceScreen() ?? true
    if (focusMovedOn(document.activeElement, document.body, popup.current)) return false
    if (typeof requested === 'function') return requested(type)
    if (requested && typeof requested === 'object') return requested.current
    return requested ?? true
  }
}

/** A ref to an overlay's popup that keeps the element after it unmounts (for overlayFinalFocus). */
export function useLastElement<E extends HTMLElement>() {
  const last = useRef<E | null>(null)
  const ref = useCallback((element: E | null) => {
    if (element) last.current = element
  }, [])
  return [last, ref] as const
}
