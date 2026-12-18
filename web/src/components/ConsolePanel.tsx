import { useEffect, useRef, useState, type ReactNode } from 'react'
import { Camera, Check, Circle, Copy, Download, SwitchCamera, X } from 'lucide-react'
import { api, apiDo, apiJSON, destructivePost } from '../lib/rctl'
import type { FileTransfer } from '../lib/files'
import { Sheet, DialogOverlay } from './Sheet'
import { OptionMenu } from './OptionMenu'
import { Button } from './ui/button'
import { IconButton } from './ui/icon-button'
import { Input, Textarea } from './ui/input'
import { copyText } from '../lib/clipboard'
import { cn } from '../lib/cn'
import { CameraTransport } from '../lib/camera'
import { cameraRecordingToMp4 } from '../lib/cameraRecording'

// Console: the rich, occasional device tooling. Device/Diagnostics (data-dense)
// run full-width up top; the action tools flow in a 2-column masonry below, so
// the wide sheet reads horizontally instead of one tall column. Pure /v1 calls.
// (Camera / on-device screenshot / record-play are ported in a follow-up.)
type DeviceInfo = {
  name?: string; model?: string; model_id?: string; ios?: string; build?: string
  battery?: string; battery_state?: string; brightness?: number; cpu?: string
  memory?: string; storage?: string; uptime?: string; udid?: string; serial?: string; imei?: string
}
type DiagnosticsResponse = { categories: { title: string; fields: { label: string; value: string }[] }[] }
type RecordApi = {
  mode: 'idle' | 'recording' | 'paused' | 'playing' | 'pausing' | 'play-paused'
  count: number
  start: () => void
  pause: () => void
  resume: () => void
  stop: () => void
  play: () => void
  stopPlay: () => void
  pausePlay: () => void
  resumePlay: () => void
  exportScript: () => void
}
type CameraStatus = {
  enabled: boolean
  state: 'off' | 'waiting_for_app' | 'live'
  position: 'front' | 'back'
  owner?: string
  recording: boolean
  record_bytes: number
  record_ms: number
  record_path: string
}

const enc = encodeURIComponent

export default function ConsolePanel({
  onClose,
  onScreenshot,
  record,
  transfer,
}: {
  onClose: () => void
  onScreenshot: () => Promise<Blob>
  record: RecordApi
  transfer: FileTransfer
}) {
  return (
    <Sheet title="Console" onClose={onClose} wide>
      <div className="space-y-2.5 p-3">
        <DeviceCard />
        <OrientationCard />
        <DiagnosticsCard />
        <div className="gap-2.5 sm:columns-2 [&>*]:mb-2.5 [&>*]:break-inside-avoid">
          <FxCard />
          <CameraCard transfer={transfer} />
          <ScreenshotCard onScreenshot={onScreenshot} />
          <RecordCard record={record} />
          <LaunchCard />
          <TextAction title="Open URL" placeholder="https://apple.com" button="Open" run={(v) => apiDo(`/v1/openurl?url=${enc(v)}`)} />
          <TextAction title="Type text" placeholder="into the focused field" button="Type" run={(v) => apiDo(`/v1/type?text=${enc(v)}`)} />
          <AlertCard />
          <TextAction title="Toast" placeholder="message" button="Show" run={(v) => apiDo(`/v1/toast?text=${enc(v)}`)} />
          <ClipboardCard />
          <ScriptCard />
          <RespringCard />
        </div>
      </div>
    </Sheet>
  )
}

// ── primitives ──────────────────────────────────────────────────────────────
function Card({ title, action, children }: { title: string; action?: ReactNode; children: ReactNode }) {
  return (
    <section className="card-surface rounded-2xl p-3.5">
      <div className="mb-3 flex min-h-7 items-center gap-2">
        <h3 className="text-[13px] font-semibold">{title}</h3>
        {action && <div className="ml-auto">{action}</div>}
      </div>
      {children}
    </section>
  )
}

function Btn({ onClick, children, primary }: { onClick: () => void; children: ReactNode; primary?: boolean }) {
  return (
    <Button variant={primary ? 'default' : 'secondary'} onClick={onClick}>
      {children}
    </Button>
  )
}

// ── device ──────────────────────────────────────────────────────────────────
function KV({ k, v }: { k: string; v?: string | number }) {
  if (v === undefined || v === null || v === '') return null
  return (
    <div className="flex flex-col gap-0.5">
      <span className="text-[11.5px] text-muted-foreground">{k}</span>
      <span className="truncate text-[13px] text-foreground">{String(v)}</span>
    </div>
  )
}

function CopyRow({ k, v }: { k: string; v?: string }) {
  const [copied, setCopied] = useState(false)
  const [failed, setFailed] = useState(false)
  const timer = useRef<ReturnType<typeof setTimeout> | null>(null)
  const active = useRef(false)
  useEffect(() => {
    active.current = true
    return () => { active.current = false; if (timer.current) clearTimeout(timer.current) }
  }, [])
  if (!v) return null
  const copy = async () => {
    const ok = await copyText(v)
    if (!active.current) return
    if (timer.current) clearTimeout(timer.current)
    setCopied(ok)
    setFailed(!ok)
    timer.current = setTimeout(() => { setCopied(false); setFailed(false) }, 1600)
  }
  return (
    <div className="flex w-full items-center gap-2 text-left">
      <span className="w-12 shrink-0 text-[11.5px] text-muted-foreground">{k}</span>
      <span className="min-w-0 flex-1 select-text truncate font-figure text-[12px] text-text-2">{v}</span>
      <Button variant="ghost" size="icon-sm" onClick={copy} aria-label={`Copy ${k}`} title={copied ? 'Copied' : failed ? 'Copy failed. Select the text to copy manually.' : `Copy ${k}`}
        className="text-muted-foreground hover:text-foreground">
        {copied ? <Check className="size-3.5 text-positive" /> : <Copy className="size-3.5" />}
      </Button>
      <span role="status" className="sr-only">{copied ? `${k} copied` : failed ? `Could not copy ${k}. Select the text to copy manually.` : ''}</span>
    </div>
  )
}

function DeviceCard() {
  const [info, setInfo] = useState<DeviceInfo | null>(null)
  const [volume, setVolume] = useState<number | null>(null)
  const load = async () => {
    const j = await apiJSON<DeviceInfo>('/v1/deviceinfo')
    if (j) setInfo(j)
    const audio = await apiJSON<{ volume?: number }>('/v1/audio_output?status=1')
    setVolume(typeof audio?.volume === 'number' ? audio.volume : null)
  }
  useEffect(() => {
    load()
  }, [])
  return (
    <Card title="Device" action={<Btn onClick={load}>Refresh</Btn>}>
      {!info ? (
        <div className="text-[13px] text-muted-foreground">Loading…</div>
      ) : (
        <>
          <div className="grid grid-cols-2 gap-x-4 gap-y-2.5 sm:grid-cols-4">
            <KV k="Name" v={info.name} />
            <KV k="Model" v={info.model} />
            <KV k="Model ID" v={info.model_id} />
            <KV k="iOS" v={info.ios && `${info.ios}${info.build ? ` (${info.build})` : ''}`} />
            <KV k="CPU" v={info.cpu} />
            <KV k="Memory" v={info.memory} />
            <KV k="Storage" v={info.storage} />
            <KV k="Battery" v={info.battery && `${info.battery}${info.battery_state ? ` · ${info.battery_state}` : ''}`} />
            <KV k="Brightness" v={info.brightness != null ? `${Math.round(info.brightness * 100)}%` : undefined} />
            <KV k="Volume" v={volume != null ? `${Math.round(volume * 100)}%` : undefined} />
            <KV k="Uptime" v={info.uptime} />
          </div>
          {(info.udid || info.serial || info.imei) && (
            <div className="mt-3 space-y-1 border-t border-border pt-2.5">
              <CopyRow k="UDID" v={info.udid} />
              <CopyRow k="Serial" v={info.serial} />
              <CopyRow k="IMEI" v={info.imei} />
            </div>
          )}
        </>
      )}
    </Card>
  )
}

function OrientationCard() {
  const [value, setValue] = useState(0)
  const [supported, setSupported] = useState(false)
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState('')
  useEffect(() => {
    let active = true
    apiJSON<{ supported?: boolean; locked?: boolean; orientation?: number }>('/v1/orientation').then((status) => {
      if (!active) return
      setSupported(!!status?.supported)
      setValue(status?.locked ? status.orientation || 1 : 0)
    })
    return () => { active = false }
  }, [])
  return <Card title="Device orientation">
    <OptionMenu label="Device orientation" value={String(value)} disabled={!supported || busy}
      options={[
        ['0', 'Automatic'], ['1', 'Portrait'], ['2', 'Portrait upside down'],
        ['3', 'Landscape left'], ['4', 'Landscape right'],
      ]}
      onChange={async (next) => {
        const orientation = Number(next)
        setBusy(true); setError('')
        try {
          const response = await api('/v1/orientation', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ orientation }) })
          if (!response.ok) throw new Error('Device orientation request failed.')
          setValue(orientation)
        } catch (e) { setError(e instanceof Error ? e.message : 'Request failed.') }
        finally { setBusy(false) }
      }} />
    {!supported && <p className="mt-2 text-[12px] text-muted-foreground">Unavailable on this device.</p>}
    {error && <p role="alert" className="mt-2 text-[12px] text-destructive">{error}</p>}
  </Card>
}

function DiagnosticsCard() {
  const [data, setData] = useState<DiagnosticsResponse | null>(null)
  const [loading, setLoading] = useState(false)
  const run = async () => {
    setLoading(true)
    const j = await apiJSON<DiagnosticsResponse>('/v1/diagnostics')
    setLoading(false)
    if (j) setData(j)
  }
  return (
    <Card title="Diagnostics" action={<Btn onClick={run}>{loading ? '…' : data ? 'Refresh' : 'Run'}</Btn>}>
      {!data ? (
        <div className="text-[13px] text-muted-foreground">Jailbreak, performance, storage and network status, gathered on demand.</div>
      ) : (
        <div className="grid grid-cols-1 gap-x-5 gap-y-3.5 sm:grid-cols-2">
          {data.categories.map((cat) => (
            <div key={cat.title}>
              <div className="mb-1.5 text-[12px] font-semibold text-foreground">{cat.title}</div>
              <div className="space-y-1">
                {cat.fields.map((f) => (
                  <div key={f.label} className="flex justify-between gap-3 text-[12.5px]">
                    <span className="shrink-0 text-muted-foreground">{f.label}</span>
                    <span className="truncate text-right font-figure text-text-2">{f.value}</span>
                  </div>
                ))}
              </div>
            </div>
          ))}
        </div>
      )}
    </Card>
  )
}

// ── action tools ────────────────────────────────────────────────────────────
function TextAction({
  title,
  placeholder,
  button,
  run,
}: {
  title: string
  placeholder: string
  button: string
  run: (v: string) => void
}) {
  const [v, setV] = useState('')
  return (
    <Card title={title}>
      <div className="flex gap-1.5">
        <Input
          value={v}
          onChange={(e) => setV(e.target.value)}
          onKeyDown={(e) => e.key === 'Enter' && run(v)}
          placeholder={placeholder}
          aria-label={title}
          spellCheck={false}
        />
        <Btn primary onClick={() => run(v)}>
          {button}
        </Btn>
      </div>
    </Card>
  )
}

function FxCard() {
  const [t, setT] = useState('')
  const text = () => enc(t || 'Boo!')
  return (
    <Card title="FX / Pranks">
      <Input
        value={t}
        onChange={(e) => setT(e.target.value)}
        placeholder="Text to speak or show"
        aria-label="FX text"
        spellCheck={false}
        className="mb-2"
      />
      <div className="flex flex-wrap gap-1.5">
        <Btn onClick={() => apiDo(`/v1/say?text=${text()}`)}>Speak</Btn>
        <Btn onClick={() => apiDo(`/v1/say?text=${text()}&pitch=0.45&rate=0.38`)}>Creepy</Btn>
        <Btn onClick={() => apiDo(`/v1/banner?text=${text()}&secs=4`)}>Banner</Btn>
        <Btn onClick={() => apiDo(`/v1/spook?text=${text()}`)}>Spook</Btn>
        <Btn onClick={() => apiDo(`/v1/flash?times=8&color=ff0000`)}>Flash</Btn>
        <Btn onClick={() => apiDo(`/v1/sound?id=1304`)}>Sound</Btn>
      </div>
    </Card>
  )
}

function LaunchCard() {
  const [v, setV] = useState('')
  const [apps, setApps] = useState<{ name: string; id: string }[]>([])
  useEffect(() => {
    apiJSON<{ name: string; id: string }[]>('/v1/apps').then((a) => a && setApps(a))
  }, [])
  const launch = () => {
    const t = v.trim()
    if (!t) return
    const m = apps.find((a) => a.name === t)
    apiDo(`/v1/launch?bundle=${enc(m ? m.id : t)}`)
  }
  return (
    <Card title="Launch app">
      <div className="flex gap-1.5">
        <Input
          list="rctl-apps"
          value={v}
          onChange={(e) => setV(e.target.value)}
          onKeyDown={(e) => e.key === 'Enter' && launch()}
          placeholder="App name or bundle id"
          aria-label="App to launch"
          spellCheck={false}
        />
        <datalist id="rctl-apps">
          {apps.map((a) => (
            <option key={a.id} value={a.name}>
              {a.id}
            </option>
          ))}
        </datalist>
        <Btn primary onClick={launch}>
          Launch
        </Btn>
      </div>
    </Card>
  )
}

function AlertCard() {
  const [title, setTitle] = useState('')
  const [msg, setMsg] = useState('')
  return (
    <Card title="Alert">
      <div className="space-y-1.5">
        <Input value={title} onChange={(e) => setTitle(e.target.value)} placeholder="Title" aria-label="Alert title" />
        <div className="flex gap-1.5">
          <Input value={msg} onChange={(e) => setMsg(e.target.value)} placeholder="Message" aria-label="Alert message" />
          <Btn primary onClick={() => apiDo(`/v1/alert?title=${enc(title)}&message=${enc(msg)}`)}>
            Show
          </Btn>
        </div>
      </div>
    </Card>
  )
}

function ClipboardCard() {
  const [v, setV] = useState('')
  const get = async () => {
    const j = await apiJSON<{ text?: string }>('/v1/clipboard')
    if (j) setV(j.text || '')
  }
  return (
    <Card title="Clipboard">
      <Textarea
        value={v}
        onChange={(e) => setV(e.target.value)}
        rows={2}
        placeholder="Clipboard text"
        aria-label="Clipboard text"
      />
      <div className="mt-1.5 flex gap-1.5">
        <Btn onClick={get}>Get</Btn>
        <Btn primary onClick={() => api('/v1/clipboard', { method: 'POST', body: v }).catch(() => {})}>
          Set on device
        </Btn>
      </div>
    </Card>
  )
}

function ScriptCard() {
  const [v, setV] = useState('')
  const [error, setError] = useState('')
  return (
    <Card title="Script (JSON macro)">
      <Textarea
        value={v}
        onChange={(e) => setV(e.target.value)}
        rows={3}
        placeholder='{"actions":[{"type":"tap","x":0.5,"y":0.5}]}'
        aria-label="Script JSON"
        spellCheck={false}
        className="font-figure sm:text-[12px]"
      />
      <div className="mt-1.5">
        <Btn primary onClick={async () => {
          setError('')
          try {
            const response = await api('/v1/script', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: v })
            if (!response.ok) {
              const result = await response.json().catch(() => null)
              throw new Error(result?.error || 'Script rejected.')
            }
          } catch (e) { setError(e instanceof Error ? e.message : 'Script request failed.') }
        }}>
          Run
        </Btn>
      </div>
      {error && <p role="alert" className="mt-2 text-[12px] text-destructive">{error}</p>}
    </Card>
  )
}

function CameraCard({ transfer }: { transfer: FileTransfer }) {
  const [info, setInfo] = useState('')
  const [img, setImg] = useState<string | null>(null)
  const blobRef = useRef<Blob | null>(null)
  const [livePosition, setLivePosition] = useState<'back' | 'front' | null>(null)
  const snap = async (pos: 'back' | 'front') => {
    setInfo('capturing…')
    setImg(null)
    try {
      // /v1/camera only triggers the snap and returns a tiny status; the JPEG is
      // pulled over the P2P files channel (the relay tunnel can't carry a multi-MB
      // body without dropping the device link).
      const r = await api(`/v1/camera?pos=${pos}&nodata=1`)
      if (!r.ok) {
        let m = 'failed'
        try {
          m = ((await r.json()) as { error?: string }).error || m
        } catch {
          /* ignore */
        }
        setInfo(m)
        return
      }
      const j = (await r.json()) as { ready?: boolean; path?: string }
      if (!j.ready) {
        setInfo('no photo')
        return
      }
      setInfo('transferring…')
      const blob = await transfer.fetch(j.path || '/tmp/rctl_cam.jpg')
      blobRef.current = blob
      setImg(URL.createObjectURL(blob))
      setInfo('')
    } catch (e) {
      setInfo(e instanceof Error ? e.message : 'transfer failed')
    }
  }
  const save = () => {
    const b = blobRef.current
    if (!b) return
    const u = URL.createObjectURL(b)
    const a = document.createElement('a')
    a.href = u
    a.download = `rctl-cam-${Date.now()}.jpg`
    a.click()
    setTimeout(() => URL.revokeObjectURL(u), 1000)
  }
  return (
    <Card title="Camera">
      <div className="flex flex-wrap gap-1.5">
        <Btn primary onClick={() => setLivePosition('back')}>
          <Camera /> Live
        </Btn>
        <Btn onClick={() => snap('back')}>Rear</Btn>
        <Btn onClick={() => snap('front')}>Front</Btn>
        {img && (
          <Btn primary onClick={save}>
            Save
          </Btn>
        )}
      </div>
      {info && <div role="status" className="mt-2 text-[12.5px] text-muted-foreground">{info}</div>}
      {img && <img src={img} alt="camera" className="mt-2.5 w-full rounded-xl" />}
      {livePosition && (
        <CameraLiveView initialPosition={livePosition} transfer={transfer} onClose={() => setLivePosition(null)} />
      )}
    </Card>
  )
}

function CameraLiveView({
  initialPosition,
  transfer,
  onClose,
}: {
  initialPosition: 'back' | 'front'
  transfer: FileTransfer
  onClose: () => void
}) {
  const videoRef = useRef<HTMLVideoElement>(null)
  const transportRef = useRef<CameraTransport | null>(null)
  const [position, setPosition] = useState(initialPosition)
  const [transportState, setTransportState] = useState('connecting')
  const [status, setStatus] = useState<CameraStatus | null>(null)
  const [busy, setBusy] = useState(false)

  const applyStatus = (value: CameraStatus) => {
    setStatus(value)
    transportRef.current?.setExpectedLive(value.state === 'live')
  }
  const loadStatus = () => apiJSON<CameraStatus>('/v1/cam_status?lease=1')
  useEffect(() => {
    let cancelled = false
    let startTimer = 0
    let requestAbort: AbortController | null = null
    const retryStart = () => {
      if (!cancelled) startTimer = window.setTimeout(start, 1500)
    }
    const start = async () => {
      const controller = new AbortController()
      requestAbort = controller
      const timeout = window.setTimeout(() => controller.abort(), 8000)
      let response: Response
      try {
        response = await api(`/v1/cam_live?on=1&pos=${initialPosition}&fps=10&bitrate=1500000`, {
          signal: controller.signal,
        })
      } catch {
        if (!cancelled) {
          setTransportState('reconnecting')
          retryStart()
        }
        return
      } finally {
        window.clearTimeout(timeout)
        if (requestAbort === controller) requestAbort = null
      }
      if (!response.ok) {
        if (!cancelled) {
          setTransportState('camera unavailable')
          retryStart()
        }
        return
      }
      if (cancelled) return
      const value = (await response.json()) as CameraStatus
      if (cancelled) return
      setStatus(value)
      const video = videoRef.current
      if (!video) return
      const transport = new CameraTransport(video, { onState: setTransportState })
      transportRef.current = transport
      transport.start()
      transport.setExpectedLive(value.state === 'live')
    }
    start().catch(() => {
      if (!cancelled) {
        setTransportState('camera unavailable')
        retryStart()
      }
    })
    let pollTimer = window.setTimeout(async function poll() {
      try {
        const value = await loadStatus()
        if (!cancelled && value) applyStatus(value)
      } catch {
        if (!cancelled) setTransportState('reconnecting')
      } finally {
        if (!cancelled) pollTimer = window.setTimeout(poll, 1000)
      }
    }, 1000)
    return () => {
      cancelled = true
      requestAbort?.abort()
      window.clearTimeout(startTimer)
      window.clearTimeout(pollTimer)
      transportRef.current?.stop()
      apiDo('/v1/cam_live?on=0')
    }
  }, [initialPosition])

  const switchPosition = async () => {
    const next = position === 'back' ? 'front' : 'back'
    setBusy(true)
    const response = await api(`/v1/cam_live?on=1&pos=${next}&fps=10&bitrate=1500000`).catch(() => null)
    setBusy(false)
    if (response?.ok) {
      setPosition(next)
      loadStatus().then((value) => { if (value) applyStatus(value) }).catch(() => {})
    }
  }
  const toggleRecording = async () => {
    setBusy(true)
    const on = !status?.recording
    const response = await api(`/v1/cam_record?on=${on ? 1 : 0}`).catch(() => null)
    setBusy(false)
    if (response?.ok) applyStatus((await response.json()) as CameraStatus)
  }
  const saveRecording = async () => {
    if (!status?.record_path || status.recording) return
    setBusy(true)
    try {
      const recording = await transfer.fetch(status.record_path)
      const mp4 = await cameraRecordingToMp4(recording)
      const url = URL.createObjectURL(mp4)
      const anchor = document.createElement('a')
      anchor.href = url
      anchor.download = `rctl-camera-${Date.now()}.mp4`
      anchor.click()
      window.setTimeout(() => URL.revokeObjectURL(url), 1000)
    } catch {
      setTransportState('recording download failed')
    } finally {
      setBusy(false)
    }
  }
  const stateLabel = status?.state === 'waiting_for_app'
    ? 'Open an app on the device'
    : status?.state === 'live'
      ? `${position === 'front' ? 'Front' : 'Rear'} camera${status.owner ? ` · ${status.owner}` : ''}`
      : transportState

  return (
    <DialogOverlay onClose={onClose} className="fixed inset-0 z-[70] flex flex-col bg-black text-white" aria-label="Live camera">
      <div className="flex h-13 shrink-0 items-center gap-2.5 border-b border-white/8 bg-[rgb(14_14_16)] pr-2.5 pl-4">
        <Camera className="size-4 shrink-0" />
        <span className="min-w-0 flex-1 truncate text-[13.5px] font-medium">{stateLabel}</span>
        {status?.recording && (
          <span className="flex items-center gap-1.5 font-figure text-[11.5px] text-[#ff8a80]">
            <span className="size-2 animate-pulse rounded-full bg-[#ff6b5e]" />
            {formatCameraDuration(status.record_ms)}
          </span>
        )}
        <button onClick={onClose} title="Close" aria-label="Close camera" className="grid size-8 place-items-center rounded-full text-white/80 outline-none transition-colors hover:bg-white/12 hover:text-white focus-visible:ring-2 focus-visible:ring-white/50 active:bg-white/20">
          <X className="size-4" />
        </button>
      </div>
      <div className="relative min-h-0 flex-1 bg-black">
        <video ref={videoRef} autoPlay playsInline muted className="size-full object-contain" />
        {status?.state !== 'live' && (
          <div className="absolute inset-0 grid place-items-center px-6 text-center text-[13.5px] text-white/60">{stateLabel}</div>
        )}
      </div>
      <div className="flex min-h-18 shrink-0 items-center justify-center gap-4 border-t border-white/8 bg-[rgb(14_14_16)] px-3 pb-[env(safe-area-inset-bottom)]">
        <button
          onClick={switchPosition}
          disabled={busy}
          title="Switch camera"
          aria-label="Switch camera"
          className="grid size-10 place-items-center rounded-full bg-white/12 outline-none transition-[background-color,scale] hover:bg-white/18 focus-visible:ring-2 focus-visible:ring-white/50 active:scale-95 disabled:opacity-40"
        >
          <SwitchCamera className="size-5" />
        </button>
        <button
          onClick={toggleRecording}
          disabled={busy || status?.state !== 'live'}
          title={status?.recording ? 'Stop recording' : 'Start recording'}
          aria-label={status?.recording ? 'Stop recording' : 'Start recording'}
          className={cn(
            'grid size-12 place-items-center rounded-full ring-2 ring-white/70 outline-none transition-[background-color,scale] focus-visible:ring-white active:scale-95 disabled:opacity-40',
            status?.recording ? 'bg-[#ff6b5e]' : 'bg-white/10',
          )}
        >
          {status?.recording ? <span className="size-4 rounded-sm bg-white" /> : <Circle className="size-7 fill-[#ff6b5e] text-[#ff6b5e]" />}
        </button>
        <button
          onClick={saveRecording}
          disabled={busy || status?.recording || !status?.record_bytes}
          title="Save recording"
          aria-label="Save recording"
          className="grid size-10 place-items-center rounded-full bg-white/12 outline-none transition-[background-color,scale] hover:bg-white/18 focus-visible:ring-2 focus-visible:ring-white/50 active:scale-95 disabled:opacity-30"
        >
          <Download className="size-5" />
        </button>
      </div>
    </DialogOverlay>
  )
}

function formatCameraDuration(ms: number) {
  const seconds = Math.max(0, Math.floor(ms / 1000))
  const minutes = Math.floor(seconds / 60)
  return `${minutes}:${String(seconds % 60).padStart(2, '0')}`
}

function RecordCard({ record }: { record: RecordApi }) {
  const { mode, count } = record
  const status =
    mode === 'recording'
      ? 'recording…'
      : mode === 'paused'
        ? 'paused'
        : mode === 'pausing' ? 'pausing after current gesture…'
        : mode === 'play-paused' ? 'playback paused'
        : mode === 'playing'
          ? 'playing…'
          : count
            ? `${count} events recorded`
            : 'no recording'
  const dot =
    mode === 'recording'
      ? 'bg-negative animate-pulse'
      : mode === 'paused'
        ? 'bg-warning'
        : mode === 'playing'
          ? 'bg-brand animate-pulse'
          : 'bg-muted-foreground/50'
  return (
    <Card title="Record & play">
      <div role="status" className="mb-2.5 flex items-center gap-2 text-[13px] text-text-2">
        <span className={cn('size-2 rounded-full', dot)} />
        {status}
      </div>
      <div className="flex flex-wrap gap-1.5">
        {count > 0 && mode === 'idle' && <IconButton variant="secondary" label="Export JSON script" onClick={record.exportScript}><Download /></IconButton>}
        {mode === 'recording' && (
          <>
            <Btn onClick={record.pause}>Pause</Btn>
            <Btn primary onClick={record.stop}>
              Stop
            </Btn>
          </>
        )}
        {mode === 'paused' && (
          <>
            <Btn onClick={record.resume}>Resume</Btn>
            <Btn primary onClick={record.stop}>
              Stop
            </Btn>
          </>
        )}
        {(mode === 'playing' || mode === 'pausing' || mode === 'play-paused') && (
          <>
            {mode === 'playing' ? <Btn onClick={record.pausePlay}>Pause</Btn> : <Btn onClick={record.resumePlay}>Resume</Btn>}
            <Btn onClick={record.start}>Record</Btn>
            <Btn primary onClick={record.stopPlay}>
              Stop
            </Btn>
          </>
        )}
        {mode === 'idle' && (
          <>
            <Btn onClick={record.start}>{count ? 'Re-record' : 'Record'}</Btn>
            {count > 0 && (
              <Btn primary onClick={record.play}>
                Play
              </Btn>
            )}
          </>
        )}
      </div>
    </Card>
  )
}

function ScreenshotCard({ onScreenshot }: { onScreenshot: () => Promise<Blob> }) {
  const [busy, setBusy] = useState(false)
  const [preview, setPreview] = useState<string | null>(null)
  const [error, setError] = useState('')
  const active = useRef(true)
  useEffect(() => { active.current = true; return () => { active.current = false } }, [])
  useEffect(() => () => { if (preview) URL.revokeObjectURL(preview) }, [preview])
  return (
    <Card title="Screenshot">
      {preview && <img src={preview} alt="Captured screen" className="mb-2.5 max-h-80 w-full rounded-xl object-contain" />}
      {error && <div role="alert" className="mb-2 text-[12px] text-destructive">{error}</div>}
      <div className="flex items-center gap-2">
      <Btn
        primary
        onClick={async () => {
          if (busy) return
          setBusy(true)
          setError('')
          try {
            const blob = await onScreenshot()
            if (active.current) setPreview(URL.createObjectURL(blob))
          } catch (e) {
            if (active.current) setError(e instanceof Error ? e.message : 'Screenshot failed.')
          } finally {
            if (active.current) setBusy(false)
          }
        }}
      >
        {busy ? 'Capturing…' : 'Capture'}
      </Btn>
      {preview && <a href={preview} download={`rctl-${Date.now()}.png`} title="Save screenshot" aria-label="Save screenshot" className="grid size-8 place-items-center rounded-full bg-wash text-foreground outline-none transition-colors hover:bg-wash-strong focus-visible:ring-3 focus-visible:ring-ring/40"><Download className="size-4" /></a>}
      </div>
    </Card>
  )
}

function RespringCard() {
  return (
    <Card title="Device control">
      <Btn
        onClick={() => {
          if (confirm('Respring the device?')) destructivePost('/v1/respring', 'respring', 'SpringBoard').catch(() => {})
        }}
      >
        Respring
      </Btn>
    </Card>
  )
}
