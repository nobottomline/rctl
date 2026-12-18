import {
  lazy,
  Suspense,
  useCallback,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  type CSSProperties,
  type ReactNode,
} from "react"
import {
  ActivityIcon,
  HouseIcon,
  Link2Icon,
  type LucideIcon,
  MonitorSmartphoneIcon,
  PlusIcon,
  SearchIcon,
  SmartphoneIcon,
} from "lucide-react"
import { InspectorHost, useDockedSpace } from "@/components/app/inspector"
import { Button } from "@/components/ui/button"
import { Kbd } from "@/components/ui/kbd"
import { Spinner } from "@/components/ui/spinner"
import { TooltipProvider } from "@/components/ui/tooltip"
import { useIsMobile } from "@/hooks/use-mobile"
import { PAGE_CONTENT, PAGE_INSPECTOR, preloadInspector } from "@/inspectors"
import { useAdminData } from "@/lib/admin-data"
import { modalOpen } from "@/lib/dialogs"
import { useRelayUpdate } from "@/lib/relay-update"
import {
  closeAddDevice,
  closeSettings,
  Link,
  navigate,
  openAddDevice,
  openSettings,
  useOverlay,
  useRoute,
  type Page,
} from "@/lib/router"
import { cn } from "@/lib/utils"
import { Avatar, AVATAR_BUTTON } from "./avatar"
import { Logo } from "./logo"
import { SelectionDockProvider } from "./selection-dock"
import { Figure } from "./time"

/*
 * The console without a sidebar. rctl has five places; a floating glass
 * pill at the top names them all at once, and the page below is one calm,
 * centred column. Settings, the theme and signing out sit behind the
 * avatar; Add device and search beside it.
 *
 * Phones get a compact bar on top (mark, search, add, avatar) and a glass
 * tab bar with the same five places at the bottom, within reach of the
 * thumb. There is no "More": everything else is behind the avatar.
 *
 * Keyboard: 1–5 switch places, N adds a device, ⌘K searches.
 */

type Tab = { page: Page; label: string; short: string; icon: LucideIcon }

export const TABS: Tab[] = [
  { page: "overview", label: "Overview", short: "Home", icon: HouseIcon },
  { page: "devices", label: "Devices", short: "Devices", icon: MonitorSmartphoneIcon },
  { page: "controllers", label: "Controllers", short: "Controllers", icon: SmartphoneIcon },
  { page: "guests", label: "Guests", short: "Guests", icon: Link2Icon },
  { page: "activity", label: "Activity", short: "Activity", icon: ActivityIcon },
]

/** Search (⌘K): its code loads when it is first wanted. */
const CommandMenu = lazy(() =>
  import("./command-menu").then((m) => ({ default: m.CommandMenu }))
)
const SettingsDialog = lazy(() =>
  import("@/features/settings/settings-dialog").then((m) => ({ default: m.SettingsDialog }))
)
const AddDeviceDialog = lazy(() =>
  import("@/features/enroll/add-device-dialog").then((m) => ({ default: m.AddDeviceDialog }))
)

export function AppShell({ children }: { children: ReactNode }) {
  const mobile = useIsMobile()
  const { page } = useRoute()
  const docked = useDockedSpace()
  const { connection } = useAdminData()
  const [commandOpen, setCommandOpen] = useState(false)
  // Mounted from its first opening on, so closing keeps its animation.
  const [commandUsed, setCommandUsed] = useState(false)
  const showCommand = useCallback((next: boolean | ((was: boolean) => boolean)) => {
    setCommandOpen((was) => {
      const open = typeof next === "function" ? next(was) : next
      if (open) setCommandUsed(true)
      return open
    })
  }, [])

  useEffect(() => {
    const onKey = (event: KeyboardEvent) => {
      const target = event.target as HTMLElement | null
      const typing = target?.closest("input, textarea, select, [contenteditable=true]")
      if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === "k") {
        event.preventDefault()
        showCommand((v) => !v)
        return
      }
      if (typing || event.repeat || event.metaKey || event.ctrlKey || event.altKey || event.shiftKey) return
      // Never behind a dialog already open (search, a form, a question).
      if (modalOpen()) return
      if (event.key.toLowerCase() === "n") {
        event.preventDefault()
        openAddDevice()
      } else if (/^[1-5]$/.test(event.key)) {
        event.preventDefault()
        navigate({ page: TABS[Number(event.key) - 1].page })
      }
    }
    window.addEventListener("keydown", onKey)
    return () => window.removeEventListener("keydown", onKey)
  }, [showCommand])

  // The current page's inspector code, fetched while the page settles.
  useEffect(() => {
    const id = window.setTimeout(() => preloadInspector(PAGE_INSPECTOR[page]), 600)
    return () => window.clearTimeout(id)
  }, [page])

  return (
    <TooltipProvider>
      <SelectionDockProvider>
        <a
          href="#main-content"
          onClick={(event) => {
            event.preventDefault()
            document.getElementById("main-content")?.focus()
          }}
          className="sr-only focus:not-sr-only focus:fixed focus:top-3 focus:left-3 focus:z-60 focus:rounded-full focus:bg-popover focus:px-3.5 focus:py-2 focus:text-sm focus:font-medium focus:shadow-glass focus:ring-3 focus:ring-ring/40 focus:outline-hidden"
        >
          Skip to content
        </a>
        {mobile ? (
          <PhoneTopBar onSearch={() => showCommand(true)} />
        ) : (
          <PillBar onSearch={() => showCommand(true)} />
        )}
        <div className="shell-stage" data-docked={docked ? "" : undefined}>
          <main
            id="main-content"
            tabIndex={-1}
            data-stale={connection === "unreachable" ? "" : undefined}
            className="shell-main mx-auto w-full max-w-[70rem] outline-none"
          >
            <div className="@container/main">
              <div key={page} className="page-in">
                {children}
              </div>
            </div>
          </main>
        </div>
        <StaleBanner />
        {mobile && <PhoneTabBar />}
        <InspectorHost contents={PAGE_CONTENT} />
        <Overlays />
        {commandUsed && (
          <Suspense fallback={null}>
            <CommandMenu open={commandOpen} onOpenChange={showCommand} />
          </Suspense>
        )}
      </SelectionDockProvider>
    </TooltipProvider>
  )
}

/** Settings and Add device: dialogs over any page, loaded on first use. */
function Overlays() {
  const { settings, enroll } = useOverlay()
  const [used, setUsed] = useState({ settings: settings !== null, enroll })
  if ((settings !== null && !used.settings) || (enroll && !used.enroll))
    setUsed({ settings: used.settings || settings !== null, enroll: used.enroll || enroll })
  return (
    <Suspense fallback={null}>
      {used.settings && (
        <SettingsDialog
          section={settings}
          onSectionChange={openSettings}
          onClose={closeSettings}
        />
      )}
      {used.enroll && <AddDeviceDialog open={enroll} onClose={closeAddDevice} />}
    </Suspense>
  )
}

/**
 * The relay stopped answering after sign-in: the last data stays on the
 * page, greyed, and this floats over it until a poll gets through.
 */
function StaleBanner() {
  const { connection, loadedAt, reload } = useAdminData()
  const [retrying, setRetrying] = useState(false)
  const shown = connection === "unreachable"
  const time = loadedAt
    ? new Date(loadedAt).toLocaleTimeString(undefined, { hour: "2-digit", minute: "2-digit" })
    : null
  return (
    <div
      role="status"
      aria-live="polite"
      data-shown={shown ? "" : undefined}
      className="stale-banner pointer-events-none fixed inset-x-0 z-40 flex justify-center px-4"
    >
      {shown && (
        <div className="pointer-events-auto flex max-w-full items-center gap-3 rounded-full glass py-1.5 pr-1.5 pl-4 text-[13px]">
          <span className="size-2 shrink-0 rounded-full bg-warning" aria-hidden />
          <span className="min-w-0 truncate">
            Can’t reach the relay
            {time && <span className="text-muted-foreground"> · showing {time}</span>}
          </span>
          <Button
            size="sm"
            variant="secondary"
            disabled={retrying}
            onClick={async () => {
              setRetrying(true)
              try {
                await reload({ silent: true })
              } finally {
                setRetrying(false)
              }
            }}
          >
            {retrying && <Spinner />}
            Retry
          </Button>
        </div>
      )}
    </div>
  )
}

/**
 * The tab pill gliding under the active tab: measured once per change and
 * moved with a CSS transition, so a second click mid-glide just retargets.
 */
function useIndicator(active: number) {
  const list = useRef<HTMLUListElement>(null)
  const [box, setBox] = useState<{ x: number; w: number } | null>(null)
  const [settled, setSettled] = useState(false)
  useLayoutEffect(() => {
    const el = list.current
    if (!el) return
    const measure = () => {
      const item = el.querySelectorAll<HTMLElement>("[data-tab]")[active]
      setBox(item ? { x: item.offsetLeft, w: item.offsetWidth } : null)
    }
    measure()
    const frame = requestAnimationFrame(() => setSettled(true))
    const observer = new ResizeObserver(measure)
    observer.observe(el)
    return () => {
      cancelAnimationFrame(frame)
      observer.disconnect()
    }
  }, [active])
  const style: CSSProperties | undefined = box
    ? { transform: `translateX(${box.x}px)`, width: box.w }
    : { opacity: 0 }
  return { list, style, settled }
}

function useAttentionBadge() {
  const { counts } = useAdminData()
  return counts.attention
}

function PillBar({ onSearch }: { onSearch: () => void }) {
  const { page } = useRoute()
  const active = TABS.findIndex((t) => t.page === page)
  const attention = useAttentionBadge()
  const { list, style, settled } = useIndicator(active)
  return (
    <header className="pointer-events-none fixed inset-x-0 top-0 z-40 flex justify-center px-4 pt-4 lg:px-6">
      <div className="pointer-events-auto flex h-14 w-full max-w-[71rem] items-center gap-2 rounded-full glass pr-2 pl-2.5">
        <Link
          to={{ page: "overview" }}
          aria-label="rctl relay, overview"
          className="flex shrink-0 items-center gap-2 rounded-full p-1 outline-none focus-visible:ring-3 focus-visible:ring-ring/40 xl:pr-2.5"
        >
          <Logo className="size-8" />
          <span className="hidden text-[15px] font-semibold tracking-[-0.02em] xl:inline">rctl</span>
        </Link>

        <nav aria-label="Primary" className="flex min-w-0 flex-1 justify-center">
          <ul ref={list} className="relative flex items-center rounded-full bg-wash p-1">
            <span
              aria-hidden
              className={cn("tab-indicator absolute top-1 bottom-1 left-0 rounded-full", settled && "is-settled")}
              style={style}
            />
            {TABS.map((tab, i) => {
              const on = i === active
              const badge = tab.page === "devices" && attention > 0
              return (
                <li key={tab.page} data-tab>
                  <Link
                    to={{ page: tab.page }}
                    aria-current={on ? "page" : undefined}
                    aria-keyshortcuts={String(i + 1)}
                    aria-label={badge ? `${tab.label}, ${attention} need attention` : undefined}
                    className={cn(
                      "relative flex h-8 items-center gap-1.5 rounded-full px-3 text-[13.5px] font-medium whitespace-nowrap outline-none transition-colors duration-200 focus-visible:ring-3 focus-visible:ring-ring/40 lg:px-4",
                      on ? "text-foreground" : "text-muted-foreground hover:text-foreground"
                    )}
                  >
                    {tab.label}
                    {badge && (
                      <span className="grid h-4 place-items-center rounded-full bg-warning px-1 text-[10.5px] leading-none text-white dark:text-background">
                        <Figure value={attention} digits={1} />
                      </span>
                    )}
                  </Link>
                </li>
              )
            })}
          </ul>
        </nav>

        <div className="flex shrink-0 items-center justify-end gap-1">
          <button
            type="button"
            aria-label="Search"
            aria-keyshortcuts="Meta+K"
            title="Search (⌘K)"
            onClick={onSearch}
            onPointerEnter={() => void import("./command-menu")}
            onFocus={() => void import("./command-menu")}
            className="flex h-9 items-center gap-2 rounded-full px-2.5 text-[13px] text-muted-foreground transition-colors outline-none hover:bg-wash hover:text-foreground focus-visible:ring-3 focus-visible:ring-ring/40"
          >
            <SearchIcon className="size-[17px]" />
            <Kbd className="hidden rounded-full px-1.5 xl:inline-flex">⌘K</Kbd>
          </button>
          <Button
            className="h-9 gap-1.5 px-2.5 lg:px-3.5"
            onClick={openAddDevice}
            aria-label="Add device"
            aria-keyshortcuts="N"
            title="Add device (N)"
          >
            <PlusIcon className="size-4" />
            <span className="hidden lg:inline">Add device</span>
          </Button>
          <AccountButton />
        </div>
      </div>
    </header>
  )
}

function PhoneTopBar({ onSearch }: { onSearch: () => void }) {
  return (
    <header className="fixed inset-x-0 top-0 z-40 glass-bar pt-[env(safe-area-inset-top)] shadow-[0_0.5px_0_var(--glass-edge)]">
      <div className="flex h-13 items-center gap-0.5 pr-[max(0.5rem,env(safe-area-inset-right))] pl-[max(1rem,env(safe-area-inset-left))]">
        <Link to={{ page: "overview" }} className="mr-auto flex items-center gap-2" aria-label="rctl relay, overview">
          <Logo className="size-7" />
          <span className="text-[16px] font-semibold tracking-[-0.02em]">rctl</span>
        </Link>
        <Button variant="ghost" size="icon-lg" aria-label="Search" onClick={onSearch} className="text-muted-foreground">
          <SearchIcon className="size-5" />
        </Button>
        <Button variant="ghost" size="icon-lg" aria-label="Add device" onClick={openAddDevice} className="text-muted-foreground">
          <PlusIcon className="size-[22px]" />
        </Button>
        <AccountButton />
      </div>
    </header>
  )
}

function PhoneTabBar() {
  const { page } = useRoute()
  const active = TABS.findIndex((t) => t.page === page)
  const attention = useAttentionBadge()
  const { list, style, settled } = useIndicator(active)
  return (
    <nav
      aria-label="Primary"
      className="fixed inset-x-0 bottom-0 z-40 flex justify-center pr-[max(0.5rem,env(safe-area-inset-right))] pb-[max(0.5rem,env(safe-area-inset-bottom))] pl-[max(0.5rem,env(safe-area-inset-left))]"
    >
      <ul ref={list} className="relative grid h-15 w-full max-w-md grid-cols-5 rounded-full glass p-1">
        <span
          aria-hidden
          className={cn("tab-indicator tab-indicator-phone absolute top-1 bottom-1 left-0 rounded-full", settled && "is-settled")}
          style={style}
        />
        {TABS.map((tab, i) => {
          const on = i === active
          const badge = tab.page === "devices" && attention > 0
          return (
            <li key={tab.page} data-tab className="min-w-0">
              <Link
                to={{ page: tab.page }}
                aria-current={on ? "page" : undefined}
                aria-label={badge ? `${tab.label}, ${attention} need attention` : tab.label}
                className={cn(
                  "relative flex h-full min-w-0 flex-col items-center justify-center gap-0.5 rounded-full text-[10px] font-medium tracking-[-0.01em] min-[360px]:text-[10.5px] min-[360px]:tracking-normal outline-none transition-colors duration-200 focus-visible:ring-3 focus-visible:ring-ring/40",
                  on ? "text-foreground" : "text-muted-foreground"
                )}
              >
                <span className="relative">
                  <tab.icon className="size-[21px]" strokeWidth={on ? 2.1 : 1.8} />
                  {badge && (
                    <span className="absolute -top-1 -right-2.5 grid h-3.5 place-items-center rounded-full bg-warning px-0.5 text-[9.5px] leading-none text-white ring-2 ring-popover dark:text-background">
                      <Figure value={attention} digits={1} />
                    </span>
                  )}
                </span>
                <span className="w-full truncate text-center">{tab.short}</span>
              </Link>
            </li>
          )
        })}
      </ul>
    </nav>
  )
}

const AccountMenu = lazy(() => import("./account-menu").then((m) => ({ default: m.AccountMenu })))

/**
 * The avatar. Its menu's code loads on the first hover, focus or press,
 * not with the page; until then the button stands in for it unchanged.
 */
function AccountButton() {
  const update = useRelayUpdate()
  const [armed, setArmed] = useState(false)
  const avatar = <Avatar dot={!!update} />
  const label = update ? "Admin menu, a relay update is available" : "Admin menu"
  const stand = (
    <button
      type="button"
      aria-label={label}
      aria-haspopup="menu"
      onPointerEnter={() => void import("./account-menu")}
      onFocus={() => void import("./account-menu")}
      onClick={() => setArmed(true)}
      className={AVATAR_BUTTON}
    >
      {avatar}
    </button>
  )
  if (!armed) return stand
  return (
    <Suspense fallback={stand}>
      <AccountMenu label={label} avatar={avatar} />
    </Suspense>
  )
}
