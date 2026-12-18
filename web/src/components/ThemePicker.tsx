import { useRef, type ReactElement, type RefObject } from 'react'
import { Check, Trash2, Upload } from 'lucide-react'
import { Popover, PopoverContent, PopoverTitle, PopoverTrigger } from './ui/popover'
import { Segmented } from './ui/segmented'
import { Button } from './ui/button'
import { cn } from '../lib/cn'
import { toast } from '../lib/toast'
import { MAX_THEME_BYTES, parseCustomTheme, resolveTheme, themeProblems, THEME_ID, type ResolvedTheme, type ThemeKind } from '../lib/theme/theme'
import { selectTheme, setCustomThemes, setThemeMode, useTheme, type ThemeMode } from '../lib/theme/store'

// Appearance and themes: the six built-in themes plus custom ones, which are
// imported as the same theme files the relay admin exports. The choice is
// kept in this browser (lib/theme/store.ts). It opens beside the control
// rail (or the guest's) rather than over it where the window has room.
export function ThemePicker({ trigger, anchor, side = 'left', align = 'start', open, onOpenChange, beside: besideProp }: {
  /** Omit to open it from elsewhere (a menu item) with `open` and `anchor`. */
  trigger?: ReactElement
  /** The surface to open beside; the trigger by default. */
  anchor?: RefObject<HTMLElement | null>
  side?: 'top' | 'bottom' | 'left' | 'right'
  align?: 'start' | 'center' | 'end'
  open?: boolean
  onOpenChange?: (open: boolean) => void
  /** Force the side placement (the rail knows it has room beside it). */
  beside?: boolean
}) {
  const theme = useTheme()
  const file = useRef<HTMLInputElement>(null)
  // Beside its anchor only where the window has room for both; on a phone
  // it drops below its button.
  const beside = besideProp ?? (typeof window !== 'undefined' && window.innerWidth >= 640)

  const importTheme = async (picked: File | undefined) => {
    if (!picked) return
    try {
      if (picked.size > MAX_THEME_BYTES) throw new Error('This theme file is too large.')
      const parsed = parseCustomTheme(JSON.parse(await picked.text()))
      if (!parsed) throw new Error('This is not a theme file.')
      const slug = parsed.name.toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '').slice(0, 40)
      const id = parsed.id ?? (THEME_ID.test(slug) ? slug : `theme-${Date.now().toString(36)}`)
      const custom = { ...parsed, id }
      const resolved = resolveTheme(custom)
      const problems = themeProblems(resolved.tokens)
      if (problems.length) throw new Error(`Some colors are too low in contrast: ${problems[0]}.`)
      setCustomThemes([...theme.custom.filter((existing) => existing.id !== id), custom])
      selectTheme(resolved.kind, id)
      if (theme.resolved !== resolved.kind && theme.mode !== 'system') setThemeMode(resolved.kind)
      toast.success(`${resolved.name} added`)
    } catch (error) {
      toast.error(error instanceof SyntaxError ? 'This is not a theme file.' : error instanceof Error ? error.message : 'Could not read the theme.')
    }
  }

  const remove = (target: ResolvedTheme) => {
    setCustomThemes(theme.custom.filter((existing) => existing.id !== target.id))
    toast(`${target.name} removed`)
  }

  const list = (kind: ThemeKind) => (
    <div role="radiogroup" aria-label={kind === 'light' ? 'Light theme' : 'Dark theme'} className="flex flex-col gap-0.5">
      <div className="px-1 pb-1 text-[11px] font-medium text-muted-foreground">{kind === 'light' ? 'Light theme' : 'Dark theme'}</div>
      {theme.themes.filter((item) => item.kind === kind).map((item) => {
        const selected = theme.selection[kind] === item.id
        return (
          <div key={item.id} className="group/theme flex items-center gap-1">
            <button
              type="button"
              role="radio"
              aria-checked={selected}
              onClick={() => selectTheme(kind, item.id)}
              className={cn(
                'flex min-h-9 min-w-0 flex-1 items-center gap-2.5 rounded-lg px-2 text-left text-[13px] outline-none transition-colors hover:bg-wash focus-visible:ring-3 focus-visible:ring-ring/40',
                selected && 'bg-wash',
              )}
            >
              <Swatch theme={item} />
              <span className="min-w-0 flex-1 truncate">{item.name}</span>
              {selected && <Check className="size-4 shrink-0" />}
            </button>
            {!item.builtin && (
              <button
                type="button"
                onClick={() => remove(item)}
                aria-label={`Remove ${item.name}`}
                className="grid size-8 shrink-0 place-items-center rounded-full text-muted-foreground outline-none transition-colors hover:bg-wash hover:text-destructive focus-visible:ring-3 focus-visible:ring-ring/40"
              >
                <Trash2 className="size-3.5" />
              </button>
            )}
          </div>
        )
      })}
    </div>
  )

  return (
    <Popover open={open} onOpenChange={onOpenChange ? (next) => onOpenChange(next) : undefined}>
      {trigger && <PopoverTrigger render={trigger} />}
      <PopoverContent
        side={beside ? side : 'bottom'}
        align={beside ? align : 'end'}
        anchor={beside || !trigger ? anchor : undefined}
        className="w-[17.5rem]"
      >
        <div className="flex items-center justify-between gap-2">
          <PopoverTitle>Appearance</PopoverTitle>
          <Segmented<ThemeMode>
            label="Appearance"
            value={theme.mode}
            onChange={setThemeMode}
            options={[{ value: 'light', label: 'Light' }, { value: 'dark', label: 'Dark' }, { value: 'system', label: 'Auto' }]}
          />
        </div>
        {list('light')}
        {list('dark')}
        <input ref={file} type="file" accept="application/json,.json" hidden onChange={(event) => { void importTheme(event.target.files?.[0]); event.target.value = '' }} />
        <Button variant="secondary" size="sm" className="self-start" onClick={() => file.current?.click()}>
          <Upload />
          Import theme file
        </Button>
      </PopoverContent>
    </Popover>
  )
}

function Swatch({ theme }: { theme: ResolvedTheme }) {
  const { background, popover, accent, text } = theme.tokens
  return (
    <span aria-hidden className="relative grid size-6 shrink-0 place-items-center overflow-hidden rounded-full ring-1 ring-foreground/12" style={{ background }}>
      <span className="absolute inset-y-0 right-0 w-1/2" style={{ background: popover }} />
      <span className="relative size-2.5 rounded-full" style={{ background: accent, boxShadow: `0 0 0 1.5px ${text}22` }} />
    </span>
  )
}
