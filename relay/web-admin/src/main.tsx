import { lazy, StrictMode, Suspense, useEffect } from "react"
import { createRoot } from "react-dom/client"
import "./index.css"
import App from "./App"
import { ThemeProvider } from "@/components/theme-provider"
import { toasterMounted, useToasterWanted } from "@/lib/toast"

const Toaster = lazy(() => import("@/components/ui/sonner").then((m) => ({ default: m.Toaster })))

/** The toaster, mounted with the first toast (see lib/toast). */
function LazyToaster() {
  const wanted = useToasterWanted()
  if (!wanted) return null
  return (
    <Suspense fallback={null}>
      <Toaster position="top-center" />
      <Mounted />
    </Suspense>
  )
}

function Mounted() {
  useEffect(() => toasterMounted(), [])
  return null
}

const root = document.getElementById("root")
if (!root) throw new Error("#root not found")

createRoot(root).render(
  <StrictMode>
    <ThemeProvider>
      <App />
      <LazyToaster />
    </ThemeProvider>
  </StrictMode>
)
