import { createContext, useContext, useState, type ReactNode } from "react"
import { createPortal } from "react-dom"

const DockContext = createContext<HTMLElement | null>(null)

/**
 * The strip along the bottom of the screen where selection bars float,
 * centred on the page beside the sidebar: it spans --page-left to
 * --page-right (index.css) and slides with the sidebar's edge.
 *
 * Render it inside SidebarProvider, around the sidebar and its inset (they stay
 * siblings). The strip sits outside the page's <main>, a query container:
 * before 18.4, Safari pinned fixed boxes inside one to the container, not the
 * screen (WebKit bug 284945). Nothing between it and the page may become a
 * containing block either (transform, filter, contain, container-type).
 *
 * The offset follows the desktop sidebar only while it is there; on a phone
 * the strip sits above the tab bar.
 */
export function SelectionDockProvider({ children }: { children: ReactNode }) {
  const [host, setHost] = useState<HTMLElement | null>(null)
  return (
    <DockContext.Provider value={host}>
      {children}
      <div
        ref={setHost}
        data-slot="selection-dock"
        className="pointer-events-none fixed inset-x-0 bottom-[calc(5rem+env(safe-area-inset-bottom))] z-40 flex justify-center pr-[max(0.75rem,env(safe-area-inset-right))] pl-[max(0.75rem,env(safe-area-inset-left))] transition-[left,right] duration-(--sidebar-duration) ease-(--sidebar-ease) *:pointer-events-auto empty:hidden motion-reduce:transition-none md:right-[var(--page-right,0px)] md:bottom-6 md:left-[var(--page-left,0px)] md:px-6"
      />
    </DockContext.Provider>
  )
}

/** Shows a selection bar in the dock; only the bar itself takes clicks. */
export function SelectionDock({ children }: { children: ReactNode }) {
  const host = useContext(DockContext)
  return host ? createPortal(children, host) : null
}
