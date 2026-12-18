import { useLayoutEffect, useRef, useState, type ReactNode } from "react"
import { Logo } from "./logo"
import { Silk } from "./silk"

export function AuthCard({
  title,
  subtitle,
  children,
  footer,
  steady = false,
}: {
  title: string
  subtitle: string
  children: ReactNode
  footer?: ReactNode
  /**
   * Center the card once, then keep its top still so a section that unfolds
   * grows downward instead of pushing everything above it up.
   */
  steady?: boolean
}) {
  const column = useRef<HTMLDivElement>(null)
  const [top, setTop] = useState<number | null>(null)

  useLayoutEffect(() => {
    if (!steady) return
    let width = 0
    const place = () => {
      // Phones resize the viewport as the address bar and keyboard come and
      // go; only a new width is a new layout.
      if (window.innerWidth === width) return
      width = window.innerWidth
      const height = column.current?.offsetHeight ?? 0
      // A little above center: where the eye reads "centered", and it
      // leaves room below for the section to unfold.
      setTop(Math.max(32, (window.innerHeight - height) * 0.42))
    }
    place()
    window.addEventListener("resize", place)
    // Growing past the window brings in a classic scrollbar, which would
    // narrow the page and shift the card and the background sideways.
    const root = document.documentElement
    const gutter = root.style.scrollbarGutter
    root.style.scrollbarGutter = "stable"
    return () => {
      window.removeEventListener("resize", place)
      root.style.scrollbarGutter = gutter
    }
  }, [steady])

  const anchored = steady && top !== null
  return (
    <div
      className={
        anchored
          ? "relative flex min-h-svh items-start justify-center overflow-hidden px-4 pb-10"
          : "relative flex min-h-svh items-center justify-center overflow-hidden px-4 py-10"
      }
      style={anchored ? { paddingTop: top } : undefined}
    >
      {/* Sized to the screen, not to this page: when the form grows, a
          canvas that grew with it would rescale the folds mid-animation. */}
      <div className="pointer-events-none fixed inset-x-0 top-0 h-lvh">
        <Silk strength={1.3} />
      </div>
      <div ref={column} className="relative w-full max-w-[22rem]">
        <div className="mb-7">
          <Logo className="mb-6 size-10" />
          <h1 className="text-[28px] leading-tight font-semibold tracking-[-0.03em]">
            {title}
          </h1>
          <p className="mt-1.5 text-[14px] leading-relaxed text-muted-foreground">
            {subtitle}
          </p>
        </div>
        <div className="rounded-3xl glass-panel p-6">{children}</div>
        <p className="mt-6 text-[12px] text-muted-foreground">
          {footer ?? "rctl relay · self-hosted"}
        </p>
      </div>
    </div>
  )
}
