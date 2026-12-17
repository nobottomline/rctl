import { useId } from "react"
import { cn } from "@/lib/utils"

/**
 * The rctl mark: a device with a touch on its screen, cut by one diagonal
 * seam where the relay carries the session across.
 */
export function Logo({
  className,
  tile = true,
}: {
  className?: string
  tile?: boolean
}) {
  const mask = useId()
  return (
    <svg viewBox="0 0 64 64" className={cn("shrink-0", className)} aria-hidden>
      <defs>
        <mask id={mask}>
          <rect width="64" height="64" fill="#fff" />
          <path d="M6 46 L58 25.2" stroke="#000" strokeWidth="3.6" />
        </mask>
      </defs>
      {tile && <rect width="64" height="64" rx="14" fill="#0C0B0A" />}
      <g mask={`url(#${mask})`} fill={tile ? "#EC9468" : "currentColor"}>
        <path
          fillRule="evenodd"
          d="M27 9h10a8 8 0 0 1 8 8v30a8 8 0 0 1-8 8H27a8 8 0 0 1-8-8V17a8 8 0 0 1 8-8Zm5 10a7 7 0 1 0 0 14 7 7 0 0 0 0-14Z"
        />
        <circle cx="32" cy="26" r="3" />
      </g>
    </svg>
  )
}

/** Mark + wordmark lockup for wide places (expanded sidebar, sign-in). */
export function Wordmark({ className }: { className?: string }) {
  return (
    <span className={cn("inline-flex items-center gap-2.5", className)}>
      <Logo className="size-7" />
      <span className="text-[17px] font-semibold tracking-[-0.03em] text-foreground">
        rctl
      </span>
    </span>
  )
}
