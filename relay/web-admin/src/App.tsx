import { lazy, Suspense, useEffect } from "react"
import { AppShell } from "@/components/app/app-shell"
import { Logo } from "@/components/app/logo"
import { Spinner } from "@/components/ui/spinner"
import { DeviceActionsProvider } from "@/features/devices/device-actions"
import { AdminDataProvider, useAdminData } from "@/lib/admin-data"
import { isKnownPath, navigate, useRoute } from "@/lib/router"
import { PagePending } from "@/components/app/page"
import { LoginPage } from "@/pages/login"
import { OverviewPage } from "@/pages/overview"

// Pages other than the overview load when first opened.
const DevicesPage = lazy(() => import("@/pages/devices").then((m) => ({ default: m.DevicesPage })))
const ControllersPage = lazy(() => import("@/pages/controllers").then((m) => ({ default: m.ControllersPage })))
const GuestsPage = lazy(() => import("@/pages/guests").then((m) => ({ default: m.GuestsPage })))
const ActivityPage = lazy(() => import("@/pages/activity").then((m) => ({ default: m.ActivityPage })))
const EnrollPage = lazy(() => import("@/pages/enroll").then((m) => ({ default: m.EnrollPage })))
const SettingsPage = lazy(() => import("@/pages/settings").then((m) => ({ default: m.SettingsPage })))

export default function App() {
  return (
    <AdminDataProvider>
      <Gate />
    </AdminDataProvider>
  )
}

function Gate() {
  const { auth, signedIn } = useAdminData()
  if (auth === "checking" || auth === "reconnecting")
    return <BootSplash reconnecting={auth === "reconnecting"} />
  if (auth === "signed-out") return <LoginPage onSignedIn={signedIn} />
  return (
    <DeviceActionsProvider>
      <AppShell>
        <Suspense fallback={<PagePending />}>
          <Pages />
        </Suspense>
      </AppShell>
    </DeviceActionsProvider>
  )
}

function Pages() {
  const route = useRoute()
  // An address this console does not have lands on the overview.
  useEffect(() => {
    if (!isKnownPath()) navigate({ page: "overview" }, { replace: true })
  }, [route])
  switch (route.page) {
    case "devices":
      return <DevicesPage />
    case "controllers":
      return <ControllersPage />
    case "guests":
      return <GuestsPage />
    case "activity":
      return <ActivityPage />
    case "enroll":
      return <EnrollPage />
    case "settings":
      return <SettingsPage />
    default:
      return <OverviewPage />
  }
}

/** While the relay is first reached, or reached again after a restart. */
function BootSplash({ reconnecting }: { reconnecting: boolean }) {
  return (
    <div className="grid min-h-svh place-items-center px-6">
      <div className="flex flex-col items-center gap-4 text-center" role="status">
        <Logo className="size-10" />
        {/* Shows only if it is still loading after a moment. */}
        <div className="flex h-5 items-center gap-2 text-[13px] text-muted-foreground animate-[appear_200ms_ease-out_600ms_both]">
          <Spinner />
          {reconnecting ? "The relay is not answering. Reconnecting…" : "Connecting to the relay…"}
        </div>
      </div>
    </div>
  )
}
