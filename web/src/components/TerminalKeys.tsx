import { useRef, useState } from 'react'
import { cn } from '../lib/cn'
import { Tap } from '../lib/tap'

// The keys a touch keyboard lacks, under the terminal: esc, tab, a sticky
// ctrl, the arrows and a few symbols, with ^C, ^D and ^Z last, away from the
// keys a thumb reaches for most. Each sends the bytes a real terminal would.
// A key acts on a tap (lib/tap), never on the press, so a finger sliding
// across the row sends nothing; the press is prevented so focus never leaves
// the terminal and the soft keyboard stays up. The row wraps instead of
// scrolling: two rows on a phone, one where there is room.
type TermKey = { label: string; seq: string; name?: string }
const KEYS: TermKey[] = [
  { label: 'esc', seq: '\x1b', name: 'Escape' },
  { label: 'tab', seq: '\t', name: 'Tab' },
  { label: 'ctrl', seq: '', name: 'Control' },
  { label: '←', seq: '\x1b[D', name: 'Left' },
  { label: '↑', seq: '\x1b[A', name: 'Up' },
  { label: '↓', seq: '\x1b[B', name: 'Down' },
  { label: '→', seq: '\x1b[C', name: 'Right' },
  { label: '|', seq: '|' },
  { label: '~', seq: '~' },
  { label: '/', seq: '/' },
  { label: '-', seq: '-' },
  { label: '^L', seq: '\x0c', name: 'Control L' },
  { label: '^C', seq: '\x03', name: 'Control C' },
  { label: '^D', seq: '\x04', name: 'Control D' },
  { label: '^Z', seq: '\x1a', name: 'Control Z' },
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

const KEY = 'grid h-9 min-w-0 place-items-center rounded-lg font-figure text-[13px] text-foreground outline-none transition-colors duration-100'

export function TerminalKeys({ send, ctrl }: { send: (seq: string) => void; ctrl: ReturnType<typeof useCtrlLatch> }) {
  const tap = useRef(new Tap<string>())
  const lastPointer = useRef(-Infinity)
  const act = (key: TermKey) => (key.label === 'ctrl' ? ctrl.toggle() : send(key.seq))
  return (
    <div role="toolbar" aria-label="Terminal keys" className="glass-bar grid shrink-0 grid-cols-[repeat(auto-fill,minmax(2.5rem,1fr))] gap-1 border-t border-border px-2 py-1.5">
      {KEYS.map((key) => (
        <button
          key={key.label}
          type="button"
          tabIndex={-1}
          aria-label={key.name}
          aria-pressed={key.label === 'ctrl' ? ctrl.armed : undefined}
          onPointerDown={(event) => {
            event.preventDefault()
            lastPointer.current = performance.now()
            tap.current.down(key.label, event.pointerId, event.clientX, event.clientY)
          }}
          onPointerMove={(event) => tap.current.move(event.pointerId, event.clientX, event.clientY)}
          onPointerUp={(event) => {
            if (tap.current.up(key.label, event.pointerId, event.clientX, event.clientY)) act(key)
          }}
          onPointerCancel={() => tap.current.cancel()}
          // Activation without a pointer (assistive technology) is a click alone.
          onClick={() => {
            if (performance.now() - lastPointer.current > 1000) act(key)
          }}
          className={cn(KEY, key.label === 'ctrl' && ctrl.armed ? 'bg-primary text-primary-foreground' : 'bg-wash active:bg-wash-strong')}
        >
          {key.label}
        </button>
      ))}
    </div>
  )
}
