import { useEffect, useState } from 'react'
import { TriangleAlert } from 'lucide-react'
import type { LinkHealth } from '../../lib/link'

const SHOW_MS = 6000

// When the link turns bad, one line says why for a few seconds, in the
// stage's corner next to the rail's foot: never over the device's status bar,
// never in the way of a touch (it takes no pointer events). The status block
// keeps the state after it fades.
export function LinkNotice({ health }: { health: LinkHealth }) {
  const bad = health.level === 'fair' || health.level === 'poor' || health.level === 'down'
  const reason = bad ? health.reason : null
  // A new kind of trouble shows the notice again; the same one with a new
  // round-trip figure only updates the text.
  const kind = reason?.replace(/\d+/g, '#') ?? null
  const [shown, setShown] = useState(false)
  useEffect(() => {
    setShown(!!kind)
    if (!kind) return
    const timer = window.setTimeout(() => setShown(false), SHOW_MS)
    return () => clearTimeout(timer)
  }, [kind])
  return (
    <div role="status" aria-live="polite" className="pointer-events-none absolute right-3 bottom-3 z-[5] flex max-w-[calc(100%-24px)] justify-end">
      {shown && reason && (
        <p data-link-notice className="stage-pin animate-rise flex min-w-0 items-center gap-2 rounded-full py-1.5 pr-3.5 pl-2.5 text-[12px] font-medium text-[#f5d58a]">
          <TriangleAlert aria-hidden className="size-3.5 shrink-0" />
          <span className="min-w-0 truncate">{reason}</span>
        </p>
      )}
    </div>
  )
}
