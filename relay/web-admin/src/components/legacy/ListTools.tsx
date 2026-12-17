import { useLayoutEffect, useRef, type ReactNode } from 'react'
import { useVirtualizer } from '@tanstack/react-virtual'
import { Tabs, TabsList, TabsTrigger } from '@/components/ui/tabs'
import { cn } from '@/lib/utils'

// List furniture of the older panels, kept to their props and drawn in the
// new style. New pages use components/app/list (window-virtualized lists,
// toolbar, rows with menus) instead.

export type SegmentOption<K extends string> = { key: K; label: string; count: number }

export function SegmentedFilter<K extends string>({ value, options, onChange, trailing }: {
  value: K
  options: SegmentOption<K>[]
  onChange: (key: K) => void
  trailing?: ReactNode
}) {
  return (
    <div className="flex items-center justify-between gap-3 px-5 py-2.5">
      <Tabs value={value} onValueChange={(v) => onChange(v as K)}>
        <TabsList>
          {options.map((option) => (
            <TabsTrigger key={option.key} value={option.key}>
              {option.label}
              <span className="font-figure text-[11px] text-muted-foreground">{option.count}</span>
            </TabsTrigger>
          ))}
        </TabsList>
      </Tabs>
      {trailing}
    </div>
  )
}

const EASE = 'cubic-bezier(0.32, 0.72, 0, 1)'

/**
 * Glides its own height to whatever its content measures. The first paint
 * is not animated, and reduced motion turns the glide off.
 */
export function AnimatedHeight({ children, className }: { children: ReactNode; className?: string }) {
  const outer = useRef<HTMLDivElement>(null)
  const inner = useRef<HTMLDivElement>(null)
  useLayoutEffect(() => {
    const box = outer.current
    const content = inner.current
    if (!box || !content) return
    let height = content.offsetHeight
    const reduce = window.matchMedia('(prefers-reduced-motion: reduce)')
    const observer = new ResizeObserver(() => {
      const next = content.offsetHeight
      if (Math.abs(next - height) < 1) return
      if (!reduce.matches) box.animate([{ height: `${height}px` }, { height: `${next}px` }], { duration: 300, easing: EASE })
      height = next
    })
    observer.observe(content)
    return () => observer.disconnect()
  }, [])
  return (
    <div ref={outer} className={cn('overflow-hidden', className)}>
      <div ref={inner} className="relative">{children}</div>
    </div>
  )
}

/** Fades the incoming view in; the outgoing one leaves at once. */
export function ViewSwitch({ viewKey, children }: { viewKey: string; children: ReactNode }) {
  return (
    <div key={viewKey} className="w-full animate-in overflow-hidden duration-150 fade-in-0">
      {children}
    </div>
  )
}

/**
 * A windowed list in its own bounded scroll region: only the rows in view
 * exist in the DOM. Row heights are measured, so rows may differ.
 */
export function WindowedList<T>({ items, getKey, estimateSize = 60, renderRow }: {
  items: T[]
  getKey: (item: T) => string
  estimateSize?: number
  renderRow: (item: T, index: number) => ReactNode
}) {
  const scrollRef = useRef<HTMLDivElement>(null)
  // eslint-disable-next-line react-hooks/incompatible-library -- the virtualizer is read during render by design
  const virt = useVirtualizer({
    count: items.length,
    getScrollElement: () => scrollRef.current,
    estimateSize: () => estimateSize,
    overscan: 8,
    getItemKey: (index) => getKey(items[index]),
  })
  return (
    <div ref={scrollRef} className="max-h-[26rem] overflow-x-hidden overflow-y-auto overscroll-contain px-3">
      <ul role="list" className="relative w-full" style={{ height: `${virt.getTotalSize()}px` }}>
        {virt.getVirtualItems().map((row) => (
          <li
            key={row.key}
            ref={virt.measureElement}
            data-index={row.index}
            className="absolute top-0 left-0 w-full border-b border-foreground/8 last:border-b-0"
            style={{ transform: `translateY(${row.start}px)` }}
          >
            {renderRow(items[row.index], row.index)}
          </li>
        ))}
      </ul>
    </div>
  )
}

export function ListEmpty({ icon, children }: { icon: ReactNode; children: ReactNode }) {
  return (
    <div className="px-5 py-10 text-center">
      <div className="mx-auto flex size-10 items-center justify-center rounded-lg bg-wash text-muted-foreground">{icon}</div>
      <p className="mt-3 text-[13px] text-muted-foreground">{children}</p>
    </div>
  )
}

export function ListFootnote({ children }: { children: ReactNode }) {
  return <p className="border-t border-foreground/8 px-5 py-2.5 text-[12px] leading-relaxed text-muted-foreground">{children}</p>
}
