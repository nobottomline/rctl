import { CheckIcon, CopyIcon } from "lucide-react"
import { useEffect, useRef, useState, type ReactNode } from "react"
import { toast } from "@/lib/toast"
import { Button } from "@/components/ui/button"
import { copyText } from "@/lib/clipboard"
import { cn } from "@/lib/utils"

/** The copy icon turns into a check for a moment, then back. */
export function useCopied(ms = 1600) {
  const [copied, setCopied] = useState(false)
  const timer = useRef<ReturnType<typeof setTimeout>>(undefined)
  useEffect(() => () => clearTimeout(timer.current), [])
  const flash = () => {
    setCopied(true)
    clearTimeout(timer.current)
    timer.current = setTimeout(() => setCopied(false), ms)
  }
  return { copied, flash }
}

/**
 * Copies, and says so when it could not: one notice, replaced rather than
 * stacked when it comes again. Every copy in the app goes through it, so
 * they all fail the same way.
 *
 * It fails when the text had to come from the server first and the browser
 * no longer counts the click by the time it arrives (Safari on a server
 * reached over plain HTTP). The notice then shows the text with a Copy
 * button: a press of its own, which the browser does count. A secret is
 * never shown or kept in a notice; its own panel still has it.
 */
export function useCopyText() {
  return async (
    value: string | Promise<string>,
    {
      now,
      secret,
      failed,
    }: {
      /** The value as it stands at the click; see `copyText`. */
      now?: string | null
      /** Never put the value in a notification. */
      secret?: boolean
      /** What to say instead of the default when it cannot be copied. */
      failed?: string
    } = {}
  ) => {
    if (await copyText(value, { now })) return true
    // A value that failed to arrive has said why already.
    const shown = await Promise.resolve(value).catch(() => null)
    if (shown === null) return false
    if (secret || failed)
      toast(failed ?? "Could not copy. Copy it from the panel instead.", { id: COPY_FAILED })
    else
      toast("Copy this by hand", {
        id: COPY_FAILED,
        description: shown,
        // Long enough to copy it by hand too; it can be closed sooner.
        duration: 20_000,
        action: {
          label: "Copy",
          onClick: (event) => {
            // Stays open: it turns into "Copied", or keeps the text there
            // to be selected by hand.
            event.preventDefault()
            void copyText(shown).then(
              (ok) =>
                ok &&
                toast.success("Copied", {
                  id: COPY_FAILED,
                  description: undefined,
                  action: undefined,
                })
            )
          },
        },
      })
    return false
  }
}

const COPY_FAILED = "copy-failed"

/**
 * Copy and check icons in one place, crossfading. The check is green on a
 * light button; on a dark one it keeps the label's colour.
 */
export function CopyGlyph({
  copied,
  tone = "positive",
}: {
  copied: boolean
  tone?: "positive" | "current"
}) {
  return (
    <span className="relative inline-grid size-4 place-items-center">
      <CopyIcon
        className={cn(
          "col-start-1 row-start-1 size-4 transition-[opacity,scale] duration-200 ease-out",
          copied ? "scale-50 opacity-0" : "scale-100 opacity-100"
        )}
      />
      <CheckIcon
        className={cn(
          "col-start-1 row-start-1 size-4 transition-[opacity,scale] duration-200 ease-out",
          tone === "positive" && "text-positive",
          copied ? "scale-100 opacity-100" : "scale-50 opacity-0"
        )}
      />
    </span>
  )
}

/**
 * Copies `value`. As an icon button by default; with `children`, a labelled
 * button. Either way only the icon answers (copy turns into a check); the
 * label stays put, and screen readers hear "Copied".
 */
export function CopyButton({
  value,
  now,
  label,
  children,
  className,
  variant = "ghost",
  size,
  secret,
  disabled,
}: {
  value: string | (() => string | Promise<string>)
  /**
   * For a `value` that has to be fetched: what it is expected to be, copied
   * at once where the clipboard cannot wait (see `copyText`).
   */
  now?: string | null
  /** What is copied, for screen readers ("Copy link"). */
  label: string
  children?: ReactNode
  className?: string
  variant?: "ghost" | "outline" | "default"
  size?: "default" | "sm" | "icon-sm" | "icon"
  /** Never put the value in a notification (it is a secret). */
  secret?: boolean
  disabled?: boolean
}) {
  const { copied, flash } = useCopied()
  const copy = useCopyText()
  const onClick = async () => {
    const text = typeof value === "string" ? value : value()
    if (await copy(text, { now, secret })) flash()
  }
  return (
    <>
      <Button
        type="button"
        variant={variant}
        size={size ?? (children ? "sm" : "icon-sm")}
        className={className}
        // The name stays what the button does; "Copied" is announced beside
        // it, outside the button, so the name never changes.
        aria-label={children ? undefined : label}
        title={children ? undefined : label}
        disabled={disabled}
        onClick={onClick}
      >
        <CopyGlyph
          copied={copied}
          tone={variant === "default" ? "current" : "positive"}
        />
        {children}
      </Button>
      <span aria-live="polite" className="sr-only">
        {copied ? "Copied" : ""}
      </span>
    </>
  )
}
