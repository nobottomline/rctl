import { useEffect } from "react"
import { useTheme } from "@/components/theme-provider"
import { Toaster as Sonner, type ToasterProps } from "sonner"
import {
  CircleCheckIcon,
  InfoIcon,
  TriangleAlertIcon,
  OctagonXIcon,
  Loader2Icon,
} from "lucide-react"

/**
 * Toasts are messages through `@/lib/toast` (it keeps the same message from
 * stacking and picks how long each stays). Each one can be closed at once:
 * the close button (shown on hover or focus where there is a pointer, always
 * on touch), a swipe up or sideways, or Escape while it has the focus.
 */
const Toaster = ({ ...props }: ToasterProps) => {
  const { resolved: theme } = useTheme()
  useEscapeCloses()

  return (
    <Sonner
      theme={theme as ToasterProps["theme"]}
      className="toaster group"
      closeButton
      containerAriaLabel={"Notifications"}
      swipeDirections={["top", "left", "right"]}
      icons={{
        success: <CircleCheckIcon className="size-4" />,
        info: <InfoIcon className="size-4" />,
        warning: <TriangleAlertIcon className="size-4" />,
        error: <OctagonXIcon className="size-4" />,
        loading: <Loader2Icon className="size-4 animate-spin" />,
      }}
      style={
        {
          // Sonner sets its own font on the toaster; take the app's.
          fontFamily: "var(--font-sans)",
          // Solid: Sonner also draws the action button's text with it.
          "--normal-bg": "var(--popover)",
          "--normal-text": "var(--popover-foreground)",
          "--normal-border": "transparent",
          "--border-radius": "var(--radius-2xl)",
        } as React.CSSProperties
      }
      toastOptions={{
        closeButtonAriaLabel: "Close notification",
        // Sonner's own stylesheet is unlayered, so it outranks the glass
        // utility's fill and shadow; the toast restates them inline. The
        // class still brings the blur and, where blur is missing, the solid
        // fallback in index.css (an !important rule, so it wins over these).
        // Without color-mix() the fill is dropped and Sonner's solid one stays.
        style: {
          background:
            "color-mix(in oklab, var(--popover) var(--glass-alpha), transparent)",
          boxShadow:
            "inset 0 0.5px 0 var(--glass-sheen), 0 0 0 1px var(--glass-edge), var(--glass-shadow)",
        },
        classNames: {
          toast: "cn-toast glass",
          description: "text-muted-foreground!",
          actionButton: "rounded-full! px-2.5!",
          cancelButton: "rounded-full! px-2.5!",
          closeButton: "cn-toast-close",
        },
      }}
      {...props}
    />
  )
}

/**
 * Escape closes the toast that has the focus (reached with Tab or Sonner's
 * Alt+T). It stops there: a dialog open underneath stays open.
 */
function useEscapeCloses() {
  useEffect(() => {
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key !== "Escape" || event.defaultPrevented) return
      const active = document.activeElement
      const close = active
        ?.closest("[data-sonner-toast]")
        ?.querySelector<HTMLButtonElement>("[data-close-button]")
      if (!close) return
      event.preventDefault()
      event.stopPropagation()
      close.click()
    }
    window.addEventListener("keydown", onKeyDown, true)
    return () => window.removeEventListener("keydown", onKeyDown, true)
  }, [])
}

export { Toaster }
