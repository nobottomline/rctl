import { useEffect, useRef, useState } from 'react'
import { Terminal } from '@xterm/xterm'
import { FitAddon } from '@xterm/addon-fit'
import '@xterm/xterm/css/xterm.css'
import { Eraser, Power } from 'lucide-react'
import { termWS } from '../lib/rctl'
import { cn } from '../lib/cn'
import { useTheme } from '../lib/theme/store'
import { TERMINAL_FONT, terminalTheme } from '../lib/terminalTheme'
import { IconButton } from './ui/icon-button'
import { Sheet } from './Sheet'
import { TerminalKeys, useCtrlLatch } from './TerminalKeys'

// Root terminal: xterm.js backed by rctld's PTY bridge over a WebSocket. Wire
// protocol (mirrors the vanilla page): client->device [1][utf8] = stdin,
// [2][cols hi][cols lo][rows hi][rows lo] = resize; device->client = raw output.
//
// It is a panel like the others (split, sheet or cover, components/Sheet);
// the layout follows the visual viewport, so the soft keyboard shrinks the
// terminal instead of covering the prompt. On touch, a row of the keys a soft
// keyboard lacks sits under it (TerminalKeys). Mounted only while open, so
// xterm is created lazily on demand.
type State = 'disconnected' | 'connecting' | 'connected' | 'error'

const STATE_DOT: Record<State, string> = {
  connected: 'bg-positive',
  connecting: 'bg-warning',
  error: 'bg-negative',
  disconnected: 'bg-muted-foreground/50',
}

export default function TerminalPanel({ onClose }: { onClose: () => void }) {
  const wrapRef = useRef<HTMLDivElement>(null)
  const viewRef = useRef<HTMLDivElement>(null)
  const termRef = useRef<Terminal | null>(null)
  const fitRef = useRef<FitAddon | null>(null)
  const wsRef = useRef<WebSocket | null>(null)
  const decRef = useRef(new TextDecoder())
  const [state, setState] = useState<State>('disconnected')
  const [touch] = useState(() => typeof matchMedia === 'function' && matchMedia('(pointer: coarse)').matches)
  const { active: appTheme } = useTheme()
  const palette = terminalTheme(appTheme)
  const ctrl = useCtrlLatch()
  const ctrlRef = useRef(ctrl)
  ctrlRef.current = ctrl

  const sendResize = (cols: number, rows: number) => {
    const ws = wsRef.current
    if (!ws || ws.readyState !== WebSocket.OPEN || !cols || !rows) return
    const pkt = new Uint8Array(5)
    pkt[0] = 2
    pkt[1] = (cols >> 8) & 255
    pkt[2] = cols & 255
    pkt[3] = (rows >> 8) & 255
    pkt[4] = rows & 255
    ws.send(pkt)
  }
  const fitNow = () => {
    const fit = fitRef.current
    const term = termRef.current
    if (!fit || !term) return
    try {
      fit.fit()
    } catch {
      /* ignore */
    }
    sendResize(term.cols, term.rows)
  }
  // Send stdin to the PTY and keep focus so the keyboard stays up on mobile.
  const sendInput = (data: string | Uint8Array) => {
    const ws = wsRef.current
    if (!ws || ws.readyState !== WebSocket.OPEN) return
    const raw = typeof data === 'string' ? new TextEncoder().encode(data) : data
    const pkt = new Uint8Array(raw.length + 1)
    pkt[0] = 1
    pkt.set(raw, 1)
    ws.send(pkt)
    termRef.current?.focus()
  }
  const connect = () => {
    const term = termRef.current
    if (!term) return
    if (wsRef.current && wsRef.current.readyState === WebSocket.OPEN) return
    const ws = new WebSocket(termWS(term.cols || 100, term.rows || 30))
    ws.binaryType = 'arraybuffer'
    wsRef.current = ws
    setState('connecting')
    ws.onopen = () => {
      setState('connected')
      term.focus()
      sendResize(term.cols, term.rows)
    }
    ws.onmessage = (e) => {
      if (e.data instanceof ArrayBuffer) term.write(decRef.current.decode(new Uint8Array(e.data), { stream: true }))
      else term.write(String(e.data))
    }
    ws.onclose = () => setState('disconnected')
    ws.onerror = () => setState('error')
  }
  const disconnect = () => {
    if (wsRef.current) {
      try {
        wsRef.current.close()
      } catch {
        /* ignore */
      }
    }
    wsRef.current = null
    setState('disconnected')
  }

  useEffect(() => {
    const term = new Terminal({
      cursorBlink: true,
      convertEol: true,
      fontFamily: TERMINAL_FONT,
      fontSize: 13,
      lineHeight: 1.15,
      scrollback: 5000,
      theme: palette,
    })
    const fit = new FitAddon()
    term.loadAddon(fit)
    term.open(viewRef.current!)
    term.onData((d) => sendInput(ctrlRef.current.filter(d)))
    term.onResize(({ cols, rows }) => sendResize(cols, rows))
    termRef.current = term
    fitRef.current = fit

    const t = window.setTimeout(() => {
      fitNow()
      connect()
    }, 40)
    const onResize = () => fitNow()
    addEventListener('resize', onResize)
    const ro = new ResizeObserver(() => fitNow())
    if (viewRef.current) ro.observe(viewRef.current)

    return () => {
      clearTimeout(t)
      removeEventListener('resize', onResize)
      ro.disconnect()
      disconnect()
      try {
        term.dispose()
      } catch {
        /* ignore */
      }
      termRef.current = null
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [])

  // Follow theme changes made while the terminal is open.
  useEffect(() => {
    if (termRef.current) termRef.current.options.theme = palette
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [appTheme])

  const toggleConn = () =>
    wsRef.current && wsRef.current.readyState === WebSocket.OPEN ? disconnect() : connect()

  return (
    <Sheet
      title={
        <span className="flex items-center gap-2">
          <span aria-hidden className={cn('size-2 shrink-0 rounded-full', STATE_DOT[state])} />
          Terminal
          <span role="status" className="font-figure text-[11.5px] font-normal tracking-normal text-muted-foreground">{state}</span>
        </span>
      }
      onClose={onClose}
      flush
      actions={
        <>
          <IconButton
            label={state === 'connected' ? 'Disconnect' : 'Connect'}
            aria-pressed={state === 'connected'}
            onClick={toggleConn}
            className={cn(state === 'connected' ? 'bg-primary text-primary-foreground hover:bg-primary/88' : 'text-muted-foreground hover:text-foreground')}
          >
            <Power />
          </IconButton>
          <IconButton label="Clear" className="text-muted-foreground hover:text-foreground" onClick={() => termRef.current?.clear()}>
            <Eraser />
          </IconButton>
        </>
      }
    >
      <div ref={wrapRef} className="flex min-h-0 flex-1 flex-col border-t border-border" style={{ background: palette.background }}>
        <div
          ref={viewRef}
          onPointerDown={() => termRef.current?.focus()}
          className="min-h-0 flex-1 overflow-hidden px-2 py-1.5"
        />
        {touch && <TerminalKeys send={sendInput} ctrl={ctrl} />}
      </div>
    </Sheet>
  )
}
