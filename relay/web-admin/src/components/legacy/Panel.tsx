import { createContext, useContext, type ReactNode } from 'react'
import { cn } from '@/lib/utils'

// The card the older feature panels draw themselves in. A page that already
// shows the panel's title in its PageHeader wraps the panel in
// <EmbeddedPanel>, and the card keeps only the panel's actions.
// New pages lay out with PageHeader, Section and the list tools instead.

const Embedded = createContext(false)

export function EmbeddedPanel({ children }: { children: ReactNode }) {
  return <Embedded.Provider value>{children}</Embedded.Provider>
}

export function Panel({ title, subtitle, action, children, className }: {
  title?: string
  subtitle?: string
  action?: ReactNode
  children: ReactNode
  className?: string
}) {
  const embedded = useContext(Embedded)
  const head = embedded ? action : title || action
  return (
    <section className={cn('overflow-hidden rounded-2xl card-surface', className)}>
      {head && (
        <div className="flex flex-wrap items-center justify-between gap-3 border-b border-foreground/8 px-5 py-3.5">
          <div className="min-w-0">
            {!embedded && title && <h2 className="text-[14px] font-semibold tracking-[-0.01em]">{title}</h2>}
            {!embedded && subtitle && <p className="mt-0.5 text-[12.5px] text-muted-foreground">{subtitle}</p>}
          </div>
          {action}
        </div>
      )}
      {children}
    </section>
  )
}
