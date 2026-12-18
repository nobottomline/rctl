import { QRCodeSVG } from "qrcode.react"
import { cn } from "@/lib/utils"

/**
 * A QR code on its own white tile, so a camera reads it in the dark theme
 * too. It carries a secret, so it is drawn only while that secret is on
 * screen, never kept.
 */
export function QrCode({
  value,
  label,
  size = 152,
  className,
}: {
  value: string
  /** What it encodes, for assistive technology. */
  label: string
  size?: number
  className?: string
}) {
  return (
    <div
      className={cn("inline-flex shrink-0 rounded-xl bg-white p-2.5 shadow-lift ring-1 ring-black/6", className)}
      role="img"
      aria-label={label}
    >
      <QRCodeSVG value={value} size={size} level="M" marginSize={0} bgColor="#ffffff" fgColor="#111111" />
    </div>
  )
}
