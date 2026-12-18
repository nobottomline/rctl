import { useEffect, useRef, useState } from 'react'
import {
  Boxes,
  CircleDot,
  FolderOpen,
  House,
  Images,
  Keyboard,
  Lock,
  Mic,
  MonitorSmartphone,
  Palette,
  PanelTopOpen,
  Pause,
  Play,
  SlidersHorizontal,
  Square,
  SquareTerminal,
  Volume2,
  Wand2,
} from 'lucide-react'
import { useControl } from './hooks/useControl'
import { useLink } from './hooks/useLink'
import { RELAY_MODE } from './lib/rctl'
import { Toaster } from './components/ui/sonner'
import { TooltipProvider } from './components/ui/tooltip'
import { MenuItem, MenuSeparator } from './components/ui/menu'
import { Segmented } from './components/ui/segmented'
import { StageLayout, useLayout } from './components/StageLayout'
import { LinkDetails, LinkDot, Rail, type RailAction } from './components/rail/Rail'
import { LinkNotice } from './components/rail/LinkNotice'
import { DisplayControls, Key, KeyboardControls, MicControls, QUALITY, SoundControls, type QualityId } from './components/DeviceControls'
import { ThemePicker } from './components/ThemePicker'
import TerminalPanel from './components/TerminalPanel'
import FilesPanel from './components/FilesPanel'
import ConsolePanel from './components/ConsolePanel'
import SystemPanel from './components/SystemPanel'
import MediaPanel from './components/MediaPanel'
import CompatibilityBanner from './components/CompatibilityBanner'

type Tool = 'files' | 'terminal' | 'console' | 'media' | 'system'

const TOOLS: { id: Tool; label: string; icon: RailAction['icon']; priority: number }[] = [
  { id: 'files', label: 'Files', icon: FolderOpen, priority: 60 },
  { id: 'media', label: 'Media', icon: Images, priority: 50 },
  { id: 'system', label: 'System', icon: Boxes, priority: 40 },
  { id: 'console', label: 'Console', icon: Wand2, priority: 55 },
  { id: 'terminal', label: 'Terminal', icon: SquareTerminal, priority: 58 },
]

export default function App() {
  const stageRef = useRef<HTMLDivElement>(null)
  const canvasRef = useRef<HTMLCanvasElement>(null)
  const moreRef = useRef<HTMLButtonElement>(null)
  const ctl = useControl(stageRef, canvasRef)
  const layout = useLayout()
  const { side } = layout
  const [guard, setGuard] = useState(false)
  const [tool, setTool] = useState<Tool | null>(null)
  const [collapsed, setCollapsed] = useState(false)
  const [quality, setQuality] = useState<QualityId>('smooth')
  const [themeOpen, setThemeOpen] = useState(false)
  const [detailsOpen, setDetailsOpen] = useState(false)
  const { stats, health } = useLink(ctl.sampleStats, ctl.status, RELAY_MODE, detailsOpen)
  // A captured mouse owns the whole screen: close the panel.
  useEffect(() => { if (ctl.pointer.mode === 'active') setTool(null) }, [ctl.pointer.mode])

  const record = ctl.record
  const actions: RailAction[] = []
  if (record.mode !== 'idle') {
    actions.push({
      id: 'macro',
      label: record.mode === 'playing' ? 'Playing macro' : record.mode === 'paused' ? 'Recording paused' : 'Recording macro',
      icon: record.mode === 'playing' ? Play : CircleDot,
      group: 'live',
      priority: 200,
      live: record.mode === 'recording' ? 'rec' : 'on',
      flyout: {
        title: record.mode === 'playing' ? 'Playing macro' : 'Macro recording',
        content: (
          <div className="grid grid-cols-2 gap-1.5">
            {record.mode === 'playing' ? (
              <Key icon={Square} label="Stop" onClick={record.stopPlay} />
            ) : (
              <>
                {record.mode === 'recording'
                  ? <Key icon={Pause} label="Pause" onClick={record.pause} />
                  : <Key icon={Play} label="Resume" onClick={record.resume} />}
                <Key icon={Square} label="Stop" onClick={record.stop} />
              </>
            )}
          </div>
        ),
      },
    })
  }
  const keyboardBusy = ctl.keyboard.mode === 'game' || ctl.pointer.mode === 'active'
  const listening = ctl.audio.listening
  const micLive = ctl.micRecord.recording ? 'rec' : ctl.talk.talking || ctl.listenMic.active ? 'on' : undefined
  actions.push(
    { id: 'home', label: 'Home', icon: House, group: 'device', priority: 100, onSelect: () => ctl.sysPress('home') },
    { id: 'lock', label: 'Lock', icon: Lock, group: 'device', priority: 99, onSelect: () => ctl.sysPress('lock') },
    { id: 'keyboard', label: 'Keyboard and mouse', icon: Keyboard, group: 'device', priority: 90, live: keyboardBusy ? 'on' : undefined, flyout: { title: 'Keyboard and mouse', content: <KeyboardControls ctl={ctl} /> } },
    { id: 'sound', label: 'Sound', icon: Volume2, group: 'device', priority: 89, live: listening ? 'on' : undefined, flyout: { title: 'Sound', content: <SoundControls ctl={ctl} /> } },
    { id: 'mic', label: 'Microphone', icon: Mic, group: 'device', priority: 80, live: micLive, flyout: { title: 'Microphone', content: <MicControls ctl={ctl} /> } },
    { id: 'display', label: 'Display', icon: MonitorSmartphone, group: 'device', priority: 79, live: ctl.orient.manual ? 'on' : undefined, flyout: { title: 'Display', content: <DisplayControls ctl={ctl} /> } },
    ...TOOLS.map((item): RailAction => ({
      ...item,
      group: 'tools',
      pressed: tool === item.id,
      onSelect: () => setTool((current) => (current === item.id ? null : item.id)),
    })),
  )

  const close = () => setTool(null)
  const pane =
    tool === 'terminal' ? <TerminalPanel onClose={close} /> :
    tool === 'files' ? <FilesPanel transfer={ctl.filesTransfer} onClose={close} /> :
    tool === 'media' ? <MediaPanel transfer={ctl.filesTransfer} onClose={close} /> :
    tool === 'console' ? <ConsolePanel onClose={close} onScreenshot={ctl.screenshot} record={record} transfer={ctl.filesTransfer} /> :
    tool === 'system' ? <SystemPanel onClose={close} /> :
    null

  const details = (
    <LinkDetails
      health={health}
      rows={[
        ['Route', health.route === 'LAN' ? 'Local network' : health.route === 'Relay' ? 'TURN relay' : 'Peer to peer'],
        ['Round trip', health.latency ?? '—'],
        ['Frame rate', stats ? `${stats.fps} fps` : '—'],
        ['Resolution', stats?.res ?? '—'],
        ['Decode', stats ? `${stats.decodeMs} ms/frame` : '—'],
        ['Jitter buffer', stats ? `${stats.jitterMs} ms` : '—'],
        ['Dropped', stats?.dropped ?? '—'],
        ['Freezes', stats ? `${stats.freezes} (${stats.freezeS} s)` : '—'],
        ['ICE', stats?.path ?? '—'],
      ]}
      footer={
        <div className="flex flex-col gap-1.5 border-t border-border pt-2.5">
          <div className="px-0.5 text-[11px] font-medium text-muted-foreground">Stream quality</div>
          <Segmented
            label="Stream quality"
            className="flex w-full [&>button]:flex-1"
            value={quality}
            onChange={(value: QualityId) => {
              const preset = QUALITY.find((item) => item.id === value)!
              setQuality(preset.id)
              ctl.setQuality(preset.scale, preset.fps, preset.bitrate)
            }}
            options={QUALITY.map((item) => ({ value: item.id, label: item.label }))}
          />
        </div>
      }
    />
  )

  const menu = (
    <>
      <div className="px-2.5 pt-1 pb-1 text-[11px] font-medium text-muted-foreground">Device</div>
      <MenuItem onClick={() => ctl.springboard(1)}><SlidersHorizontal />Control Center</MenuItem>
      <MenuItem onClick={() => ctl.springboard(2)}><PanelTopOpen />Notifications</MenuItem>
      <MenuSeparator />
      <MenuItem onClick={() => setThemeOpen(true)}><Palette />Appearance</MenuItem>
    </>
  )

  return (
    <TooltipProvider>
      <div className="fixed inset-0 select-none overflow-hidden bg-black text-white">
        <StageLayout
          layout={layout}
          stageRef={stageRef}
          stageProps={{ style: { touchAction: 'none' } }}
          stage={<canvas ref={canvasRef} className="origin-center" />}
          overStage={<LinkNotice health={health} />}
          pane={pane}
          paneOpen={!!pane}
          paneLabel="Panel"
          onPaneClose={close}
          collapsed={collapsed}
          onExpand={() => setCollapsed(false)}
          collapsedTab={<LinkDot health={health} />}
          guard={guard || themeOpen}
          rail={
            <Rail
              side={side}
              coarse={layout.coarse}
              label="Device controls"
              actions={actions}
              menu={menu}
              moreRef={moreRef}
              link={{ health, details, onOpenChange: setDetailsOpen }}
              onCollapse={() => setCollapsed(true)}
              onOverlayChange={setGuard}
            />
          }
        />
        <ThemePicker open={themeOpen} onOpenChange={setThemeOpen} anchor={moreRef} side={side === 'right' ? 'left' : 'top'} align="end" />
        <CompatibilityBanner />
        <Toaster />
      </div>
    </TooltipProvider>
  )
}
