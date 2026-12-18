import { useRef, useState, type ComponentType, type ReactNode } from 'react'
import {
  Activity,
  Boxes,
  ChevronDown,
  Download,
  Ear,
  FolderOpen,
  Headphones,
  House,
  Images,
  Keyboard,
  Gamepad2,
  MousePointer2,
  Lock,
  Mic,
  MicOff,
  Palette,
  RotateCw,
  SlidersHorizontal,
  Smartphone,
  SquareTerminal,
  Sun,
  Trash2,
  Volume1,
  Volume2,
  VolumeX,
  Wand2,
  type LucideProps,
} from 'lucide-react'
import type { useControl } from '../hooks/useControl'
import { cn } from '../lib/cn'
import { IconButton } from './ui/icon-button'
import { Segmented } from './ui/segmented'
import { ThemePicker } from './ThemePicker'

// The control center: a compact quick-action popover (small, anchored above the
// FAB, never dims the video). Appearance + Stats are view settings, not device
// actions, so they sit as quiet icons in the header rather than a section. Concrete groups
// (Device / Sound / Display + brightness / Quality) keep it scannable; the rich,
// occasional tooling is offloaded behind Tools. Dismissed by the FAB or a video tap.
type Ctl = ReturnType<typeof useControl>

// Encode presets (scale = resolution × of Retina, fps, bitrate). Capped at half
// res -- the iPad can't sustain full Retina over WebRTC. The axis is really "how
// much link you have": Smooth trades bitrate for 60fps motion, Balanced is the
// safe middle, Saver survives weak/cellular paths.
const QUALITY = [
  { id: 'smooth', label: 'Smooth', scale: 0.5, fps: 60, bitrate: 5_000_000 },
  { id: 'balanced', label: 'Balanced', scale: 0.5, fps: 30, bitrate: 2_500_000 },
  { id: 'saver', label: 'Saver', scale: 0.4, fps: 24, bitrate: 1_200_000 },
]

export default function ControlCenter({
  ctl,
  onTerminal,
  onFiles,
  onMedia,
  onConsole,
  onSystem,
}: {
  ctl: Ctl
  onTerminal: () => void
  onFiles: () => void
  onMedia: () => void
  onConsole: () => void
  onSystem: () => void
}) {
  const panel = useRef<HTMLDivElement>(null)
  return (
    <div ref={panel} className="glass animate-pop fixed right-3 bottom-[calc(4rem+env(safe-area-inset-bottom))] z-30 max-h-[calc(100dvh-5.5rem-env(safe-area-inset-bottom))] w-64 origin-bottom-right space-y-3 overflow-y-auto overscroll-contain rounded-2xl p-2.5 text-popover-foreground">
      <div className="flex items-center gap-1 pl-1.5">
        <span className="text-[13px] font-semibold">Control</span>
        <div className="ml-auto flex gap-0.5">
          <ThemePicker anchor={panel} trigger={<IconButton label="Appearance" size="icon-sm" className="text-muted-foreground hover:text-foreground"><Palette /></IconButton>} />
          <IconButton
            label="Stats"
            size="icon-sm"
            aria-pressed={ctl.statsOn}
            onClick={ctl.toggleStats}
            className={cn('text-muted-foreground hover:text-foreground', ctl.statsOn && 'bg-primary text-primary-foreground hover:bg-primary/88 hover:text-primary-foreground')}
          >
            <Activity />
          </IconButton>
        </div>
      </div>

      <Group title="Device">
        <Key icon={House} label="Home" onClick={() => ctl.sysPress('home')} />
        <Key icon={Lock} label="Lock" onClick={() => ctl.sysPress('lock')} />
        <Key icon={SlidersHorizontal} label="Control" onClick={() => ctl.springboard(1)} />
        <Key icon={ChevronDown} label="Shade" onClick={() => ctl.springboard(2)} />
      </Group>

      <Group title="Sound">
        <Key icon={Volume1} label="Vol −" onClick={() => ctl.sysPress('voldn')} />
        <Key icon={Volume2} label="Vol +" onClick={() => ctl.sysPress('volup')} />
        <Key
          icon={Headphones}
          label={ctl.audio.busy ? '…' : 'Listen'}
          active={ctl.audio.listening}
          onClick={ctl.audio.toggleListen}
        />
        <Key
          icon={ctl.audio.deviceSpeaker ? Volume2 : VolumeX}
          label="Device"
          active={ctl.audio.deviceSpeaker}
          onClick={ctl.audio.toggleSpeaker}
        />
      </Group>

      <MicGroup ctl={ctl} />

      <div>
        <Label>Keyboard</Label>
        <div className="grid grid-cols-2 gap-1.5">
          <Key icon={Keyboard} label="Text" active={ctl.keyboard.mode === 'text'} onClick={() => ctl.keyboard.setGame(false)} />
          <Key icon={Gamepad2} label={ctl.keyboard.mode === 'connecting' ? 'Connecting…' : 'Game'} active={ctl.keyboard.mode === 'game'} disabled={!ctl.keyboard.canStartGame} onClick={() => ctl.keyboard.setGame(true)} />
        </div>
        {ctl.keyboard.mode === 'error' && <p role="alert" className="mt-1.5 px-1 text-[12px] text-destructive">{ctl.keyboard.error === 'keyboard_busy' ? 'Keyboard is in use by another controller.' : 'Game keyboard unavailable. Select Game to retry.'}</p>}
        <div title={ctl.pointer.unavailableReason || 'Capture mouse; press Escape to release'}>
        <button
          type="button"
          onClick={ctl.pointer.capture}
          disabled={!ctl.pointer.canCapture || ctl.pointer.mode === 'connecting' || ctl.pointer.mode === 'active'}
          aria-description={ctl.pointer.unavailableReason}
          className={cn(TILE, 'mt-1.5 w-full disabled:cursor-default', ctl.pointer.mode === 'active' && TILE_ON)}
        >
          <MousePointer2 className="size-3.5 shrink-0" />
          {ctl.pointer.mode === 'active' ? 'Mouse captured' : ctl.pointer.mode === 'connecting' ? 'Connecting mouse' : 'Capture mouse'}
        </button>
        </div>
        {ctl.keyboard.mode === 'game' && ctl.pointer.unavailableReason && <p role="status" className="mt-1.5 px-1 text-[12px] text-muted-foreground">{ctl.pointer.unavailableReason}</p>}
        {ctl.pointer.mode === 'error' && <p role="alert" className="mt-1.5 px-1 text-[12px] text-destructive">{ctl.pointer.error === 'pointer_busy' ? 'Mouse is in use by another controller.' : ctl.pointer.error}</p>}
      </div>

      <div>
        <Label>Display</Label>
        <div className="grid grid-cols-2 gap-1.5">
          <Key icon={Smartphone} label="Auto" active={!ctl.orient.manual} onClick={ctl.setAuto} />
          <Key icon={RotateCw} label="Rotate" onClick={ctl.rotate} />
        </div>
        <div className="mt-2.5 flex items-center gap-2.5 px-1">
          <Sun className="size-3.5 shrink-0 text-muted-foreground" />
          <Brightness value={ctl.brightness} onChange={ctl.setBrightness} />
        </div>
      </div>

      <Quality ctl={ctl} />

      <div className="grid grid-cols-5 gap-1 border-t border-border pt-2.5">
        <Launch icon={Wand2} label="Console" onClick={onConsole} />
        <Launch icon={Boxes} label="System" onClick={onSystem} />
        <Launch icon={Images} label="Media" onClick={onMedia} />
        <Launch icon={FolderOpen} label="Files" onClick={onFiles} />
        <Launch icon={SquareTerminal} label="Terminal" onClick={onTerminal} />
      </div>
    </div>
  )
}

function fmtDur(s: number) {
  return `${Math.floor(s / 60)}:${String(s % 60).padStart(2, '0')}`
}
function fmtSize(b: number) {
  return b < 1048576 ? `${Math.max(1, Math.round(b / 1024))} KB` : `${(b / 1048576).toFixed(1)} MB`
}

// The iPad's own microphone: Listen (hear the room live), Record (the daemon keeps
// recording to a file even after you leave — come back and Save it), and Talk. Talk
// can target the device speaker, an app's microphone input, or both. The record
// control shows a live timer; Save pulls the .m4a over the P2P files channel.
function MicGroup({ ctl }: { ctl: ReturnType<typeof useControl> }) {
  const r = ctl.micRecord
  return (
    <div>
      <Label>Microphone</Label>
      {ctl.talk.supported && (
        <Segmented
          label="Talk output"
          className="mb-1.5 flex w-full [&>button]:flex-1 [&>button]:px-1.5 [&>button]:text-[12px]"
          value={ctl.talk.mode}
          onChange={ctl.talk.setMode}
          options={[{ value: 'speaker', label: 'Speaker' }, { value: 'mic', label: 'App mic' }, { value: 'both', label: 'Both' }]}
        />
      )}
      <div className="grid grid-cols-2 gap-1.5">
        <Key
          icon={Ear}
          label={ctl.listenMic.active ? 'Listening' : 'Listen'}
          active={ctl.listenMic.active}
          onClick={ctl.listenMic.toggle}
        />
        {r.recording ? (
          <button
            onClick={r.stop}
            disabled={r.busy}
            aria-label={`Stop recording, ${fmtDur(r.seconds)}`}
            className={cn(TILE, 'bg-negative text-white hover:bg-negative/90 tabular')}
          >
            <span className="size-2 animate-pulse rounded-full bg-white" />
            {fmtDur(r.seconds)}
          </button>
        ) : (
          <button
            onClick={r.start}
            disabled={r.busy}
            className={TILE}
          >
            <span className="size-2 rounded-full bg-negative" />
            Record
          </button>
        )}
        {ctl.talk.supported && (
          <Key
            icon={ctl.talk.talking ? Mic : MicOff}
            label={ctl.talk.pending ? 'Cancel Talk' : ctl.talk.talking ? 'Talking' : 'Talk'}
            active={ctl.talk.talking}
            onClick={() => (ctl.talk.talking || ctl.talk.pending ? ctl.talk.stop() : ctl.talk.start())}
          />
        )}
      </div>
      {r.error && <p role="alert" className="mt-1.5 px-1 text-[12px] text-destructive">{r.error}</p>}
      {ctl.talk.error && <p role="alert" className="mt-1.5 px-1 text-[12px] text-destructive">{ctl.talk.error}</p>}
      {!r.recording && r.bytes > 0 && (
        <div className="mt-1.5 flex items-center gap-1.5">
          <button
            onClick={r.save}
            disabled={r.saving}
            className={cn(TILE, 'flex-1 tabular')}
          >
            <Download className={cn('size-3.5 shrink-0', r.saving && 'animate-pulse')} />
            {r.saving ? 'Saving…' : `Save ${fmtDur(r.seconds)} · ${fmtSize(r.bytes)}`}
          </button>
          <button
            onClick={r.discard}
            aria-label="Discard recording"
            className={cn(TILE, 'w-9 shrink-0 px-0 text-muted-foreground hover:text-destructive')}
          >
            <Trash2 className="size-3.5" />
          </button>
        </div>
      )}
    </div>
  )
}

function Group({ title, children }: { title: string; children: ReactNode }) {
  return (
    <div>
      <Label>{title}</Label>
      <div className="grid grid-cols-2 gap-1.5">{children}</div>
    </div>
  )
}

function Label({ children }: { children: ReactNode }) {
  return <div className="px-1 pb-1.5 text-[11px] font-medium text-muted-foreground">{children}</div>
}

// Custom range: the native accent only colours the thumb, leaving a grey track.
// The `range` utility paints the filled portion in the brand colour.
function Brightness({ value, onChange }: { value: number; onChange: (v: number) => void }) {
  const pct = Math.round(value * 100)
  return (
    <input
      type="range"
      min={0}
      max={100}
      value={pct}
      onChange={(e) => onChange(Number(e.target.value) / 100)}
      aria-label="Brightness"
      style={{ '--fill': `${pct}%` } as React.CSSProperties}
      className="range flex-1"
    />
  )
}

// The tools sit in a launcher row: icon + label tiles, distinct from the toggle
// keys. Interaction changes colours only, preserving geometry and text rendering.
function Launch({ icon: Icon, label, onClick }: { icon: ComponentType<LucideProps>; label: string; onClick: () => void }) {
  return (
    <button
      onClick={onClick}
      className="flex min-w-0 flex-col items-center gap-1 rounded-xl py-2 text-foreground outline-none transition-colors hover:bg-wash focus-visible:ring-3 focus-visible:ring-ring/40 active:bg-wash-strong"
    >
      <span className="grid size-9 place-items-center rounded-full bg-wash">
        <Icon className="size-[18px]" />
      </span>
      <span className="max-w-full truncate text-[10.5px] font-medium text-muted-foreground">{label}</span>
    </button>
  )
}

// Toggle keys: a quiet wash at rest; on, they take the primary fill (the
// inverted text color), so state reads at a glance in every theme.
const TILE =
  'flex h-9 min-w-0 items-center justify-center gap-1.5 rounded-xl px-2 text-[12.5px] font-medium text-foreground bg-wash outline-none transition-[background-color,color,scale] duration-150 hover:bg-wash-strong focus-visible:ring-3 focus-visible:ring-ring/40 active:scale-[0.97] disabled:pointer-events-none disabled:opacity-50 [&_svg]:size-3.5 [&_svg]:shrink-0'
const TILE_ON = 'bg-primary text-primary-foreground hover:bg-primary/88'

function Key({
  icon: Icon,
  label,
  active,
  disabled,
  onClick,
}: {
  icon: ComponentType<LucideProps>
  label: string
  active?: boolean
  disabled?: boolean
  onClick: () => void
}) {
  return (
    <button
      onClick={onClick}
      aria-pressed={active}
      disabled={disabled}
      title={disabled ? 'Unavailable during macro recording or playback' : undefined}
      className={cn(TILE, active && TILE_ON)}
    >
      <Icon />
      <span className="truncate">{label}</span>
    </button>
  )
}

function Quality({ ctl }: { ctl: Ctl }) {
  const [sel, setSel] = useState('smooth')
  return (
    <div>
      <Label>Quality</Label>
      <Segmented
        label="Stream quality"
        className="flex w-full [&>button]:flex-1 [&>button]:px-1.5 [&>button]:text-[12px]"
        value={sel}
        onChange={(id) => {
          const q = QUALITY.find((item) => item.id === id)!
          setSel(q.id)
          ctl.setQuality(q.scale, q.fps, q.bitrate)
        }}
        options={QUALITY.map((q) => ({ value: q.id, label: q.label }))}
      />
    </div>
  )
}
