import { useEffect, useRef, useState, type ReactNode } from 'react'
import { Pause, Play, Settings2, Square } from 'lucide-react'
import { useControl } from './hooks/useControl'
import { cn } from './lib/cn'
import { Toaster } from './components/ui/sonner'
import { TooltipProvider } from './components/ui/tooltip'
import ControlCenter from './components/ControlCenter'
import TerminalPanel from './components/TerminalPanel'
import FilesPanel from './components/FilesPanel'
import ConsolePanel from './components/ConsolePanel'
import SystemPanel from './components/SystemPanel'
import MediaPanel from './components/MediaPanel'
import CompatibilityBanner from './components/CompatibilityBanner'

type View = null | 'cc' | 'terminal' | 'files' | 'media' | 'console' | 'system'

export default function App() {
  const stageRef = useRef<HTMLDivElement>(null)
  const canvasRef = useRef<HTMLCanvasElement>(null)
  const ctl = useControl(stageRef, canvasRef)
  const [view, setView] = useState<View>(null)
  useEffect(() => { if (ctl.pointer.mode === 'active') setView(null) }, [ctl.pointer.mode])

  return (
    <TooltipProvider>
    <div className="fixed inset-0 select-none overflow-hidden bg-black text-white">
      <div
        ref={stageRef}
        tabIndex={-1}
        aria-label="Device screen"
        className="fixed inset-0 grid place-items-center outline-none"
        style={{ touchAction: 'none' }}
        onPointerDown={() => view === 'cc' && setView(null)}
      >
        <canvas ref={canvasRef} className="origin-center" />
      </div>

      {/* HUD / diagnostics: sits on the video, so it wears the stage material
          (dark in every theme) and never blurs what it covers. */}
      <button
        onClick={ctl.toggleStats}
        className={cn(
          'fixed top-[max(0.5rem,env(safe-area-inset-top))] left-[max(0.5rem,env(safe-area-inset-left))] z-20 rounded-full px-2 py-0.5 font-figure text-[11px] transition-colors',
          ctl.statsOn ? 'stage-pin text-white/85' : 'text-white/50 hover:text-white/75',
        )}
      >
        {ctl.statsOn && ctl.stats ? `${ctl.stats.fps}fps · ${ctl.stats.res}` : ctl.status}
      </button>
      {ctl.statsOn && ctl.stats && <StatsOverlay s={ctl.stats} />}
      <CompatibilityBanner />

      <RecordHud record={ctl.record} />

      {(view === null || view === 'cc') && ctl.pointer.mode !== 'active' && (
        <button
          onClick={() => setView(view === 'cc' ? null : 'cc')}
          aria-label="controls"
          aria-expanded={view === 'cc'}
          className={cn(
            'fixed right-3 bottom-[calc(0.75rem+env(safe-area-inset-bottom))] z-40 grid size-11 place-items-center rounded-full outline-none transition-[background-color,color,scale] duration-150 focus-visible:ring-3 focus-visible:ring-white/50 active:scale-95',
            view === 'cc' ? 'bg-white text-black shadow-[0_8px_24px_-8px_rgb(0_0_0/0.6)]' : 'stage-pin hover:bg-[rgb(40_40_44/0.9)]',
          )}
        >
          <Settings2 className="size-5" />
        </button>
      )}

      {view === 'cc' && (
        <ControlCenter
          ctl={ctl}
          onTerminal={() => setView('terminal')}
          onFiles={() => setView('files')}
          onMedia={() => setView('media')}
          onConsole={() => setView('console')}
          onSystem={() => setView('system')}
        />
      )}
      {view === 'terminal' && <TerminalPanel onClose={() => setView(null)} />}
      {view === 'files' && <FilesPanel transfer={ctl.filesTransfer} onClose={() => setView(null)} />}
      {view === 'media' && <MediaPanel transfer={ctl.filesTransfer} onClose={() => setView(null)} />}
      {view === 'console' && (
        <ConsolePanel
          onClose={() => setView(null)}
          onScreenshot={ctl.screenshot}
          record={ctl.record}
          transfer={ctl.filesTransfer}
        />
      )}
      {view === 'system' && <SystemPanel onClose={() => setView(null)} />}
      <Toaster />
    </div>
    </TooltipProvider>
  )
}

function StatsOverlay({ s }: { s: ReturnType<typeof useControl>['stats'] }) {
  if (!s) return null
  const rows: [string, string | number][] = [
    ['decode', `${s.decodeMs} ms/f`],
    ['jitter buf', `${s.jitterMs} ms`],
    ['rtt', `${s.rttMs} ms`],
    ['dropped', s.dropped],
    ['freezes', `${s.freezes} (${s.freezeS}s)`],
    ['pli', s.pli],
    ['ice', s.path],
  ]
  return (
    <div className="stage-pin pointer-events-none fixed top-[calc(max(0.5rem,env(safe-area-inset-top))+1.75rem)] left-[max(0.5rem,env(safe-area-inset-left))] z-20 rounded-xl px-2.5 py-2 font-figure text-[10.5px] leading-snug text-white/80">
      {rows.map(([k, v]) => (
        <div key={k} className="flex justify-between gap-4">
          <span className="text-white/50">{k}</span>
          <span>{v}</span>
        </div>
      ))}
    </div>
  )
}

// Live record/play indicator over the video, with controls reachable from the
// main screen (the Console modal mirrors the same state). Stage material: it
// sits on the video, so it is dark in every theme.
function RecordHud({ record }: { record: ReturnType<typeof useControl>['record'] }) {
  const { mode } = record
  if (mode === 'idle') return null
  if (mode === 'playing') {
    return (
      <Pill>
        <Play className="size-3.5 text-[#f0a07a]" />
        <span>Playing</span>
        <HudBtn onClick={record.stopPlay} title="Stop">
          <Square className="size-3.5" />
        </HudBtn>
      </Pill>
    )
  }
  return (
    <Pill>
      <span className={cn('size-2 rounded-full bg-[#ff6b5e]', mode === 'recording' && 'animate-pulse')} />
      <span>{mode === 'paused' ? 'Paused' : 'Recording'}</span>
      {mode === 'recording' ? (
        <HudBtn onClick={record.pause} title="Pause">
          <Pause className="size-3.5" />
        </HudBtn>
      ) : (
        <HudBtn onClick={record.resume} title="Resume">
          <Play className="size-3.5" />
        </HudBtn>
      )}
      <HudBtn onClick={record.stop} title="Stop">
        <Square className="size-3.5" />
      </HudBtn>
    </Pill>
  )
}

function Pill({ children }: { children: ReactNode }) {
  return (
    <div className="stage-pin fixed top-[max(0.5rem,env(safe-area-inset-top))] left-1/2 z-30 flex -translate-x-1/2 items-center gap-2 rounded-full py-1 pr-1 pl-3 text-[12px] font-medium">
      {children}
    </div>
  )
}

function HudBtn({ onClick, title, children }: { onClick: () => void; title: string; children: ReactNode }) {
  return (
    <button
      onClick={onClick}
      title={title}
      aria-label={title}
      className="grid size-7 place-items-center rounded-full bg-white/12 text-white outline-none transition-colors hover:bg-white/20 focus-visible:ring-2 focus-visible:ring-white/50 active:bg-white/30"
    >
      {children}
    </button>
  )
}
