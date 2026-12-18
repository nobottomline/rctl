import { useMemo, useRef, useState, type ReactNode } from "react"
import { defaultFilter } from "cmdk"
import {
  ActivityIcon,
  LayoutGridIcon,
  Link2Icon,
  LogOutIcon,
  type LucideIcon,
  MonitorIcon,
  MonitorSmartphoneIcon,
  MoonIcon,
  PaletteIcon,
  PlusIcon,
  RefreshCwIcon,
  ServerIcon,
  Settings2Icon,
  SmartphoneIcon,
  SunIcon,
  UsersIcon,
  DownloadIcon,
} from "lucide-react"
import { Presence, DeviceStatusPill } from "@/components/app/status"
import { useTheme, type ThemeMode } from "@/components/theme-provider"
import { Button } from "@/components/ui/button"
import {
  Command,
  CommandDialog,
  CommandGroup,
  CommandInput,
  CommandItem,
  CommandList,
  CommandShortcut,
} from "@/components/ui/command"
import {
  Drawer,
  DrawerContent,
  DrawerDescription,
  DrawerTitle,
} from "@/components/ui/drawer"
import { Kbd } from "@/components/ui/kbd"
import { useIsMobile } from "@/hooks/use-mobile"
import { useAdminData } from "@/lib/admin-data"
import { fmtRel } from "@/lib/format"
import { navigate, type Destination as Route } from "@/lib/router"
import { cn } from "@/lib/utils"
import type { Controller, Device } from "@/types"

/*
 * Search (⌘K): every page, device and controller, and the few actions that
 * make sense from anywhere. Enter runs the highlighted row; on desktop a
 * preview beside the list says what it is before it opens.
 */

type Group = "pages" | "devices" | "controllers" | "actions"

const HEADINGS: Record<Group, string> = {
  pages: "Pages",
  devices: "Devices",
  controllers: "Controllers",
  actions: "Actions",
}

type Entry = {
  value: string
  group: Group
  label: string
  detail?: string
  keywords?: string[]
  icon: LucideIcon
  trailing?: ReactNode
  checked?: boolean
  /** What Enter does, for the footer and the preview's button. */
  verb: string
  run: () => void
  preview: { title: string; about: string; facts?: [string, ReactNode][] }
}

const PAGES: { label: string; route: Route; icon: LucideIcon; about: string; keywords?: string[] }[] = [
  { label: "Overview", route: { page: "overview" }, icon: LayoutGridIcon, about: "The relay at a glance: devices, controllers, guests and recent activity." },
  { label: "Devices", route: { page: "devices" }, icon: MonitorSmartphoneIcon, about: "Every enrolled iPhone and iPad: approve, update, open, revoke.", keywords: ["ipad", "iphone"] },
  { label: "Add device", route: { page: "enroll" }, icon: PlusIcon, about: "Create an enrollment token or a personalized package for a new device.", keywords: ["enroll", "token", "package"] },
  { label: "Controllers", route: { page: "controllers" }, icon: SmartphoneIcon, about: "Paired controller apps and what each may do.", keywords: ["pair", "app"] },
  { label: "Guests", route: { page: "guests" }, icon: Link2Icon, about: "Temporary browser links that let someone use one device.", keywords: ["share", "link", "temporary"] },
  { label: "Activity", route: { page: "activity" }, icon: ActivityIcon, about: "Who did what on the relay, and when.", keywords: ["audit", "log", "history"] },
  { label: "Settings", route: { page: "settings" }, icon: Settings2Icon, about: "Appearance, relay status, server updates and admin sessions." },
  { label: "Appearance", route: { page: "settings", section: "appearance" }, icon: PaletteIcon, about: "Light and dark themes, your own themes, effects.", keywords: ["theme", "dark", "light"] },
  { label: "Relay status", route: { page: "settings", section: "relay" }, icon: ServerIcon, about: "Version, protocol, uptime and device update configuration.", keywords: ["version"] },
  { label: "Server updates", route: { page: "settings", section: "updates" }, icon: DownloadIcon, about: "Update the relay server and choose when it may update itself.", keywords: ["upgrade", "release"] },
  { label: "Admin sessions", route: { page: "settings", section: "sessions" }, icon: UsersIcon, about: "Browsers signed in to this console.", keywords: ["sign out", "logout"] },
]

const THEMES: { mode: ThemeMode; label: string; icon: LucideIcon }[] = [
  { mode: "light", label: "Light theme", icon: SunIcon },
  { mode: "dark", label: "Dark theme", icon: MoonIcon },
  { mode: "system", label: "Follow the system theme", icon: MonitorIcon },
]

export function CommandMenu({
  open,
  onOpenChange,
}: {
  open: boolean
  onOpenChange: (open: boolean) => void
}) {
  const mobile = useIsMobile()
  const input = useRef<HTMLInputElement>(null)
  const palette = open && (
    <Palette mobile={mobile} inputRef={input} onClose={() => onOpenChange(false)} />
  )
  if (mobile)
    return (
      <Drawer open={open} onOpenChange={onOpenChange} showSwipeHandle>
        <DrawerContent
          initialFocus={input}
          className="h-[calc(100dvh-max(2.5rem,env(safe-area-inset-top)))] max-h-none"
        >
          <DrawerTitle className="sr-only">Search</DrawerTitle>
          <DrawerDescription className="sr-only">Pages, devices, controllers and actions</DrawerDescription>
          {palette}
        </DrawerContent>
      </Drawer>
    )
  return (
    <CommandDialog
      open={open}
      onOpenChange={onOpenChange}
      initialFocus={input}
      title="Search"
      description="Pages, devices, controllers and actions"
      className="top-[max(1rem,calc(50%-17.5rem))] flex h-[min(32rem,calc(100svh-2rem))] w-180 max-w-[calc(100%-2rem)] flex-col gap-0 sm:max-w-[calc(100%-2rem)]"
    >
      {palette}
    </CommandDialog>
  )
}

function Palette({
  mobile,
  inputRef,
  onClose,
}: {
  mobile: boolean
  inputRef: React.RefObject<HTMLInputElement | null>
  onClose: () => void
}) {
  const { devices, controllers, refresh, signOut } = useAdminData()
  const { theme, setTheme } = useTheme()
  const [query, setQuery] = useState("")
  const [value, setValue] = useState("")

  const entries = useMemo<Entry[]>(() => {
    const go = (route: Route) => () => navigate(route)
    const list: Entry[] = PAGES.map((p) => ({
      value: `page:${p.label}`,
      group: "pages",
      label: p.label,
      keywords: p.keywords,
      icon: p.icon,
      verb: "Open",
      run: go(p.route),
      preview: { title: p.label, about: p.about },
    }))
    for (const d of devices) list.push(deviceEntry(d))
    for (const c of controllers) list.push(controllerEntry(c))
    list.push({
      value: "action:refresh",
      group: "actions",
      label: "Refresh",
      icon: RefreshCwIcon,
      verb: "Refresh",
      run: refresh,
      preview: { title: "Refresh", about: "Load everything from the relay again. The console also refreshes on its own every few seconds." },
    })
    for (const t of THEMES)
      list.push({
        value: `theme:${t.mode}`,
        group: "actions",
        label: t.label,
        keywords: ["theme", "appearance"],
        icon: t.icon,
        checked: theme === t.mode,
        verb: "Switch",
        run: () => setTheme(t.mode),
        preview: { title: t.label, about: "Saved in this browser. Choose the palettes in Settings, Appearance." },
      })
    list.push({
      value: "action:sign-out",
      group: "actions",
      label: "Sign out",
      icon: LogOutIcon,
      verb: "Sign out",
      run: () => void signOut(),
      preview: { title: "Sign out", about: "End this browser's admin session. Other sessions stay signed in." },
    })
    return list
  }, [devices, controllers, refresh, signOut, theme, setTheme])

  const search = query.trim()
  const visible = useMemo(() => {
    const ranked = search
      ? entries
          .map((e) => ({
            e,
            score: defaultFilter(e.label, search, [...(e.detail ? [e.detail] : []), ...(e.keywords ?? [])]),
          }))
          .filter((h) => h.score > 0)
          .sort((a, b) => b.score - a.score)
          .map((h) => h.e)
      : entries.filter((e) => e.group === "pages" || e.group === "actions" || e.group === "devices")
    const groups: { group: Group; entries: Entry[] }[] = []
    for (const group of ["pages", "devices", "controllers", "actions"] as Group[]) {
      const list = ranked.filter((e) => e.group === group)
      if (list.length) groups.push({ group, entries: search ? list : list.slice(0, group === "devices" ? 6 : 20) })
    }
    return groups
  }, [entries, search])

  const flat = visible.flatMap((g) => g.entries)
  const active = flat.find((e) => e.value === value) ?? flat[0]
  const select = (entry: Entry) => {
    onClose()
    entry.run()
  }

  return (
    <Command
      shouldFilter={false}
      loop
      value={active?.value ?? ""}
      onValueChange={setValue}
      className="min-h-0 flex-1 p-0"
    >
      <CommandInput
        ref={inputRef}
        value={query}
        onValueChange={setQuery}
        placeholder={mobile ? "Search" : "Search pages, devices, controllers…"}
        wrapperClassName={cn("m-0 gap-3 px-5 [&>svg]:size-[18px]", mobile ? "h-14" : "h-15")}
        className="text-[17px] md:text-[17px]"
        after={
          mobile && (
            <Button variant="ghost" size="sm" className="-mr-2 shrink-0 text-[15px]" onClick={onClose}>
              Cancel
            </Button>
          )
        }
      />
      <div className="flex min-h-0 flex-1">
        <CommandList
          className={cn(
            "max-h-none min-w-0 flex-1 scroll-py-2 overscroll-contain px-2 py-1.5",
            mobile && "pb-[max(0.75rem,env(safe-area-inset-bottom))]"
          )}
        >
          {visible.map(({ group, entries }) => (
            <CommandGroup key={group} heading={HEADINGS[group]} className="**:[[cmdk-group-heading]]:pt-2.5">
              {entries.map((e) => (
                <CommandItem
                  key={e.value}
                  value={e.value}
                  onSelect={() => select(e)}
                  data-checked={e.checked ? "true" : undefined}
                  className={cn("gap-3 rounded-lg px-2.5", mobile ? "min-h-12 text-[15px]" : "min-h-10")}
                >
                  <Tile icon={e.icon} />
                  <span className="min-w-0 flex-1 truncate">
                    {e.label}
                    {e.detail && <span className="text-muted-foreground"> · {e.detail}</span>}
                  </span>
                  {e.trailing && (
                    <CommandShortcut className="flex items-center tabular tracking-normal">{e.trailing}</CommandShortcut>
                  )}
                </CommandItem>
              ))}
            </CommandGroup>
          ))}
          {flat.length === 0 && (
            <div className="flex h-full min-h-40 flex-col items-center justify-center gap-1 px-6 text-center">
              <p className="text-sm font-medium">Nothing found</p>
              <p className="text-[13px] text-muted-foreground">Try a device name, a page, or an action.</p>
            </div>
          )}
        </CommandList>
        {!mobile && (
          <aside aria-label="Preview" className="flex w-70 shrink-0 flex-col overflow-hidden border-l border-foreground/8">
            {active && (
              <div key={active.value} className="flex min-h-0 flex-1 flex-col p-5">
                <div className="min-h-0 flex-1 overflow-hidden">
                  <Tile icon={active.icon} large />
                  <h3 className="mt-4 text-base font-semibold tracking-[-0.01em] break-words">{active.preview.title}</h3>
                  <p className="mt-1 text-[13px] leading-relaxed text-muted-foreground">{active.preview.about}</p>
                  {active.preview.facts && (
                    <dl className="mt-4 grid grid-cols-[auto_minmax(0,1fr)] gap-x-4 gap-y-1.5 border-t border-foreground/8 pt-4 text-[13px]">
                      {active.preview.facts.map(([label, v]) => (
                        <div key={label} className="contents">
                          <dt className="text-muted-foreground">{label}</dt>
                          <dd className="truncate text-right">{v}</dd>
                        </div>
                      ))}
                    </dl>
                  )}
                </div>
                <div className="flex shrink-0 flex-col gap-1.5 pt-3">
                  <Button size="sm" className="w-full" onClick={() => select(active)}>
                    <span className="truncate">{active.verb}</span>
                  </Button>
                </div>
              </div>
            )}
          </aside>
        )}
      </div>
      {!mobile && (
        <footer className="flex h-10 shrink-0 items-center gap-4 border-t border-foreground/8 px-4 text-xs text-muted-foreground">
          <Hint keys={["↑", "↓"]} label="Move" />
          {active && <Hint keys={["↵"]} label={active.verb} />}
          <span className="ml-auto">
            <Hint keys={["Esc"]} label="Close" />
          </span>
        </footer>
      )}
    </Command>
  )
}

function deviceEntry(d: Device): Entry {
  return {
    value: `device:${d.id}`,
    group: "devices",
    label: d.name,
    detail: d.status === "approved" ? undefined : d.status,
    keywords: [d.id, d.package_version || d.daemon_version || ""],
    icon: MonitorSmartphoneIcon,
    trailing: <Presence online={d.online} />,
    verb: "Open",
    run: () => navigate({ page: "devices", id: d.id }),
    preview: {
      title: d.name,
      about: d.online ? "Connected to the relay now." : `Last seen ${fmtRel(d.last_seen_at)}.`,
      facts: [
        ["Status", <span className="inline-flex items-center gap-1.5">{d.status === "approved" ? "Approved" : <DeviceStatusPill status={d.status} />}</span>],
        ["Version", <span className="font-figure">{d.package_version || d.daemon_version || "—"}</span>],
        ["Updated", fmtRel(d.updated_at)],
      ],
    },
  }
}

function controllerEntry(c: Controller): Entry {
  const model = c.client?.model_name || c.platform
  return {
    value: `controller:${c.id}`,
    group: "controllers",
    label: c.name,
    detail: c.status === "revoked" ? "revoked" : undefined,
    keywords: [c.id, model],
    icon: SmartphoneIcon,
    trailing: c.status === "active" ? <Presence online={c.presence === "online"} /> : undefined,
    verb: "Open",
    run: () => navigate({ page: "controllers", id: c.id }),
    preview: {
      title: c.name,
      about: c.status === "revoked" ? "Access revoked." : `${model}. ${c.scopes.length} permission${c.scopes.length === 1 ? "" : "s"}.`,
      facts: [
        ["Platform", model],
        ["Last seen", fmtRel(c.last_seen_at)],
        ["Sessions", String(c.open_sessions ?? 0)],
      ],
    },
  }
}

function Tile({ icon: Icon, large }: { icon: LucideIcon; large?: boolean }) {
  return (
    <span
      className={cn(
        "flex shrink-0 items-center justify-center bg-wash text-muted-foreground group-data-selected/command-item:text-foreground",
        large ? "size-11 rounded-xl" : "size-6 rounded-md"
      )}
    >
      <Icon className={large ? "size-5" : "size-3.5"} />
    </span>
  )
}

function Hint({ keys, label }: { keys: string[]; label: string }) {
  return (
    <span className="flex min-w-0 items-center gap-1.5 whitespace-nowrap">
      <span className="flex gap-1">
        {keys.map((k) => (
          <Kbd key={k}>{k}</Kbd>
        ))}
      </span>
      <span className="truncate">{label}</span>
    </span>
  )
}
