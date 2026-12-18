import { useEffect, useRef, useState } from 'react'
import { Boxes, Camera, Clock3, CornerDownLeft, FolderOpen, House, Images, Keyboard, Lock, LogOut, Palette, PanelTopOpen, RotateCw, ShieldCheck, SlidersHorizontal, SquareTerminal, Volume1, Volume2, Wand2, Headphones } from 'lucide-react'
import { Sheet } from './components/Sheet'
import { ThemePicker } from './components/ThemePicker'
import { Toaster } from './components/ui/sonner'
import { TooltipProvider } from './components/ui/tooltip'
import { Button } from './components/ui/button'
import { MenuItem, MenuSeparator } from './components/ui/menu'
import { StageLayout, useLayout } from './components/StageLayout'
import { LinkDetails, LinkDot, Rail, type RailAction, type RailIdentity } from './components/rail/Rail'
import { LinkNotice } from './components/rail/LinkNotice'
import { Key } from './components/DeviceControls'
import { useLink } from './hooks/useLink'
import { guestEndState, guestRemaining, guestShortTime, guestTime, guestTools, type GuestTool } from './lib/guestNavigation'
import { ControlEngine, codeToUsage } from './lib/engine'
import { GUEST_ACCESS, guestHas, guestButtonHas, type GuestAccess } from './lib/rctl'
import { GUEST_PERMISSIONS } from './lib/guestPermissions.generated'
import './guest.css'
import GuestWorkspace from './components/GuestWorkspace'
import { GuestOperations } from './lib/guestOperations'
import { AudioPlayer } from './lib/audio'
import { MicTalk } from './lib/mic'
import { closeOverlays } from './lib/overlays'
import { GuestKeys } from './lib/guestKeys'

// Which tool a running activity (GuestWorkspace) belongs to, for its rail dot.
const ACTIVITY_TOOL: [RegExp, GuestTool][] = [[/^Camera/, 'camera'], [/^(Microphone|Listening|Talking)/, 'sound'], [/input$/, 'console'], [/^Terminal/, 'terminal']]
function activityTool(activities: string[], tool: GuestTool): 'on' | 'rec' | undefined {
  const mine = activities.filter((item) => ACTIVITY_TOOL.some(([pattern, owner]) => owner === tool && pattern.test(item)))
  return mine.some((item) => /recording/i.test(item)) ? 'rec' : mine.length ? 'on' : undefined
}

// This entry point does not mount owner panels or their privileged API effects.
export default function GuestControl() {
  const access = GUEST_ACCESS!
  const [operations] = useState(() => new GuestOperations())
  const [audio] = useState(() => new AudioPlayer())
  const [microphone] = useState(() => new AudioPlayer(2))
  const [talk] = useState(() => new MicTalk())
  const [toolsReady, setToolsReady] = useState(false)
  const stage = useRef<HTMLDivElement>(null)
  const canvas = useRef<HTMLCanvasElement>(null)
  const video = useRef<HTMLVideoElement>(null)
  const engine = useRef<ControlEngine | null>(null)
  const endSession = useRef<(() => void) | null>(null)
  const [status, setStatus] = useState('Connecting…')
  const [ended, setEnded] = useState(false)
  const [inputBlocked, setInputBlocked] = useState(false)
  const [now, setNow] = useState(Date.now())
  const [error, setError] = useState('')
  const [leaving, setLeaving] = useState(false)
  const [keyboard, setKeyboard] = useState(false)
  const tools = guestTools(access.permissions)
  const [view, setView] = useState<GuestTool | 'access' | null>(() => guestHas('screen.view') ? null : tools[0]?.id ?? 'access')
  const [activities, setActivities] = useState<string[]>([])
  const layout = useLayout()
  const { side } = layout
  const [collapsed, setCollapsed] = useState(false)
  const [themeOpen, setThemeOpen] = useState(false)
  const [detailsOpen, setDetailsOpen] = useState(false)
  const identityRef = useRef<HTMLButtonElement>(null)
  const panel = useRef<HTMLDivElement>(null)
  const activeTool = tools.find(tool => tool.id === view)
  const { stats, health } = useLink(() => engine.current?.sampleStats() ?? Promise.resolve(null), ended ? 'Session disconnected' : status, true, detailsOpen, !access.allow_direct)

  useEffect(() => {
    if (!view || ended) return
    setKeyboard(false)
  }, [view, ended])

  const show = (next: GuestTool | 'access') => setView(next)

  // On a narrow card the tool tabs scroll: the chosen one moves to the
  // middle, so it is whole and its neighbours show there is more.
  const tabStrip = useRef<HTMLElement>(null)
  useEffect(() => {
    const strip = tabStrip.current
    const tab = strip?.querySelector<HTMLElement>('[aria-current="page"]')
    if (!strip || !tab || strip.scrollWidth <= strip.clientWidth) return
    const offset = tab.getBoundingClientRect().left - strip.getBoundingClientRect().left
    const reduce = matchMedia('(prefers-reduced-motion: reduce)').matches
    strip.scrollTo({ left: strip.scrollLeft + offset - (strip.clientWidth - tab.offsetWidth) / 2, behavior: reduce ? 'auto' : 'smooth' })
  }, [view])

  // Keep expiry presentation current after transport teardown without polling
  // the network or retaining a per-second clock for a disconnected session.
  useEffect(() => {
    const refresh = () => setNow(Date.now())
    if (ended) {
      const deadline = window.setTimeout(refresh, Math.max(0, access.expires_at * 1000 - Date.now()) + 1)
      return () => clearTimeout(deadline)
    }
    const clock = window.setInterval(refresh, 1000)
    return () => clearInterval(clock)
  }, [ended, access.expires_at])

  useEffect(() => {
    const held = new Set<number>()
    const touches = new Map<number, { finger: number; x: number; y: number }>()
    const closedCheck = new AbortController()
    let stopped = false
    const control = new ControlEngine(stage.current!, canvas.current!, video.current!, {
      onGuestOperations: (channel) => operations.attach(channel),
      onAudioChannel: (channel) => audio.attach(channel),
      onRoomMicChannel: (channel) => microphone.attach(channel),
      onMicChannel: (channel) => talk.attach(channel),
      onStatus: (text) => setStatus(text || 'Connected'),
      onEnded: (reason) => end(reason),
      onInputBlocked: () => { setInputBlocked(true); setKeyboard(false) },
    })
    operations.onReady = setToolsReady
    engine.current = control
    const end = (reason?: string, kind?: 'Access ended' | 'Permissions changed') => {
      if (!reason && !kind) closedCheck.abort()
      if (stopped) return
      stopped = true
      abort.abort()
      clearTimeout(deadline)
      clearInterval(clock)
      operations.stop(); audio.dispose(); microphone.dispose(); talk.dispose()
      control.stop()
      setEnded(true)
      setKeyboard(false)
      // Nothing stays open over the ended screen (the rail and panels unmount with their own popups).
      setThemeOpen(false)
      setDetailsOpen(false)
      const endedAt = Date.now()
      setNow(endedAt)
      setStatus(endedAt >= access.expires_at * 1000 ? 'Access expired' : kind ?? 'Session disconnected')
      if (kind) setError('')
      else if (reason) setError(reason.includes('signaling connection') ? 'The relay connection was interrupted.' : reason)
      // Authority and resources are already retired. This bounded, read-only
      // check only explains the closure; it never renews or resumes a lease.
      if (reason && !kind && endedAt < access.expires_at * 1000) {
        const timeout = window.setTimeout(() => closedCheck.abort(), 4000)
        void fetch('/api/guest/session', { cache: 'no-store', signal: closedCheck.signal }).then(async response => {
          if (!response.ok && response.status !== 401 && response.status !== 403) return
          const current = response.ok ? await response.json() as GuestAccess : null
          if (closedCheck.signal.aborted) return
          const next = guestEndState(access, current)
          setStatus(next)
          if (next !== 'Session disconnected') setError('')
        }).catch(() => {}).finally(() => clearTimeout(timeout))
      }
    }
    const release = () => {
      for (const usage of held) control.key(usage, 0)
      held.clear()
      for (const contact of touches.values()) control.sendTouchAt(2, contact.x, contact.y, contact.finger)
      touches.clear()
    }
    const surface = stage.current!
    const down = (event: PointerEvent) => {
      if (!guestHas('input.touch') || stopped || touches.size >= 10 || touches.has(event.pointerId)) return
      const finger = Array.from({ length: 10 }, (_, i) => i).find((i) => ![...touches.values()].some((p) => p.finger === i))!
      const contact = { finger, x: event.clientX, y: event.clientY }
      touches.set(event.pointerId, contact)
      surface.setPointerCapture(event.pointerId)
      control.sendTouchAt(0, contact.x, contact.y, finger)
      event.preventDefault()
    }
    const move = (event: PointerEvent) => {
      const contact = touches.get(event.pointerId)
      if (!contact) return
      contact.x = event.clientX; contact.y = event.clientY
      control.sendTouchAt(1, contact.x, contact.y, contact.finger)
    }
    const up = (event: PointerEvent) => {
      const contact = touches.get(event.pointerId)
      if (!contact) return
      control.sendTouchAt(2, contact.x, contact.y, contact.finger)
      touches.delete(event.pointerId)
    }
    surface.addEventListener('pointerdown', down)
    surface.addEventListener('pointermove', move)
    surface.addEventListener('pointerup', up)
    surface.addEventListener('pointercancel', up)
    surface.addEventListener('lostpointercapture', up)
    window.addEventListener('blur', release)
    const visibility = () => { if (document.hidden) release() }
    document.addEventListener('visibilitychange', visibility)
    const deadline = window.setTimeout(end, Math.max(0, access.expires_at * 1000 - Date.now()))
    // Hard deadline and a current-revision check supplement signaling closure.
    const abort = new AbortController()
    let pending = false
    const clock = window.setInterval(async () => {
      if (stopped || pending) return
      pending = true
      const timeout = window.setTimeout(() => end('The relay access check timed out. Reconnect when the connection is available.'), 4000)
      try {
        const response = await fetch('/api/guest/session', { cache: 'no-store', signal: abort.signal })
        if (!response.ok) { end(undefined, response.status === 401 || response.status === 403 ? 'Access ended' : undefined); return }
        const current = await response.json() as GuestAccess
        if (current.session_id !== access.session_id || current.authorization_revision !== access.authorization_revision) end(undefined, current.session_id !== access.session_id ? 'Access ended' : 'Permissions changed')
      } catch { if (!abort.signal.aborted) end('The relay access check failed. Reconnect when the connection is available.') }
      finally { clearTimeout(timeout); pending = false }
    }, 5000)
    endSession.current = end
    // The stage is not the window: the rail and the panel resize it, so the
    // picture refits (and input remaps) on the stage's own size changes.
    const refit = () => control.applyOrient()
    const stageSize = new ResizeObserver(refit)
    stageSize.observe(surface)
    window.addEventListener('resize', refit)
    control.start()
    return () => {
      stageSize.disconnect()
      window.removeEventListener('resize', refit)
      stopped = true
      closedCheck.abort()
      abort.abort()
      clearTimeout(deadline); clearInterval(clock)
      release(); operations.stop(); audio.mute(); microphone.mute(); talk.stop(); control.stop()
      surface.removeEventListener('pointerdown', down)
      surface.removeEventListener('pointermove', move)
      surface.removeEventListener('pointerup', up)
      surface.removeEventListener('pointercancel', up)
      surface.removeEventListener('lostpointercapture', up)
      window.removeEventListener('blur', release)
      document.removeEventListener('visibilitychange', visibility)
      if (engine.current === control) engine.current = null
      window.setTimeout(() => { if (!engine.current) { audio.dispose(); microphone.dispose(); talk.dispose() } }, 0)
      if (endSession.current === end) endSession.current = null
    }
  }, [access, operations, audio, microphone, talk])

  useEffect(() => {
    if (!keyboard || ended || !guestHas('input.keyboard')) return
    const keys = new GuestKeys((usage, down) => engine.current?.key(usage, down), codeToUsage, () => setKeyboard(false))
    const down = (event: KeyboardEvent) => keys.keydown(event)
    const up = (event: KeyboardEvent) => keys.keyup(event)
    const focusin = (event: FocusEvent) => keys.focusin(event)
    const release = () => keys.release()
    const visibility = () => { if (document.hidden) release() }
    document.addEventListener('visibilitychange', visibility)
    window.addEventListener('keydown', down); window.addEventListener('keyup', up); window.addEventListener('blur', release); window.addEventListener('focusin', focusin)
    return () => { release(); document.removeEventListener('visibilitychange', visibility); window.removeEventListener('keydown', down); window.removeEventListener('keyup', up); window.removeEventListener('blur', release); window.removeEventListener('focusin', focusin) }
  }, [keyboard, ended])

  async function leave() {
    endSession.current?.(); setLeaving(true); setError('')
    const abort = new AbortController()
    const timeout = window.setTimeout(() => abort.abort(), 6000)
    try {
      const response = await fetch('/api/guest/session/end', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: '{}', signal: abort.signal })
      if (!response.ok && response.status !== 401) throw new Error('Could not confirm sign out. Please retry.')
      setStatus('Access ended')
    } catch { setError('The connection is closed here, but sign out could not be confirmed. Retry to end access in other tabs.') }
    finally { clearTimeout(timeout); setLeaving(false) }
  }
  const seconds = Math.max(0, Math.ceil((access.expires_at * 1000 - now) / 1000))
  const toolIcons = { console: Wand2, sound: Headphones, camera: Camera, media: Images, files: FolderOpen, system: Boxes, terminal: SquareTerminal }
  const screen = guestHas('screen.view')
  const input = access.permissions.some((permission) => permission.startsWith('input.'))
  const mode = !screen ? 'Tools only' : input ? 'Can control' : 'View only'
  // Without a screen the tools are the page: a card of tabs, never closed.
  const toolsOnly = !screen
  const closePanel = () => setView(toolsOnly && tools.length ? tools[0].id : null)
  const panelTitle = <h2 id="guest-panel-title" data-panel-title tabIndex={-1}>{view === 'access' ? 'Your access' : activeTool?.label}</h2>
  const canPress = !inputBlocked && !ended
  // The same rail as the owner's, holding only what this grant allows: the
  // relay refuses the rest anyway, so the UI does not offer it.
  const actions: RailAction[] = []
  if (canPress && guestButtonHas('home')) actions.push({ id: 'home', label: 'Home', icon: House, group: 'device', priority: 100, onSelect: () => engine.current?.sysPress('home') })
  if (canPress && guestButtonHas('lock')) actions.push({ id: 'lock', label: 'Lock', icon: Lock, group: 'device', priority: 99, onSelect: () => engine.current?.sysPress('lock') })
  if (canPress && guestHas('input.keyboard')) actions.push({ id: 'keyboard', label: keyboard ? 'Release keyboard (Esc)' : 'Use keyboard', icon: Keyboard, group: 'device', priority: 90, pressed: keyboard, onSelect: () => { setKeyboard(!keyboard); if (!keyboard) stage.current?.focus() } })
  if (canPress && guestButtonHas('volup')) actions.push({ id: 'volume', label: 'Volume', icon: Volume2, group: 'device', priority: 89, flyout: { title: 'Volume', content: <div className="grid grid-cols-2 gap-1.5"><Key icon={Volume1} label="Vol −" onClick={() => engine.current?.sysPress('voldn')} /><Key icon={Volume2} label="Vol +" onClick={() => engine.current?.sysPress('volup')} /></div> } })
  if (screen) actions.push({ id: 'rotate', label: 'Rotate view', icon: RotateCw, group: 'device', priority: 79, onSelect: () => engine.current?.rotate() })
  if (!toolsOnly) tools.forEach((tool, index) => actions.push({ id: tool.id, label: tool.label, icon: toolIcons[tool.id], group: 'tools', priority: 60 - index, pressed: view === tool.id, live: activityTool(activities, tool.id), onSelect: () => setView(view === tool.id ? null : tool.id) }))
  // View-only and tools-only grants hold a few things: a short rail, not a long empty one.
  const compact = toolsOnly || actions.length <= 1

  const systemUI = canPress && guestHas('input.button.system_ui')
  const sendEscape = canPress && guestHas('input.keyboard')
  const menu = systemUI || sendEscape ? <>
    {systemUI && <>
      <MenuItem onClick={() => engine.current?.springboard(1)}><SlidersHorizontal />Control Center</MenuItem>
      <MenuItem onClick={() => engine.current?.springboard(2)}><PanelTopOpen />Notifications</MenuItem>
    </>}
    {systemUI && sendEscape && <MenuSeparator />}
    {sendEscape && <MenuItem onClick={() => engine.current?.key(0x29, 2)}><CornerDownLeft />Send Escape</MenuItem>}
  </> : undefined
  const details = <LinkDetails health={health} rows={[
    ['Route', health.routeDetail],
    ['Round trip', health.latency ?? '—'],
    ...(screen ? [
      ['Frame rate', stats?.video ? `${stats.fps} fps` : '—'],
      ['Resolution', stats?.video ? stats.res : '—'],
      ['Freezes', stats?.video ? `${stats.freezes} (${stats.freezeS} s)` : '—'],
    ] satisfies [string, string][] : []),
  ]} />

  // Who shared this, for how long, and what this guest may do: at the head of
  // the rail, never on the device's picture.
  const identity: RailIdentity = {
    label: `Guest access: ${access.label}, ${guestRemaining(seconds)}, ${mode}${activities.length ? `. ${activities.join(', ')}` : ''}. Details`,
    live: activities.length > 0 || keyboard,
    face: <span className="flex flex-col items-center gap-[3px] leading-none"><ShieldCheck aria-hidden className="size-[17px] text-brand" strokeWidth={1.9} /><span className="font-figure text-[11px] text-foreground/80">{guestShortTime(seconds)}</span></span>,
    content: <div className="flex flex-col gap-3">
      <div className="flex min-w-0 items-start gap-2.5 px-0.5">
        <span className="mt-0.5 grid size-8 shrink-0 place-items-center rounded-full bg-brand/12 text-brand"><ShieldCheck className="size-4" /></span>
        <div className="min-w-0">
          <div className="text-[14px] leading-snug font-semibold tracking-[-0.01em] [overflow-wrap:anywhere]">{access.label}</div>
          <div className="mt-0.5 text-[12px] text-muted-foreground">Guest · <span className="tabular-nums">{guestRemaining(seconds)}</span> · {mode}</div>
        </div>
      </div>
      {(keyboard || activities.length > 0) && <ul className="flex flex-col gap-1 px-0.5 text-[12px]">
        {keyboard && <li className="flex items-center gap-2"><span aria-hidden className="size-1.5 shrink-0 rounded-full bg-brand" />Keyboard goes to the device · Esc releases it</li>}
        {activities.map((item) => <li key={item} className="flex items-center gap-2"><span aria-hidden className="size-1.5 shrink-0 rounded-full bg-brand" />{item}</li>)}
      </ul>}
      <div className="flex items-center gap-1.5 border-t border-border pt-3">
        <Button variant="secondary" size="sm" className="flex-1" onClick={() => { closeOverlays(); show('access') }}><ShieldCheck />Permissions</Button>
        <Button variant="secondary" size="icon-sm" aria-label="Appearance" onClick={() => { closeOverlays(); setThemeOpen(true) }}><Palette className="size-3.5" /></Button>
        <Button variant="destructive" size="sm" className="flex-1" disabled={leaving} onClick={() => void leave()}><LogOut />{leaving ? 'Ending…' : 'End access'}</Button>
      </div>
    </div>,
  }

  const toolTabs = toolsOnly && tools.length > 1 && <nav ref={tabStrip} className="guest-tool-nav" aria-label="Permitted tools">{tools.map(tool => { const Icon = toolIcons[tool.id]; return <button key={tool.id} type="button" aria-current={view === tool.id ? 'page' : undefined} onClick={() => show(tool.id)}><Icon size={15} aria-hidden />{tool.label}</button> })}</nav>

  return <TooltipProvider><main className={`guest-control${screen ? '' : ' guest-tools-only'}`}>
    <StageLayout
      layout={layout}
      className={screen ? undefined : 'bg-background'}
      stageRef={stage}
      stageProps={{ className: 'guest-stage', tabIndex: guestHas('input.keyboard') ? 0 : undefined, style: { touchAction: guestHas('input.touch') ? 'none' : 'auto' } }}
      stage={<><canvas ref={canvas} /><video ref={video} /></>}
      stageVisible={screen}
      overStage={!ended && screen && <LinkNotice health={health} />}
      pane={!ended && <div ref={panel} className="flex h-full w-full">
        <Sheet active={Boolean(view)} title={panelTitle} onClose={closePanel} closable={!toolsOnly || view === 'access'} toolbar={view !== 'access' && toolTabs}>
          {view === 'access' && <section className="guest-access-panel"><div className="guest-access-heading"><ShieldCheck size={24} /><div><h3>{access.label}</h3><p>Temporary device access</p></div></div><p>The owner can change permissions or end this session at any time.</p><div className="guest-access-time"><Clock3 size={16} />{guestTime(seconds)} remaining</div>{[...new Set(GUEST_PERMISSIONS.filter(p => access.permissions.includes(p.id)).map(p => p.group))].map(group => <section key={group}><h4>{group}</h4><ul>{GUEST_PERMISSIONS.filter(p => p.group === group && access.permissions.includes(p.id)).map(p => <li key={p.id}>{p.label}</li>)}</ul></section>)}<button className="guest-end-button" disabled={leaving} onClick={() => void leave()}><LogOut size={16} />{leaving ? 'Ending access…' : 'End my access'}</button></section>}
          {tools.length > 0 && <div hidden={view === 'access'}><GuestWorkspace visible={Boolean(activeTool)} section={activeTool?.id ?? tools[0].id} engine={engine} operations={operations} ready={toolsReady} audio={audio} microphone={microphone} talk={talk} onActivity={setActivities} /></div>}
        </Sheet>
      </div>}
      paneOpen={!ended && Boolean(view)}
      paneLabel="Guest panel"
      onPaneClose={closePanel}
      railCompact={compact}
      collapsed={collapsed && !compact}
      onExpand={() => setCollapsed(false)}
      collapsedTab={<LinkDot health={health} />}
      rail={!ended && <Rail side={side} coarse={layout.coarse} label="Guest controls" actions={actions} menu={menu} identity={identity} identityRef={identityRef} compact={compact} link={{ health, details, onOpenChange: setDetailsOpen }} onCollapse={compact ? undefined : () => setCollapsed(true)} />}
    />
    <ThemePicker open={themeOpen && !ended} onOpenChange={setThemeOpen} anchor={identityRef} side={side === 'right' ? 'left' : 'top'} align="start" />
    <Toaster />
    {ended && <section className="guest-ended" aria-labelledby="guest-ended-title"><ShieldCheck size={28} /><p className="guest-eyebrow">Temporary access</p><h1 id="guest-ended-title">{seconds === 0 ? 'Access expired' : status === 'Access ended' ? 'Access ended' : status === 'Permissions changed' ? 'Permissions changed' : 'Connection closed'}</h1><p>{seconds === 0 || status === 'Access ended' ? 'Ask the owner for a new invitation to connect again.' : status === 'Permissions changed' ? 'The owner changed your permissions. Reconnect to continue with the updated access.' : 'Your screen and device tools have been disconnected. You can reconnect if the owner still allows access.'}</p>{error && seconds > 0 && <p className="guest-error" role="alert">{error}</p>}<div className="guest-ended-actions">{seconds > 0 && status !== 'Access ended' && <button className="guest-primary" onClick={() => window.location.reload()}>Reconnect</button>}{seconds > 0 && status !== 'Access ended' && <button disabled={leaving} onClick={() => void leave()}>{leaving ? 'Ending access…' : 'End my access'}</button>}</div></section>}
  </main></TooltipProvider>
}
