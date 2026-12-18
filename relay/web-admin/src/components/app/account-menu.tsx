import type { ReactNode } from "react"
import { DownloadIcon, LogOutIcon, RefreshCwIcon, Settings2Icon } from "lucide-react"
import { useTheme, type ThemeMode } from "@/components/theme-provider"
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuGroup,
  DropdownMenuItem,
  DropdownMenuLabel,
  DropdownMenuRadioGroup,
  DropdownMenuRadioItem,
  DropdownMenuSeparator,
  DropdownMenuTrigger,
} from "@/components/ui/dropdown-menu"
import { useAdminData } from "@/lib/admin-data"
import { describeClient } from "@/lib/format"
import { useRelayUpdate } from "@/lib/relay-update"
import { openSettings } from "@/lib/router"
import { cn } from "@/lib/utils"
import { AVATAR_BUTTON } from "./avatar"

const THEME_LABEL: Record<ThemeMode, string> = { light: "Light", dark: "Dark", system: "System" }

/** The admin: who is signed in here, settings, the theme, signing out. */
export function AccountMenu({ label, avatar }: { label: string; avatar: ReactNode }) {
  const { sessions, signOut, refresh, refreshing } = useAdminData()
  const { theme, setTheme } = useTheme()
  const update = useRelayUpdate()
  const current = sessions.find((s) => s.current)
  const client = current
    ? describeClient(current.user_agent, current.client_hints, current.touch_points)
    : "this browser"
  return (
    // Mounted by the avatar's first press, so it opens at once.
    <DropdownMenu defaultOpen>
      <DropdownMenuTrigger render={<button type="button" aria-label={label} className={AVATAR_BUTTON} />}>
        {avatar}
      </DropdownMenuTrigger>
      <DropdownMenuContent align="end" className="w-64">
        <DropdownMenuGroup>
          <DropdownMenuLabel className="flex flex-col gap-0.5 py-2">
            <span className="text-[13px] font-medium text-foreground">Admin</span>
            <span className="truncate text-[12px] font-normal">Signed in on {client}</span>
          </DropdownMenuLabel>
        </DropdownMenuGroup>
        <DropdownMenuSeparator />
        <DropdownMenuItem onClick={() => openSettings("appearance")}>
          <Settings2Icon />
          Settings
        </DropdownMenuItem>
        {update && (
          <DropdownMenuItem onClick={() => openSettings("updates")}>
            <DownloadIcon />
            <span className="flex-1">Relay {update.latest}</span>
            <span className="size-2 rounded-full bg-brand" aria-hidden />
          </DropdownMenuItem>
        )}
        <DropdownMenuItem disabled={refreshing} onClick={refresh} closeOnClick={false}>
          <RefreshCwIcon className={cn(refreshing && "animate-spin")} />
          Refresh now
        </DropdownMenuItem>
        <DropdownMenuSeparator />
        <DropdownMenuGroup>
          <DropdownMenuLabel>Theme</DropdownMenuLabel>
          <DropdownMenuRadioGroup value={theme} onValueChange={(v) => setTheme(v as ThemeMode)}>
            {(["light", "dark", "system"] as const).map((value) => (
              <DropdownMenuRadioItem key={value} value={value} closeOnClick={false}>
                {THEME_LABEL[value]}
              </DropdownMenuRadioItem>
            ))}
          </DropdownMenuRadioGroup>
        </DropdownMenuGroup>
        <DropdownMenuSeparator />
        <DropdownMenuItem variant="destructive" onClick={() => void signOut()}>
          <LogOutIcon />
          Sign out
        </DropdownMenuItem>
      </DropdownMenuContent>
    </DropdownMenu>
  )
}
