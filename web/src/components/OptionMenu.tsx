import { ChevronDown } from 'lucide-react'
import { cn } from '../lib/cn'
import { Menu, MenuContent, MenuRadioGroup, MenuRadioItem, MenuTrigger } from './ui/menu'

// A compact single choice: a field-like trigger that opens a radio menu.
export function OptionMenu({ label, value, options, disabled, onChange, className }: {
  label: string
  value: string
  options: readonly (readonly [string, string])[]
  disabled?: boolean
  onChange: (value: string) => void
  className?: string
}) {
  return (
    <Menu>
      <MenuTrigger
        disabled={disabled}
        aria-label={label}
        className={cn(
          'flex h-9 w-full min-w-0 items-center justify-between gap-2 rounded-lg border border-foreground/12 bg-card px-2.5 text-left text-[13px] text-foreground outline-none transition-colors hover:bg-raised focus-visible:border-ring focus-visible:ring-1 focus-visible:ring-ring disabled:pointer-events-none disabled:opacity-50 data-[popup-open]:bg-raised dark:border-foreground/10 dark:bg-wash dark:hover:bg-wash-strong dark:data-[popup-open]:bg-wash-strong',
          className,
        )}
      >
        <span className="truncate">{options.find(([key]) => key === value)?.[1]}</span>
        <ChevronDown className="size-3.5 shrink-0 text-muted-foreground" />
      </MenuTrigger>
      <MenuContent align="start">
        <MenuRadioGroup value={value} onValueChange={(next) => onChange(String(next))} aria-label={label}>
          {options.map(([key, text]) => <MenuRadioItem key={key} value={key}>{text}</MenuRadioItem>)}
        </MenuRadioGroup>
      </MenuContent>
    </Menu>
  )
}
