import {
  lazy,
  Suspense,
  useCallback,
  useEffect,
  useState,
  type ReactNode,
} from "react"
import {
  ActivityIcon,
  ChevronsUpDownIcon,
  LayoutGridIcon,
  Link2Icon,
  LogOutIcon,
  type LucideIcon,
  MonitorIcon,
  MonitorSmartphoneIcon,
  MoonIcon,
  MoreHorizontalIcon,
  PaletteIcon,
  PlusIcon,
  RefreshCwIcon,
  SearchIcon,
  Settings2Icon,
  SmartphoneIcon,
  SunIcon,
} from "lucide-react"
import { useTheme, type ThemeMode } from "@/components/theme-provider"
import { Button } from "@/components/ui/button"
import {
  Drawer,
  DrawerContent,
  DrawerHeader,
  DrawerTitle,
} from "@/components/ui/drawer"
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuGroup,
  DropdownMenuItem,
  DropdownMenuLabel,
  DropdownMenuRadioGroup,
  DropdownMenuRadioItem,
  DropdownMenuSeparator,
  DropdownMenuSub,
  DropdownMenuSubContent,
  DropdownMenuSubTrigger,
  DropdownMenuTrigger,
} from "@/components/ui/dropdown-menu"
import { Kbd } from "@/components/ui/kbd"
import {
  Sidebar,
  SidebarContent,
  SidebarFooter,
  SidebarGroup,
  SidebarHeader,
  SidebarInset,
  SidebarMenu,
  SidebarMenuButton,
  SidebarMenuItem,
  SidebarProvider,
  SidebarTrigger,
  useSidebar,
} from "@/components/ui/sidebar"
import { TooltipProvider } from "@/components/ui/tooltip"
import { useAdminData } from "@/lib/admin-data"
import { modalOpen } from "@/lib/dialogs"
import { describeClient } from "@/lib/format"
import { Link, navigate, useRoute, type Page, type Route } from "@/lib/router"
import { cn } from "@/lib/utils"
import { Logo } from "./logo"
import { SelectionDockProvider } from "./selection-dock"

type NavItem = { page: Page; label: string; icon: LucideIcon }

const OVERVIEW: NavItem = { page: "overview", label: "Overview", icon: LayoutGridIcon }
const DEVICES: NavItem = { page: "devices", label: "Devices", icon: MonitorSmartphoneIcon }
const CONTROLLERS: NavItem = { page: "controllers", label: "Controllers", icon: SmartphoneIcon }
const GUESTS: NavItem = { page: "guests", label: "Guest access", icon: Link2Icon }
const ACTIVITY: NavItem = { page: "activity", label: "Activity", icon: ActivityIcon }
const SETTINGS: NavItem = { page: "settings", label: "Settings", icon: Settings2Icon }

/** The pages in the order the sidebar lists them; search offers the same. */
export const NAV: NavItem[] = [OVERVIEW, DEVICES, CONTROLLERS, GUESTS, ACTIVITY, SETTINGS]

export const ADD_DEVICE: Route = { page: "enroll" }

/** Search (⌘K): its code loads when it is first wanted. */
const CommandMenu = lazy(() =>
  import("./command-menu").then((m) => ({ default: m.CommandMenu }))
)

export function AppShell({ children }: { children: ReactNode }) {
  return (
    <TooltipProvider>
      <SidebarProvider>
        <SelectionDockProvider>
          <SkipLink />
          <DesktopSidebar />
          <SidebarInset className="min-w-0 bg-background [--app-bar-height:--spacing(14)]">
            <Shell>{children}</Shell>
          </SidebarInset>
        </SelectionDockProvider>
      </SidebarProvider>
    </TooltipProvider>
  )
}

/** First in the tab order: past the sidebar, straight to the page. */
function SkipLink() {
  return (
    <a
      href="#main-content"
      onClick={(event) => {
        event.preventDefault()
        document.getElementById("main-content")?.focus()
      }}
      className="sr-only focus:not-sr-only focus:fixed focus:top-[max(0.75rem,env(safe-area-inset-top))] focus:left-[max(0.75rem,env(safe-area-inset-left))] focus:z-60 focus:rounded-full focus:bg-popover focus:px-3.5 focus:py-2 focus:text-sm focus:font-medium focus:text-popover-foreground focus:shadow-glass focus:ring-3 focus:ring-ring/40 focus:outline-hidden"
    >
      Skip to content
    </a>
  )
}

function DesktopSidebar() {
  const { isMobile } = useSidebar()
  // Phones use the tab bar and the More sheet; the sidebar never mounts.
  return isMobile ? null : <AppSidebar />
}

const isActive = (current: Page, page: Page) =>
  current === page || (page === "devices" && current === "enroll")

function Shell({ children }: { children: ReactNode }) {
  const { refresh, refreshing } = useAdminData()
  const [commandOpen, setCommandOpen] = useState(false)
  // Mounted from its first opening on, so closing keeps its animation.
  const [commandUsed, setCommandUsed] = useState(false)
  const [moreOpen, setMoreOpen] = useState(false)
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
      } else if (
        !typing &&
        !event.repeat &&
        !event.metaKey &&
        !event.ctrlKey &&
        !event.altKey &&
        !event.shiftKey &&
        event.key.toLowerCase() === "n" &&
        // Never behind a dialog already open (search, a form, a question).
        !modalOpen()
      ) {
        event.preventDefault()
        navigate(ADD_DEVICE)
      }
    }
    window.addEventListener("keydown", onKey)
    return () => window.removeEventListener("keydown", onKey)
  }, [showCommand])

  return (
    <>
      {/* On desktop the bar's top gutter sits under the inset frame, so the
          bar keeps --app-bar-height, the offset sticky headers pin below. */}
      <header className="sticky top-0 z-30 border-b border-foreground/8 glass-bar pt-[env(safe-area-inset-top)]">
        <div className="flex h-(--app-bar-height) items-center gap-2 pr-[max(1rem,env(safe-area-inset-right))] pl-[max(1rem,env(safe-area-inset-left))] md:px-6 md:pt-(--sidebar-gutter)">
          <SidebarTrigger className="-ml-1.5 hidden text-muted-foreground md:inline-flex" title="⌘B" />
          <Link to={{ page: "overview" }} className="flex items-center gap-2 md:hidden" aria-label="rctl relay">
            <Logo className="size-7" />
            <span className="text-[17px] font-semibold tracking-[-0.03em]">rctl</span>
          </Link>
          <button
            type="button"
            aria-label="Search"
            onClick={() => showCommand(true)}
            onPointerEnter={() => void import("./command-menu")}
            onFocus={() => void import("./command-menu")}
            className="ml-auto flex h-8 items-center gap-2 rounded-full bg-wash px-2.5 text-[13px] text-muted-foreground transition-colors outline-none hover:bg-wash-strong hover:text-foreground focus-visible:ring-3 focus-visible:ring-ring/40 md:ml-2 md:w-72 md:px-3"
          >
            <SearchIcon className="size-4" />
            <span className="hidden md:inline">Search…</span>
            <Kbd className="-mr-1 ml-auto hidden rounded-full px-1.5 md:inline-flex">⌘K</Kbd>
          </button>
          <Button
            variant="ghost"
            size="icon"
            aria-label="Refresh"
            title="Refresh"
            disabled={refreshing}
            onClick={refresh}
            className="text-muted-foreground md:ml-auto"
          >
            <RefreshCwIcon className={cn(refreshing && "animate-spin")} />
          </Button>
          <Button
            className="hidden gap-1.5 md:inline-flex"
            render={<Link to={ADD_DEVICE} />}
            nativeButton={false}
          >
            <PlusIcon className="size-4" />
            Add device
            <Kbd className="ml-1 border-0 bg-primary-foreground/12 text-primary-foreground">N</Kbd>
          </Button>
        </div>
      </header>
      <main
        id="main-content"
        tabIndex={-1}
        className="mx-auto w-full max-w-6xl flex-1 pt-5 pr-[max(1rem,env(safe-area-inset-right))] pb-(--page-end-space) pl-[max(1rem,env(safe-area-inset-left))] outline-none [--page-end-space:--spacing(28)] md:px-8 md:pt-8 md:[--page-end-space:--spacing(16)]"
      >
        {/* The page's container queries hold still while the sidebar
            folds (fold-hold in index.css). */}
        <div className="@container/main fold-hold">
          <div className="fold-hold-content">{children}</div>
        </div>
      </main>
      <MobileNav onMore={() => setMoreOpen(true)} />
      <MoreSheet open={moreOpen} onOpenChange={setMoreOpen} />
      {commandUsed && (
        <Suspense fallback={null}>
          <CommandMenu open={commandOpen} onOpenChange={showCommand} />
        </Suspense>
      )}
    </>
  )
}

/** A counter next to a page, with what it counts in words. */
type Badge = { value: string; tone: "warning" | "muted"; hint: string } | null

function useBadges(): Partial<Record<Page, Badge>> {
  const { devices, controllers, grants } = useAdminData()
  const pending = devices.filter((d) => d.status === "pending").length
  const online = devices.filter((d) => d.online).length
  const controllersOnline = controllers.filter(
    (c) => c.status === "active" && c.presence === "online"
  ).length
  const guests = grants.filter((g) => g.status === "active" || g.status === "invited").length
  return {
    devices: pending
      ? { value: String(pending), tone: "warning", hint: `${pending} waiting for approval` }
      : online
        ? { value: String(online), tone: "muted", hint: `${online} online` }
        : null,
    controllers: controllersOnline
      ? { value: String(controllersOnline), tone: "muted", hint: `${controllersOnline} online` }
      : null,
    guests: guests
      ? { value: String(guests), tone: "muted", hint: `${guests} open` }
      : null,
  }
}

function AppSidebar() {
  const { page } = useRoute()
  const badges = useBadges()
  const main = NAV.filter((n) => n.page !== "settings")
  return (
    // Folded, the sidebar slides out whole (off-canvas): its rows keep their
    // width and wording while it moves, and the bar's toggle brings it back.
    <Sidebar variant="inset" collapsible="offcanvas">
      <SidebarHeader className="h-14 flex-row items-center gap-0 overflow-hidden px-3.5 md:pt-(--sidebar-gutter) md:pb-0">
        <Link
          to={{ page: "overview" }}
          className="-mx-1.5 flex w-[calc(100%+0.75rem)] min-w-0 items-center gap-2.5 rounded-lg p-1.5 outline-none hover:bg-wash focus-visible:ring-3 focus-visible:ring-ring/40"
        >
          <Logo className="size-7 rounded-lg" />
          <span className="min-w-0 flex-1 whitespace-nowrap">
            <span className="block truncate text-[14px] leading-tight font-semibold tracking-[-0.01em]">
              rctl relay
            </span>
            <span className="block truncate text-[11.5px] leading-tight text-muted-foreground">
              {window.location.host}
            </span>
          </span>
        </Link>
      </SidebarHeader>

      <nav aria-label="Primary" className="flex min-h-0 flex-1 flex-col">
        <SidebarContent className="gap-0 pt-2">
          <SidebarGroup className="px-2 py-1">
            <SidebarMenu className="gap-px">
              {main.map((item) => (
                <NavButton
                  key={item.page}
                  item={item}
                  active={isActive(page, item.page)}
                  badge={badges[item.page] ?? null}
                />
              ))}
            </SidebarMenu>
          </SidebarGroup>
        </SidebarContent>

        <SidebarFooter className="gap-1 border-t border-foreground/8 p-2">
          <SidebarMenu className="gap-px">
            <NavButton item={SETTINGS} active={page === "settings"} badge={null} />
          </SidebarMenu>
          <AccountMenu />
        </SidebarFooter>
      </nav>
    </Sidebar>
  )
}

function NavButton({ item, active, badge }: { item: NavItem; active: boolean; badge: Badge }) {
  return (
    <SidebarMenuItem>
      <SidebarMenuButton
        isActive={active}
        render={
          <Link
            to={{ page: item.page }}
            aria-current={active ? "page" : undefined}
            aria-label={badge ? `${item.label}, ${badge.hint}` : item.label}
          />
        }
        className="h-9 gap-3 px-[11px] text-[13.5px] font-medium text-text-2 transition-colors hover:bg-wash hover:text-foreground data-active:bg-wash-strong data-active:font-semibold data-active:text-foreground"
      >
        <item.icon
          className={cn("size-[18px]! text-muted-foreground", active && "text-brand")}
          strokeWidth={1.75}
        />
        <span className="truncate whitespace-nowrap">{item.label}</span>
        {badge && (
          <span
            title={badge.hint}
            className={cn(
              "ml-auto rounded-full px-1.5 py-px font-figure text-[11px] leading-4 whitespace-nowrap",
              badge.tone === "warning" ? "bg-warning/15 text-warning" : "bg-wash text-muted-foreground"
            )}
          >
            {badge.value}
          </span>
        )}
      </SidebarMenuButton>
    </SidebarMenuItem>
  )
}

const THEME_ICON: Record<ThemeMode, LucideIcon> = {
  light: SunIcon,
  dark: MoonIcon,
  system: MonitorIcon,
}
const THEME_LABEL: Record<ThemeMode, string> = {
  light: "Light",
  dark: "Dark",
  system: "System",
}

/** This browser's admin session: what it is, the theme, and signing out. */
function AccountMenu() {
  const { sessions, signOut } = useAdminData()
  const { theme, setTheme } = useTheme()
  const current = sessions.find((s) => s.current)
  const client = current
    ? describeClient(current.user_agent, current.client_hints, current.touch_points)
    : "This browser"
  const ThemeIcon = THEME_ICON[theme]
  return (
    <DropdownMenu>
      <DropdownMenuTrigger
        render={
          <button
            type="button"
            className="flex w-full items-center gap-2.5 overflow-hidden rounded-lg p-1.5 text-left transition-colors outline-none hover:bg-wash focus-visible:ring-3 focus-visible:ring-ring/40 data-popup-open:bg-wash"
            aria-label="Admin session"
          />
        }
      >
        <AdminAvatar />
        <span className="min-w-0 flex-1 whitespace-nowrap">
          <span className="block truncate text-[13px] leading-tight font-medium">Admin</span>
          <span className="block truncate text-[11.5px] leading-tight text-muted-foreground">{client}</span>
        </span>
        <ChevronsUpDownIcon className="size-3.5 shrink-0 text-muted-foreground" />
      </DropdownMenuTrigger>
      <DropdownMenuContent side="top" align="start" className="w-60">
        <DropdownMenuGroup>
          <DropdownMenuLabel className="truncate">Signed in on {client}</DropdownMenuLabel>
        </DropdownMenuGroup>
        <DropdownMenuSeparator />
        <DropdownMenuSub>
          <DropdownMenuSubTrigger>
            <ThemeIcon />
            Theme
          </DropdownMenuSubTrigger>
          <DropdownMenuSubContent>
            <DropdownMenuRadioGroup value={theme} onValueChange={(v) => setTheme(v as ThemeMode)}>
              {(["light", "dark", "system"] as const).map((value) => (
                <DropdownMenuRadioItem key={value} value={value}>
                  {THEME_LABEL[value]}
                </DropdownMenuRadioItem>
              ))}
            </DropdownMenuRadioGroup>
          </DropdownMenuSubContent>
        </DropdownMenuSub>
        <DropdownMenuItem onClick={() => navigate({ page: "settings", section: "appearance" })}>
          <PaletteIcon />
          Appearance
        </DropdownMenuItem>
        <DropdownMenuSeparator />
        <DropdownMenuItem onClick={() => void signOut()}>
          <LogOutIcon />
          Sign out
        </DropdownMenuItem>
      </DropdownMenuContent>
    </DropdownMenu>
  )
}

function AdminAvatar({ className }: { className?: string }) {
  return (
    <span
      aria-hidden
      className={cn(
        "grid size-7 shrink-0 place-items-center rounded-full text-[13px] font-semibold text-white! uppercase select-none",
        className
      )}
      style={{ background: "linear-gradient(140deg, oklch(0.68 0.13 45), oklch(0.5 0.13 70))" }}
    >
      A
    </span>
  )
}

function MobileNav({ onMore }: { onMore: () => void }) {
  const { page } = useRoute()
  const moreActive = page === "guests" || page === "activity" || page === "settings"
  return (
    <nav
      aria-label="Primary"
      className="fixed inset-x-0 bottom-0 z-40 border-t border-foreground/8 glass-bar pr-[env(safe-area-inset-right)] safe-bottom pl-[env(safe-area-inset-left)] md:hidden"
    >
      <div className="mx-auto grid h-14 max-w-xl grid-cols-5 items-center">
        <NavTab item={OVERVIEW} active={page === "overview"} />
        <NavTab item={DEVICES} active={page === "devices"} />
        <div className="flex justify-center">
          <Link
            to={ADD_DEVICE}
            aria-label="Add device"
            className="flex size-11 items-center justify-center rounded-full bg-primary text-primary-foreground shadow-[inset_0_1px_0_rgb(255_255_255/0.14),0_1px_2px_rgb(0_0_0/0.12)] transition-transform outline-none focus-visible:ring-3 focus-visible:ring-ring/40 active:scale-95"
          >
            <PlusIcon className="size-5" strokeWidth={2.4} />
          </Link>
        </div>
        <NavTab item={CONTROLLERS} active={page === "controllers"} />
        <button
          type="button"
          onClick={onMore}
          className={cn(
            "flex min-w-0 flex-col items-center gap-1 text-[10.5px] font-medium text-muted-foreground",
            moreActive && "text-foreground"
          )}
        >
          <MoreHorizontalIcon className={cn("size-5", moreActive && "text-brand")} strokeWidth={1.8} />
          More
        </button>
      </div>
    </nav>
  )
}

function NavTab({ item, active }: { item: NavItem; active: boolean }) {
  return (
    <Link
      to={{ page: item.page }}
      aria-current={active ? "page" : undefined}
      className={cn(
        "flex min-w-0 flex-col items-center gap-1 text-[10.5px] font-medium text-muted-foreground",
        active && "text-foreground"
      )}
    >
      <item.icon className={cn("size-5", active && "text-brand")} strokeWidth={1.8} />
      <span className="w-full truncate px-0.5 text-center">{item.label}</span>
    </Link>
  )
}

/** The phone's overflow: the other pages and the session. */
function MoreSheet({ open, onOpenChange }: { open: boolean; onOpenChange: (open: boolean) => void }) {
  const { theme, setTheme } = useTheme()
  const { signOut } = useAdminData()
  const close = () => onOpenChange(false)
  const row = "flex h-12 w-full items-center gap-3 border-b border-foreground/8 px-1 text-[15px] last:border-b-0"
  return (
    <Drawer open={open} onOpenChange={onOpenChange} showSwipeHandle>
      <DrawerContent>
        {/* One scroll area, title included: on a phone held sideways the
            sheet is shorter than its rows. */}
        <div className="min-h-0 flex-1 overflow-y-auto overscroll-contain">
          <DrawerHeader className="text-left">
            <DrawerTitle>More</DrawerTitle>
          </DrawerHeader>
          <div className="px-5 pb-4 safe-bottom">
            {[GUESTS, ACTIVITY, SETTINGS].map((item) => (
              <Link key={item.page} to={{ page: item.page }} className={row} onClick={close}>
                <item.icon className="size-5 text-muted-foreground" /> {item.label}
              </Link>
            ))}
            <div className={cn(row, "justify-between")}>
              <span className="flex items-center gap-3">
                <MoonIcon className="size-5 text-muted-foreground" /> Theme
              </span>
              <span className="flex rounded-full bg-wash p-0.5">
                {(["light", "dark", "system"] as const).map((m) => (
                  <button
                    key={m}
                    type="button"
                    aria-pressed={theme === m}
                    onClick={() => setTheme(m)}
                    className={cn(
                      "rounded-full px-2.5 py-1 text-[13px] transition-colors outline-none focus-visible:ring-3 focus-visible:ring-ring/40",
                      theme === m
                        ? "bg-card text-foreground shadow-lift dark:bg-wash-strong dark:shadow-none"
                        : "text-muted-foreground"
                    )}
                  >
                    {THEME_LABEL[m]}
                  </button>
                ))}
              </span>
            </div>
            <button
              type="button"
              className={cn(row, "text-negative")}
              onClick={() => {
                close()
                void signOut()
              }}
            >
              <LogOutIcon className="size-5" /> Sign out
            </button>
          </div>
        </div>
      </DrawerContent>
    </Drawer>
  )
}
