import { useRef, useState } from 'react'
import { cn } from '../lib/cn'

// The keys a touch keyboard lacks, in a row under the terminal: esc, tab, a
// sticky ctrl, ^C, the arrows, then the rest. Each sends the bytes a real
// terminal would. Keys act on pointerdown and prevent the default, so focus
// never leaves the terminal and the soft keyboard stays up.
const KEYS: { label: string; seq: string; name?: string }[] = [
  { label: 'esc', seq: '\x1b', name: 'Escape' },
  { label: 'tab', seq: '\t', name: 'Tab' },
  { label: '^C', seq: '\x03', name: 'Control C' },
  { label: '←', seq: '\x1b[D', name: 'Left' },
  { label: '↑', seq: '\x1b[A', name: 'Up' },
  { label: '↓', seq: '\x1b[B', name: 'Down' },
  { label: '→', seq: '\x1b[C', name: 'Right' },
  { label: '^D', seq: '\x04', name: 'Control D' },
  { label: '^Z', seq: '\x1a', name: 'Control Z' },
  { label: '^L', seq: '\x0c', name: 'Control L' },
  { label: '|', seq: '|' },
  { label: '~', seq: '~' },
  { label: '/', seq: '/' },
  { label: '-', seq: '-' },
]

/** Ctrl applied to one typed character: letters and @[\]^_ map to C0 controls. */
export function withCtrl(data: string): string {
  if (data.length !== 1) return data
  const code = data.toUpperCase().charCodeAt(0)
  return code >= 0x40 && code <= 0x5f ? String.fromCharCode(code & 0x1f) : data
}

/**
 * A sticky ctrl for the terminal's own input: `filter` passes typed data
 * through, applying ctrl once after the ctrl key was tapped.
 */
export function useCtrlLatch() {
  const [armed, setArmed] = useState(false)
  const ref = useRef(false)
  const set = (value: boolean) => {
    ref.current = value
    setArmed(value)
  }
  return {
    armed,
    toggle: () => set(!ref.current),
    filter: (data: string) => {
      if (!ref.current) return data
      set(false)
      return withCtrl(data)
    },
  }
}

const KEY = 'grid h-9 min-w-10 shrink-0 place-items-center rounded-lg px-2.5 font-figure text-[13px] text-foreground outline-none transition-colors duration-100'

export function TerminalKeys({ send, ctrl }: { send: (seq: string) => void; ctrl: ReturnType<typeof useCtrlLatch> }) {
  const press = (seq: string) => (event: React.PointerEvent) => {
    event.preventDefault()
    send(seq)
  }
  return (
    <div role="toolbar" aria-label="Terminal keys" className="glass-bar no-scrollbar flex shrink-0 gap-1 overflow-x-auto border-t border-border px-2 py-1.5">
      {KEYS.slice(0, 2).map((key) => (
        <button key={key.label} type="button" tabIndex={-1} aria-label={key.name} onPointerDown={press(key.seq)} className={cn(KEY, 'bg-wash active:bg-wash-strong')}>{key.label}</button>
      ))}
      <button
        type="button"
        tabIndex={-1}
        aria-label="Control"
        aria-pressed={ctrl.armed}
        onPointerDown={(event) => {
          event.preventDefault()
          ctrl.toggle()
        }}
        className={cn(KEY, ctrl.armed ? 'bg-primary text-primary-foreground' : 'bg-wash active:bg-wash-strong')}
      >
        ctrl
      </button>
      {KEYS.slice(2).map((key) => (
        <button key={key.label} type="button" tabIndex={-1} aria-label={key.name} onPointerDown={press(key.seq)} className={cn(KEY, 'bg-wash active:bg-wash-strong')}>{key.label}</button>
      ))}
    </div>
  )
}
