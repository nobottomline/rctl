import { useSyncExternalStore } from "react"
import {
  ChevronLeftIcon,
  ChevronRightIcon,
  DownloadIcon,
  type LucideIcon,
  MonitorIcon,
  MoonIcon,
  PaletteIcon,
  ServerIcon,
  SunIcon,
  UsersIcon,
} from "lucide-react"
import { PageHeader } from "@/components/app/page"
import { Row, Rows } from "@/components/app/settings-rows"
import { ThemeSection } from "@/components/app/theme-section"
import { useTheme, type ThemeMode } from "@/components/theme-provider"
import { Switch } from "@/components/ui/switch"
import { ToggleGroup, ToggleGroupItem } from "@/components/ui/toggle-group"
import { SessionsSection } from "@/pages/sessions"
import { RelayStatusSection } from "@/features/relay/relay-status"
import { UpdatesSection } from "@/features/relay/host-updates"
import { navigate, useRoute, type SettingsSection } from "@/lib/router"
import { cn } from "@/lib/utils"

type SectionEntry = { id: SettingsSection; label: string; hint: string; icon: LucideIcon }

/** The settings sections in the order the page lists them. */
export const SETTINGS_SECTIONS: SectionEntry[] = [
  { id: "appearance", label: "Appearance", hint: "Light and dark themes, your own themes, effects.", icon: PaletteIcon },
  { id: "relay", label: "Relay", hint: "Version, protocol, uptime and device configuration.", icon: ServerIcon },
  { id: "updates", label: "Server updates", hint: "Update the relay and choose when it may update itself.", icon: DownloadIcon },
  { id: "sessions", label: "Admin sessions", hint: "Browsers signed in to this console.", icon: UsersIcon },
]

// Below 44rem `main` is always narrower than @2xl/main (42rem), so the
// detail pane is hidden whenever no section is chosen; checking 44rem keeps
// the two-column layout mounted wherever @2xl/main can be active, while a
// phone renders only the list it shows.
const WIDE_SETTINGS_QUERY = "(min-width: 44rem)"

function subscribeWide(onChange: () => void) {
  const mql = window.matchMedia(WIDE_SETTINGS_QUERY)
  mql.addEventListener("change", onChange)
  return () => mql.removeEventListener("change", onChange)
}

function useWideSettings(): boolean {
  return useSyncExternalStore(
    subscribeWide,
    () => window.matchMedia(WIDE_SETTINGS_QUERY).matches,
    () => true
  )
}

export function SettingsPage() {
  const { section: current } = useRoute()
  const wide = useWideSettings()
  const showDetail = wide || current !== undefined
  const active = SETTINGS_SECTIONS.find((s) => s.id === (current ?? "appearance")) ?? SETTINGS_SECTIONS[0]
  const go = (section?: SettingsSection) => navigate({ page: "settings", section })

  return (
    <div>
      {/* Narrow content (phones, tablets beside the sidebar): a drill-in
          list. Wide content: index and section side by side. */}
      <div className={cn("@2xl/main:hidden", current && "hidden")}>
        <PageHeader title="Settings" />
        <ul className="divide-y border-y">
          {SETTINGS_SECTIONS.map((s) => (
            <li key={s.id}>
              <button type="button" onClick={() => go(s.id)} className="flex w-full items-center gap-3 py-3.5 text-left">
                <s.icon className="size-5 text-muted-foreground" strokeWidth={1.8} />
                <span className="min-w-0 flex-1">
                  <span className="block text-[15px] font-medium">{s.label}</span>
                  <span className="block truncate text-[12.5px] text-muted-foreground">{s.hint}</span>
                </span>
                <ChevronRightIcon className="size-4 text-muted-foreground" />
              </button>
            </li>
          ))}
        </ul>
      </div>

      {showDetail && (
        <div className={cn("hidden @2xl/main:block", current && "block")}>
          <div className="@2xl/main:hidden">
            <button
              type="button"
              onClick={() => go()}
              className="mb-3 -ml-1 flex items-center gap-1 text-[13px] text-muted-foreground"
            >
              <ChevronLeftIcon className="size-4" /> Settings
            </button>
          </div>
          <div className="hidden @2xl/main:block">
            <PageHeader title="Settings" />
          </div>
          <div className="grid gap-8 @2xl/main:grid-cols-[13rem_minmax(0,1fr)] @2xl/main:gap-12">
            <nav aria-label="Settings sections" className="hidden @2xl/main:block">
              <ul className="flex flex-col gap-0.5 md:sticky md:top-20">
                {SETTINGS_SECTIONS.map((s) => (
                  <li key={s.id}>
                    <button
                      type="button"
                      onClick={() => go(s.id)}
                      aria-current={active.id === s.id ? "page" : undefined}
                      className={cn(
                        "flex h-9 w-full items-center gap-2.5 rounded-lg px-2.5 text-[13.5px] font-medium text-text-2 transition-colors hover:bg-wash hover:text-foreground",
                        active.id === s.id && "bg-wash-strong text-foreground hover:bg-wash-strong"
                      )}
                    >
                      <s.icon className={cn("size-[17px]", active.id === s.id && "text-brand")} strokeWidth={1.8} />
                      {s.label}
                    </button>
                  </li>
                ))}
              </ul>
            </nav>
            <div className="min-w-0">
              <div className="mb-5">
                <h2 className="text-[18px] font-semibold tracking-[-0.02em]">{active.label}</h2>
                <p className="mt-0.5 text-[13px] text-muted-foreground">{active.hint}</p>
              </div>
              {active.id === "appearance" && <AppearanceSection />}
              {active.id === "relay" && <RelayStatusSection />}
              {active.id === "updates" && <UpdatesSection />}
              {active.id === "sessions" && <SessionsSection />}
            </div>
          </div>
        </div>
      )}
    </div>
  )
}

const MODE_ICON: Record<ThemeMode, LucideIcon> = { light: SunIcon, dark: MoonIcon, system: MonitorIcon }
const MODE_LABEL: Record<ThemeMode, string> = { light: "Light", dark: "Dark", system: "System" }

function AppearanceSection() {
  const { theme, setTheme, effects, setEffects } = useTheme()
  return (
    <div className="flex flex-col gap-8">
      <Rows>
        <Row label="Mode" hint="System follows your device.">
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
        <Row label="Effects" hint="Animated silk behind the overview and the sign-in screen. Off saves battery.">
          <Switch checked={effects} onCheckedChange={setEffects} aria-label="Effects" />
        </Row>
      </Rows>
      <ThemeSection />
    </div>
  )
}
