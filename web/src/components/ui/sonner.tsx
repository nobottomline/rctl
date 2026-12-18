import type { CSSProperties } from "react"
import { createPortal } from "react-dom"
import { Toaster as Sonner } from "sonner"
import { CircleCheckIcon, InfoIcon, LoaderCircleIcon, OctagonXIcon, TriangleAlertIcon } from "lucide-react"
import { useTheme } from "../../lib/theme/store"

/*
 * Toasts go through lib/toast (same message never stacks; how long one stays
 * depends on what it asks). Sonner's focus hotkey is turned off: every
 * keystroke on this page belongs to the device or the terminal. Toasts render
 * into <body>, beside the panel dialogs (components/Sheet), so they stay above
 * a viewer or confirmation that reports through them.
 */
function Toaster() {
  const { resolved } = useTheme()
  return createPortal(
    <Sonner
      theme={resolved}
      position="bottom-center"
      hotkey={[]}
      closeButton
      containerAriaLabel="Notifications"
      // Above the control rail when it docks at the bottom (StageLayout sets it).
      offset={{ bottom: "calc(var(--rail-inset-bottom, 0px) + max(1.5rem, env(safe-area-inset-bottom)))" }}
      mobileOffset={{ bottom: "calc(var(--rail-inset-bottom, 0px) + max(1rem, env(safe-area-inset-bottom)))" }}
      icons={{
        success: <CircleCheckIcon className="size-4" />,
        info: <InfoIcon className="size-4" />,
        warning: <TriangleAlertIcon className="size-4" />,
        error: <OctagonXIcon className="size-4" />,
        loading: <LoaderCircleIcon className="size-4 animate-spin" />,
      }}
      style={
        {
          fontFamily: "var(--font-sans)",
          "--normal-bg": "var(--popover)",
          "--normal-text": "var(--popover-foreground)",
          "--normal-border": "transparent",
          "--border-radius": "var(--radius-2xl)",
        } as CSSProperties
      }
      toastOptions={{
        closeButtonAriaLabel: "Close notification",
        // Sonner's stylesheet is unlayered and outranks the glass utility,
        // so the toast restates the material inline.
        style: {
          background: "color-mix(in oklab, var(--popover) var(--glass-alpha), transparent)",
          boxShadow: "inset 0 0.5px 0 var(--glass-sheen), 0 0 0 1px var(--glass-edge), var(--glass-shadow)",
          fontSize: "13px",
        },
        classNames: {
          toast: "glass",
          description: "text-muted-foreground!",
          closeButton: "cn-toast-close",
        },
      }}
    />,
    document.body,
  )
}

export { Toaster }
