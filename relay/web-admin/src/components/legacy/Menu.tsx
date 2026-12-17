import type { ComponentType, ReactElement, ReactNode } from 'react'
import type { LucideProps } from 'lucide-react'
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuGroup,
  DropdownMenuItem,
  DropdownMenuLabel,
  DropdownMenuSeparator,
  DropdownMenuTrigger,
} from '@/components/ui/dropdown-menu'

// The older panels' dropdown, drawn with the new menu. In new code, build a
// MenuAction[] and render it with components/app/action-menu.

export function Menu({ trigger, children, align = 'end' }: { trigger: ReactElement; children: ReactNode; align?: 'start' | 'center' | 'end' }) {
  return (
    <DropdownMenu>
      <DropdownMenuTrigger render={trigger as ReactElement<Record<string, unknown>>} />
      <DropdownMenuContent align={align} className="min-w-48">
        {children}
      </DropdownMenuContent>
    </DropdownMenu>
  )
}

export type MenuItemProps = {
  icon?: ComponentType<LucideProps>
  danger?: boolean
  onSelect?: () => void
  disabled?: boolean
  className?: string
  children?: ReactNode
}

export function MenuItem({ icon: Icon, danger = false, onSelect, disabled, className, children }: MenuItemProps) {
  return (
    <DropdownMenuItem variant={danger ? 'destructive' : 'default'} disabled={disabled} className={className} onClick={() => onSelect?.()}>
      {Icon && <Icon />}
      {children}
    </DropdownMenuItem>
  )
}

export function MenuSeparator() {
  return <DropdownMenuSeparator />
}

export function MenuLabel({ children }: { children: ReactNode }) {
  return (
    <DropdownMenuGroup>
      <DropdownMenuLabel>{children}</DropdownMenuLabel>
    </DropdownMenuGroup>
  )
}
