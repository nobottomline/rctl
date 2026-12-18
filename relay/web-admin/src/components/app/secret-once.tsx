import { CopyButton } from "@/components/app/copy-button"
import { Button } from "@/components/ui/button"
import { DialogFooter } from "@/components/ui/dialog"
import { cn } from "@/lib/utils"

/**
 * A value shown only once (an enrollment token, a guest link, a pairing secret),
 * whole and as plain text: it wraps instead of being cut, and any part of
 * it can be selected by hand. Copying is a separate button, never inside.
 */
export function SecretText({
  value,
  className,
}: {
  value: string
  className?: string
}) {
  return (
    <div className={cn("rounded-lg bg-wash px-3 py-2.5", className)}>
      <code className="block font-mono text-[12.5px] leading-relaxed break-all select-text">
        {value}
      </code>
    </div>
  )
}

/**
 * The body of a dialog that shows a secret once: the value, then Copy and
 * Done side by side at the same size. Open it with
 * `ResponsiveDialog dismissible={false}` so a press outside cannot lose the
 * only copy; the dialog's title and one line say what it is.
 */
export function SecretOnce({
  secret,
  copyLabel,
  onDone,
}: {
  secret: string
  /** What Copy copies, for screen readers ("Copy link"). */
  copyLabel: string
  onDone: () => void
}) {
  return (
    <div>
      <SecretText value={secret} />
      <DialogFooter className="mt-5 flex-row max-sm:*:flex-1">
        <CopyButton
          value={secret}
          label={copyLabel}
          variant="outline"
          size="default"
          secret
        >
          Copy
        </CopyButton>
        <Button onClick={onDone}>Done</Button>
      </DialogFooter>
    </div>
  )
}
