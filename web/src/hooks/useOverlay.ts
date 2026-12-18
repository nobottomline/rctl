import { useEffect, useRef, useSyncExternalStore, type RefObject } from 'react'
import { holdOverlay, openOverlays, subscribeOverlays, closedFromStage } from '../lib/overlays'
import { deviceScreen } from '../lib/modality'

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
 * Where focus goes when an overlay closes: the device screen when a press on
 * the stage closed it (keys belong to the device again), otherwise what the
 * overlay asked for (Base UI's default: its trigger).
 */
export function overlayFinalFocus<T>(requested: boolean | RefObject<HTMLElement | null> | ((type: T) => Focus) | undefined) {
  return (type: T): Focus => {
    if (closedFromStage()) return deviceScreen() ?? true
    if (typeof requested === 'function') return requested(type)
    if (requested && typeof requested === 'object') return requested.current
    return requested ?? true
  }
}
