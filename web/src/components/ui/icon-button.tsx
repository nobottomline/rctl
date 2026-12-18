import type { ComponentProps } from "react"
import { Button } from "./button"
import { Tooltip } from "./tooltip"

/** An icon-only button: its label is the accessible name and the tooltip. */
function IconButton({
  label,
  tooltip = true,
  variant = "ghost",
  size = "icon",
  ...props
}: ComponentProps<typeof Button> & { label: string; tooltip?: boolean }) {
  const button = <Button variant={variant} size={size} aria-label={label} {...props} />
  return tooltip ? <Tooltip label={label}>{button}</Tooltip> : button
}

export { IconButton }
