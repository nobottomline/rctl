import {
  useCallback,
  useLayoutEffect,
  useRef,
  useState,
  type KeyboardEvent,
  type ReactNode,
} from "react"
import { cn } from "../../lib/cn"

/**
 * A single choice among a few, as one control: a surface glides to the
 * chosen option (no layout jump), arrow keys move the choice (a radio
 * group), and reduced motion turns the glide off.
 *
 * `chips` is the same control laid out as wrapping filter chips.
 */
export function Segmented<T extends string>({
  value,
  onChange,
  options,
  label,
  variant = "segmented",
  className,
  onIntent,
}: {
  value: T
  onChange: (value: T) => void
  options: { value: T; label: ReactNode }[]
  /** What the choice is about, for assistive technology. */
  label: string
  variant?: "segmented" | "chips"
  className?: string
  /**
   * An option is about to be chosen: the press has begun, or it took focus.
   * Not a pointer passing over it, since what this starts may be expensive.
   */
  onIntent?: (value: T) => void
}) {
  const root = useRef<HTMLDivElement>(null)
  const items = useRef(new Map<T, HTMLButtonElement>())
  const [box, setBox] = useState<{
    left: number
    top: number
    width: number
    height: number
  } | null>(null)
  // No glide on the first placement: it would slide in from the corner.
  const [settled, setSettled] = useState(false)

  const measure = useCallback(() => {
    const el = items.current.get(value)
    if (!el) return setBox(null)
    setBox({
      left: el.offsetLeft,
      top: el.offsetTop,
      width: el.offsetWidth,
      height: el.offsetHeight,
    })
  }, [value])

  useLayoutEffect(() => {
    measure()
    const frame = requestAnimationFrame(() => setSettled(true))
    const observer = new ResizeObserver(measure)
    if (root.current) observer.observe(root.current)
    return () => {
      cancelAnimationFrame(frame)
      observer.disconnect()
    }
  }, [measure])

  const move = (event: KeyboardEvent, from: number) => {
    const step =
      event.key === "ArrowRight" || event.key === "ArrowDown"
        ? 1
        : event.key === "ArrowLeft" || event.key === "ArrowUp"
          ? -1
          : 0
    if (!step) return
    event.preventDefault()
    const next = options[(from + step + options.length) % options.length]
    onChange(next.value)
    items.current.get(next.value)?.focus()
  }

  const chips = variant === "chips"
  return (
    <div
      ref={root}
      role="radiogroup"
      aria-label={label}
      className={cn(
        "relative",
        chips
          ? "flex flex-wrap gap-1.5"
          : "inline-flex items-center rounded-full bg-wash p-0.5",
        className
      )}
    >
      {box && (
        <span
          aria-hidden
          className={cn(
            "pointer-events-none absolute z-0",
            settled &&
              "transition-[left,top,width,height] duration-300 ease-[cubic-bezier(0.32,0.72,0,1)] motion-reduce:transition-none",
            chips
              ? "rounded-full bg-foreground"
              : "rounded-full bg-card shadow-lift dark:bg-wash-strong dark:shadow-none"
          )}
          style={box}
        />
      )}
      {options.map((option, index) => {
        const active = option.value === value
        return (
          <button
            key={option.value}
            ref={(el) => {
              if (el) items.current.set(option.value, el)
              else items.current.delete(option.value)
            }}
            type="button"
            role="radio"
            aria-checked={active}
            tabIndex={active ? 0 : -1}
            onClick={() => onChange(option.value)}
            onKeyDown={(e) => move(e, index)}
            onPointerDown={
              onIntent && !active ? () => onIntent(option.value) : undefined
            }
            onFocus={
              onIntent && !active ? () => onIntent(option.value) : undefined
            }
            className={cn(
              "relative z-10 rounded-full whitespace-nowrap transition-colors outline-none focus-visible:ring-3 focus-visible:ring-ring/40",
              chips
                ? "border border-transparent px-2.5 py-1 text-[12px]"
                : "h-7 px-3 text-[13px]",
              !active && "text-muted-foreground hover:text-foreground",
              chips && !active && "bg-wash hover:bg-wash-strong",
              active && (chips ? "text-background" : "text-foreground")
            )}
          >
            {option.label}
          </button>
        )
      })}
    </div>
  )
}
