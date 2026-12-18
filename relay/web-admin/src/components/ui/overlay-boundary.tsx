import { createContext, useContext, useRef, type ReactNode } from "react"

/**
 * The surface a floating layer must stay inside: the dialog, alert dialog,
 * sheet or drawer it was opened from. Menus, selects, popovers and pickers
 * pass it to their positioner as the collision boundary, so they flip,
 * shift or shrink to fit inside that surface instead of spilling past its
 * edges. Null outside any such surface (the viewport is the boundary).
 *
 * Passed as a stable ref so opening a modal never triggers a second
 * synchronous render when its popup ref attaches.
 */
const OverlayBoundaryContext = createContext<{
  readonly current: HTMLElement | null
} | null>(null)

export function useOverlayBoundary(): HTMLElement | null {
  const ref = useContext(OverlayBoundaryContext)
  // eslint-disable-next-line react-hooks/refs -- populated when the modal surface mounts before floating children open
  return ref?.current ?? null
}

/** Whether a floating layer is rendered inside a modal surface. */
export function useInOverlayBoundary(): boolean {
  return useContext(OverlayBoundaryContext) !== null
}

/** Stable ref for the surface element, avoiding a re-render on open. */
export function useBoundaryRef<T extends HTMLElement = HTMLDivElement>() {
  return useRef<T | null>(null)
}

export function OverlayBoundary({
  boundaryRef,
  children,
}: {
  boundaryRef: { readonly current: HTMLElement | null }
  children: ReactNode
}) {
  return (
    <OverlayBoundaryContext.Provider value={boundaryRef}>
      {children}
    </OverlayBoundaryContext.Provider>
  )
}

/**
 * Positioner props for a floating layer: it stays inside the surface it was
 * opened from (the viewport outside one) and keeps a gap from its edge, so
 * it never touches a dialog's rounded corner. Base UI then flips the layer
 * to the side with room, shifts it along the edge, and reports the room
 * left as `--available-height`, which lists use to shrink and scroll.
 */
export function useCollisionBounds() {
  const boundary = useOverlayBoundary()
  return {
    collisionBoundary: boundary ?? "clipping-ancestors",
    collisionPadding: 8,
  } as const
}
