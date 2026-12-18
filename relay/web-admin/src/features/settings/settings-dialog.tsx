import { useRef, useState, type ReactNode } from "react"
import {
  DownloadIcon,
  MonitorIcon,
  MoonIcon,
  PaletteIcon,
  ServerIcon,
  SunIcon,
  UsersIcon,
  XIcon,
  type LucideIcon,
} from "lucide-react"
import { Row, Rows } from "@/components/app/settings-rows"
import { ThemeSection } from "@/components/app/theme-section"
import { useTheme, type ThemeMode } from "@/components/theme-provider"
import { Button } from "@/components/ui/button"
import { Dialog, DialogContent, DialogDescription, DialogTitle } from "@/components/ui/dialog"
import { Drawer, DrawerContent, DrawerDescription, DrawerTitle } from "@/components/ui/drawer"
import { Switch } from "@/components/ui/switch"
import { Tabs, TabsContent, TabsList, TabsTrigger } from "@/components/ui/tabs"
import { ToggleGroup, ToggleGroupItem } from "@/components/ui/toggle-group"
import { UpdatesSection } from "@/features/relay/host-updates"
import { RelayStatusSection } from "@/features/relay/relay-status"
import { useIsMobile } from "@/hooks/use-mobile"
import { useAdminData } from "@/lib/admin-data"
import { describeClient } from "@/lib/format"
import type { SettingsSection } from "@/lib/router"
import { LocalAccessSection } from "./local-access-section"
import { SessionsSection } from "./sessions-section"

/*
 * Settings, from the avatar: one dialog with four tabs (a drawer on a
 * phone). It keeps one height whichever tab is shown, so switching tabs
 * never resizes it; a long tab scrolls inside.
 */

// On a phone the four tabs share the width evenly, without icons and with
// short names, so all four show down to 320 px instead of one scrolling
// out of sight.
const TABS: { id: SettingsSection; label: string; short: string; icon: LucideIcon }[] = [
  { id: "appearance", label: "Appearance", short: "Theme", icon: PaletteIcon },
  { id: "relay", label: "Relay", short: "Relay", icon: ServerIcon },
  { id: "updates", label: "Server updates", short: "Updates", icon: DownloadIcon },
  { id: "sessions", label: "Admin sessions", short: "Sessions", icon: UsersIcon },
]

export function SettingsDialog({
  section,
  onSectionChange,
  onClose,
}: {
  /** The open tab; null while closed. */
  section: SettingsSection | null
  onSectionChange: (section: SettingsSection) => void
  onClose: () => void
}) {
  const mobile = useIsMobile()
  const { sessions } = useAdminData()
  // Focus opens on the content, not on a tab with its ring lit.
  const start = useRef<HTMLDivElement>(null)
  // While closing, keep the tab it showed.
  const [shown, setShown] = useState<SettingsSection>(section ?? "appearance")
  if (section && section !== shown) setShown(section)
  const open = section !== null
  const current = sessions.find((s) => s.current)
  const client = current
    ? describeClient(current.user_agent, current.client_hints, current.touch_points)
    : "this browser"

  const tabs = (
    <TabsList className="h-9! w-full justify-start overflow-x-auto overflow-y-hidden no-scrollbar sm:w-auto">
      {TABS.map((t) => (
        <TabsTrigger key={t.id} value={t.id} className="min-w-0 flex-1 px-2 text-[13px] sm:flex-none sm:px-3">
          <t.icon className="size-3.5 max-sm:hidden" />
          <span className="sm:hidden">{t.short}</span>
          <span className="max-sm:hidden">{t.label}</span>
        </TabsTrigger>
      ))}
    </TabsList>
  )

  const body = (
    <TabsContent value={shown} className="pb-6">
      {shown === "appearance" && <AppearanceTab />}
      {shown === "relay" && (
        <div className="flex flex-col gap-8">
          <RelayStatusSection />
          <LocalAccessSection />
        </div>
      )}
      {shown === "updates" && <UpdatesSection />}
      {shown === "sessions" && <SessionsSection />}
    </TabsContent>
  )
  const frame = (children: ReactNode) => (
    <Tabs
      value={shown}
      onValueChange={(v) => onSectionChange(v as SettingsSection)}
      className="flex min-h-0 flex-1 flex-col gap-0"
    >
      {children}
    </Tabs>
  )

  if (mobile)
    return (
      <Drawer open={open} onOpenChange={(next) => !next && onClose()} showSwipeHandle>
        <DrawerContent className="h-[92svh]" initialFocus={start}>
          {frame(
            <>
              <div className="shrink-0 px-5 pt-3 pb-3">
                <DrawerTitle className="font-display text-xl">Settings</DrawerTitle>
                <DrawerDescription className="mb-3 truncate">Signed in on {client}</DrawerDescription>
                {tabs}
              </div>
              <div
                ref={start}
                tabIndex={-1}
                className="min-h-0 flex-1 overflow-y-auto overscroll-contain px-5 pt-1 pb-[env(safe-area-inset-bottom)] outline-none"
              >
                {body}
              </div>
            </>
          )}
        </DrawerContent>
      </Drawer>
    )

  return (
    <Dialog open={open} onOpenChange={(next) => !next && onClose()}>
      <DialogContent
        initialFocus={start}
        showCloseButton={false}
        className="flex h-[min(46rem,calc(100svh-4rem))] flex-col gap-0 p-0 sm:max-w-[44rem]"
      >
        {frame(
          <>
            <div className="relative shrink-0 px-6 pt-5 pb-4">
              <DialogTitle className="font-display text-xl">Settings</DialogTitle>
              <DialogDescription className="mb-4 truncate">Signed in on {client}</DialogDescription>
              {tabs}
              <Button
                variant="ghost"
                size="icon-sm"
                aria-label="Close"
                onClick={onClose}
                className="absolute top-4 right-4 text-muted-foreground hover:text-foreground"
              >
                <XIcon />
              </Button>
            </div>
            <div
              ref={start}
              tabIndex={-1}
              className="min-h-0 flex-1 overflow-y-auto overscroll-contain border-t border-foreground/8 px-6 pt-5 outline-none"
            >
              {body}
            </div>
          </>
        )}
      </DialogContent>
    </Dialog>
  )
}

const MODE_ICON: Record<ThemeMode, LucideIcon> = { light: SunIcon, dark: MoonIcon, system: MonitorIcon }
const MODE_LABEL: Record<ThemeMode, string> = { light: "Light", dark: "Dark", system: "System" }

function AppearanceTab() {
  const { theme, setTheme, effects, setEffects } = useTheme()
  return (
    <div className="flex flex-col gap-8">
      <Rows>
        <Row label="Mode" hint="System follows this device.">
          <ToggleGroup
            value={[theme]}
            onValueChange={(v) => v[0] && setTheme(v[0] as ThemeMode)}
            variant="outline"
          >
            {(["light", "dark", "system"] as const).map((m) => {
              const Icon = MODE_ICON[m]
              return (
                <ToggleGroupItem key={m} value={m} aria-label={MODE_LABEL[m]}>
                  <Icon /> <span className="hidden sm:inline">{MODE_LABEL[m]}</span>
                </ToggleGroupItem>
              )
            })}
          </ToggleGroup>
        </Row>
        <Row
          label="Effects"
          hint="The moving relay field on the overview and the silk behind sign-in. Off draws them still and saves battery."
        >
          <Switch checked={effects} onCheckedChange={setEffects} aria-label="Effects" />
        </Row>
      </Rows>
      <ThemeSection />
    </div>
  )
}
