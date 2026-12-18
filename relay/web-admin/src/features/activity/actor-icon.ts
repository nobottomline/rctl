import { BotIcon, LinkIcon, MonitorSmartphoneIcon, SmartphoneIcon, UserRoundIcon, type LucideIcon } from "lucide-react"

/** The glyph for each kind of actor, beside its name. */
export const KIND_ICON: Record<string, LucideIcon> = {
  admin: UserRoundIcon,
  controller: SmartphoneIcon,
  guest: LinkIcon,
  device: MonitorSmartphoneIcon,
  system: BotIcon,
}
