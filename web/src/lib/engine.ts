// Live-control engine: a faithful port of the vanilla page's WebRTC video +
// input core. It owns the imperative, delicate bits (the hardware-overlay <video>
// sizing, the orientation math, the input coordinate mapping, the control
// DataChannel vs HTTP input fallback) operating on DOM elements React hands it,
// so the hard-won behavior moves over unchanged instead of being re-derived.
//
// Two transports share this engine: WebRTC (relay or direct LAN) and the
// /stream WebCodecs fallback path. Audio playback and the files DataChannel are
// exposed via callbacks so those layers attach on top.

import { WEBRTC_MODE, RELAY_MODE, GUEST_ACCESS, guestHas, guestButtonHas, api, signalWS } from './rctl'
import { ORIENT_DEG as DEG, clientToNorm, fitScale, type StageRect } from './stageGeometry'
const ROT = [1, 4, 2, 3] // DEG steps 0,90,180,270 (Rotate button order)
const SYS: Record<string, number> = { home: 0x40, lock: 0x30, volup: 0xe9, voldn: 0xea }

// Physical KeyboardEvent.code -> HID usage (Keyboard/Keypad page 0x07).
const KEY_CODE_MAP: Record<string, number> = Object.assign(Object.create(null), {
  Digit0: 0x27,
  Enter: 0x28, NumpadEnter: 0x28, Escape: 0x29, Backspace: 0x2a, Tab: 0x2b, Space: 0x2c,
  Minus: 0x2d, Equal: 0x2e, BracketLeft: 0x2f, BracketRight: 0x30, Backslash: 0x31,
  Semicolon: 0x33, Quote: 0x34, Backquote: 0x35, Comma: 0x36, Period: 0x37, Slash: 0x38, CapsLock: 0x39,
  ArrowRight: 0x4f, ArrowLeft: 0x50, ArrowDown: 0x51, ArrowUp: 0x52,
  Delete: 0x4c, Home: 0x4a, End: 0x4d, PageUp: 0x4b, PageDown: 0x4e,
  ControlLeft: 0xe0, ShiftLeft: 0xe1, AltLeft: 0xe2, MetaLeft: 0xe3,
  ControlRight: 0xe4, ShiftRight: 0xe5, AltRight: 0xe6, MetaRight: 0xe7,
})
for (let i = 0; i < 26; i++) KEY_CODE_MAP['Key' + String.fromCharCode(65 + i)] = 0x04 + i
for (let i = 1; i <= 9; i++) KEY_CODE_MAP['Digit' + i] = 0x1d + i

export function codeToUsage(c: string): number {
  return KEY_CODE_MAP[c] || 0
}

// Big-endian 64-bit µs PTS from the 8-byte /stream payload header.
function ptsFromPayload(d: Uint8Array): number {
  const hi = d[0] * 16777216 + (d[1] << 16) + (d[2] << 8) + d[3]
  const lo = ((d[4] << 24) >>> 0) + (d[5] << 16) + (d[6] << 8) + d[7]
  return hi * 4294967296 + lo
}

const HEX = '0123456789abcdef'
// WebCodecs codec string from an Annex-B SPS NAL (type 7): avc1.PPCCLL.
function codecFromAU(au: Uint8Array): string | null {
  for (let i = 0, end = au.length - 8; i <= end; i++) {
    if (au[i] === 0 && au[i + 1] === 0 && au[i + 2] === 0 && au[i + 3] === 1 && (au[i + 4] & 0x1f) === 7) {
      const a = au[i + 5], b = au[i + 6], c = au[i + 7]
      return 'avc1.' + HEX[a >>> 4] + HEX[a & 15] + HEX[b >>> 4] + HEX[b & 15] + HEX[c >>> 4] + HEX[c & 15]
    }
  }
  return null
}

const MAX_STREAM_FRAME_LEN = 32 * 1024 * 1024
const STREAM_BUF_INITIAL = 64 * 1024
const STREAM_BUF_SHRINK_THRESHOLD = 512 * 1024

// Reusable amortized-O(1) framing buffer for /stream ([1B type][4B BE len][data]).
// Eliminates per-chunk O(N^2) allocations and hands out zero-copy subarrays.
export class StreamFrameBuffer {
  private buf = new Uint8Array(STREAM_BUF_INITIAL)
  private readOff = 0
  private writeOff = 0

  append(chunk: Uint8Array): void {
    const n = chunk.length
    if (n === 0) return
    const unread = this.writeOff - this.readOff
    if (this.writeOff + n > this.buf.length) {
      if (unread + n <= this.buf.length) {
        if (unread > 0) this.buf.copyWithin(0, this.readOff, this.writeOff)
        this.readOff = 0
        this.writeOff = unread
      } else {
        let cap = this.buf.length
        const needed = unread + n
        while (cap < needed) cap *= 2
        const next = new Uint8Array(cap)
        if (unread > 0) next.set(this.buf.subarray(this.readOff, this.writeOff), 0)
        this.buf = next
        this.readOff = 0
        this.writeOff = unread
      }
    }
    this.buf.set(chunk, this.writeOff)
    this.writeOff += n
  }

  // Extract the next complete frame as a zero-copy subarray valid until the next
  // append() or reset(). Throws if the header declares an impossible length.
  nextFrame(maxLen = MAX_STREAM_FRAME_LEN): { type: number; data: Uint8Array } | null {
    const avail = this.writeOff - this.readOff
    if (avail < 5) return null
    const off = this.readOff
    const b = this.buf
    const type = b[off]
    const len = ((b[off + 1] << 24) >>> 0) + (b[off + 2] << 16) + (b[off + 3] << 8) + b[off + 4]
    if (len > maxLen) throw new RangeError(`stream frame length ${len} exceeds limit ${maxLen}`)
    if (avail < 5 + len) return null
    const start = off + 5
    const end = start + len
    const data = b.subarray(start, end)
    this.readOff = end
    if (this.readOff === this.writeOff) {
      this.readOff = 0
      this.writeOff = 0
      if (this.buf.length > STREAM_BUF_SHRINK_THRESHOLD) this.buf = new Uint8Array(STREAM_BUF_INITIAL)
    }
    return { type, data }
  }

  reset(): void {
    this.readOff = 0
    this.writeOff = 0
    if (this.buf.length > STREAM_BUF_SHRINK_THRESHOLD) this.buf = new Uint8Array(STREAM_BUF_INITIAL)
  }
}

// A recorded input event: a touch ('t': phase p, finger i, normalized x/y) or a
// key ('k': HID usage u, down d). `t` is ms since the recording started.
export type { MacroEvent } from './macroPlayback'
import { MacroPlayback, type MacroEvent, type PlaybackState } from './macroPlayback'

export type DiagStats = {
  fps: number
  res: string
  decodeMs: number
  jitterMs: number
  dropped: number
  freezes: number
  freezeS: number
  pli: number
  rttMs: number | string
  path: string
  /** False when no video arrives to measure (a guest with tools only): the video fields are zero. */
  video: boolean
  /** Which connection the numbers come from; a reconnect starts a new one, whose counters restart at zero. */
  peer: number
}

export type EngineCallbacks = {
  onStatus?: (text: string) => void
  onEnded?: (reason?: string) => void
  onInputBlocked?: () => void
  onFrame?: () => void
  onOrient?: (o: number, manual: boolean) => void
  onGuestOperations?: (ch: RTCDataChannel) => void
  onControlChannel?: (ch: RTCDataChannel) => void
  onPointerChannel?: (ch: RTCDataChannel) => void
  onAudioChannel?: (ch: RTCDataChannel) => void
  onFilesChannel?: (ch: RTCDataChannel) => void
  onMicChannel?: (ch: RTCDataChannel) => void
  onRoomMicChannel?: (ch: RTCDataChannel) => void
}

const NOOP = () => {}

export class ControlEngine {
  private stage: HTMLElement
  private canvas: HTMLCanvasElement
  private video: HTMLVideoElement
  private cb: EngineCallbacks

  private orient = 1
  private manualOrient: number | null = null
  private dispEl: HTMLElement // the element the orientation transform applies to
  private frames = 0
  private control: RTCDataChannel | null = null

  // HTTP input fallback (used when no control DataChannel is open).
  private inputBusy = false
  private inputQueue: { p: number; f: number; x: string; y: string }[] = []
  private inputAbort: AbortController | null = null

  private pc: RTCPeerConnection | null = null
  private ws: WebSocket | null = null
  private videoFitCleanup: (() => void) | null = null
  private orientTimer: number | undefined
  private orientInFlight = false
  private orientAbort: AbortController | null = null
  private sysPressTimers = new Set<ReturnType<typeof setTimeout>>()
  private pendingSysReleases = new Set<() => void>()
  private stopped = false
  private guestInputBlocked = false
  private statsPrev: { decoded: number; t: number } | null = null
  private peerGen = 0
  private rec: MacroEvent[] | null = null // input recording buffer (null = not recording)
  private recT0 = 0
  private recPaused = false
  private recPausedAt = 0
  private playback = new MacroPlayback()

  // ---- local /stream (WebCodecs) decode state -----------------------------
  private dec: VideoDecoder | null = null
  private streamStarted = false
  private needKey = true
  private streamAbort: AbortController | null = null
  private codec = 'avc1.640033'
  private vq: VideoFrame[] = [] // decoded frames awaiting paced presentation
  private rafId = 0
  private ctx2d: CanvasRenderingContext2D | null = null
  private localMode = false // device-local P2P (no relay): signal over /ws/signal
  private fellBack = false // local WebRTC failed -> using the /stream fallback
  private rtcFallbackTimer = 0
  private wsUrl = '' // remembered so we can re-dial the same signaling socket
  private reconnectTimer = 0
  private rtcAttempts = 0 // consecutive failed WebRTC connects (reset on first frame)
  private disconnectGrace = 0 // pending "is this blip going to self-heal?" timer

  constructor(
    stage: HTMLElement,
    canvas: HTMLCanvasElement,
    video: HTMLVideoElement,
    cb: EngineCallbacks = {},
  ) {
    this.stage = stage
    this.canvas = canvas
    this.video = video
    this.cb = cb
    this.dispEl = canvas
  }

  // ---- lifecycle ----------------------------------------------------------
  start() {
    if (GUEST_ACCESS && !WEBRTC_MODE) { this.endGuest('This browser cannot establish the required WebRTC connection.'); return }
    if (WEBRTC_MODE) {
      this.startWebRTC(signalWS(GUEST_ACCESS && !guestHas('screen.view') ? 'operations' : 'screen'))
    } else if (RELAY_MODE) {
      // Relay with WebRTC disabled: use the authenticated stream tunnel as a
      // compatibility/debug fallback. Do not try local /ws/signal from a relay
      // origin; that endpoint exists only on rctld itself.
      this.startStream()
    } else if (typeof RTCPeerConnection !== 'undefined') {
      // Device-local P2P: signal over the device's own /ws/signal with host-only
      // ICE -> direct-LAN WebRTC (relay-grade video, no relay, no TURN). Falls
      // back to the WebCodecs /stream path if WebRTC can't connect (e.g. iOS
      // Safari over plain HTTP, which gates it).
      this.localMode = true
      // Full-res 60fps is wasteful for remote control and overloads the single
      // shared encoder (a fresh rctld defaults to it) -- with a 2nd viewer it can
      // CPU-kill the daemon. Start local at a smooth, light profile; the user can
      // raise it from the quality menu.
      this.setQuality(0.7, 30, 10000000)
      const proto = location.protocol === 'https:' ? 'wss' : 'ws'
      this.startWebRTC(`${proto}://${location.host}/ws/signal`)
    } else {
      this.startStream()
    }
  }

  private teardownPeer() {
    this.videoFitCleanup?.()
    this.videoFitCleanup = null
    this.orientAbort?.abort()
    this.orientAbort = null
    this.orientInFlight = false
    const pc = this.pc
    this.pc = null
    if (pc) {
      pc.ontrack = NOOP
      pc.ondatachannel = NOOP
      pc.onconnectionstatechange = NOOP
      pc.onicecandidate = NOOP
      try {
        pc.close()
      } catch {
        /* ignore */
      }
    }
    const ws = this.ws
    this.ws = null
    if (ws) {
      ws.onmessage = NOOP
      ws.onerror = NOOP
      ws.onclose = NOOP
      try {
        ws.close()
      } catch {
        /* ignore */
      }
    }
    this.control = null
  }

  // Local WebRTC couldn't connect: fall back to the WebCodecs /stream path
  // (itself guarded if WebCodecs is unavailable). Idempotent.
  private fallbackToStream() {
    if (GUEST_ACCESS) { this.endGuest(); return }
    if (this.fellBack) return
    this.fellBack = true
    if (this.rtcFallbackTimer) {
      clearTimeout(this.rtcFallbackTimer)
      this.rtcFallbackTimer = 0
    }
    if (this.reconnectTimer) {
      clearTimeout(this.reconnectTimer)
      this.reconnectTimer = 0
    }
    if (this.orientTimer) {
      clearInterval(this.orientTimer)
      this.orientTimer = undefined
    }
    this.teardownPeer()
    try {
      this.video.pause?.()
      this.video.srcObject = null
      this.video.style.display = 'none'
    } catch {
      /* ignore */
    }
    this.startStream()
  }

  // The WebRTC link dropped (peer 'failed', or no video within the grace window).
  // Tear the dead session down and re-dial the signaling socket with a capped
  // backoff -- this is what makes a tab heal itself instead of needing a manual
  // reload after the daemon was briefly busy (e.g. a second viewer churning). On
  // the relay path, after a few WebRTC misses we drop to the stream tunnel; the
  // local path has no usable stream fallback, so it keeps re-dialing.
  private scheduleReconnect(reason = 'The device connection was lost.') {
    if (GUEST_ACCESS) { this.endGuest(reason); return }
    if (this.stopped || this.fellBack || this.reconnectTimer) return
    if (this.rtcFallbackTimer) {
      clearTimeout(this.rtcFallbackTimer)
      this.rtcFallbackTimer = 0
    }
    if (this.disconnectGrace) {
      clearTimeout(this.disconnectGrace)
      this.disconnectGrace = 0
    }
    this.teardownPeer()
    if (!this.localMode && this.rtcAttempts >= 5) {
      this.fallbackToStream()
      return
    }
    const backoff = Math.min(5000, 600 * 2 ** this.rtcAttempts) + Math.floor(Math.random() * 250)
    this.rtcAttempts++
    this.status('reconnecting…')
    this.reconnectTimer = window.setTimeout(() => {
      this.reconnectTimer = 0
      if (this.stopped || this.fellBack) return
      this.startWebRTC(this.wsUrl)
    }, backoff)
  }

  private endGuest(reason?: string) {
    if (this.stopped) return
    this.stop()
    this.status('Session disconnected')
    this.cb.onEnded?.(reason)
  }

  stop() {
    this.stopPlay()
    this.stopped = true
    if (this.rtcFallbackTimer) { clearTimeout(this.rtcFallbackTimer); this.rtcFallbackTimer = 0 }
    if (this.orientTimer) { clearInterval(this.orientTimer); this.orientTimer = undefined }
    if (this.reconnectTimer) { clearTimeout(this.reconnectTimer); this.reconnectTimer = 0 }
    if (this.disconnectGrace) { clearTimeout(this.disconnectGrace); this.disconnectGrace = 0 }
    for (const timer of this.sysPressTimers) clearTimeout(timer)
    this.sysPressTimers.clear()
    // Flush pending owner hardware button releases before tearing down the
    // control channel so stateless /key inputs (e.g. Lock/Home) never stick held.
    for (const release of Array.from(this.pendingSysReleases)) release()
    this.pendingSysReleases.clear()
    this.streamAbort?.abort()
    this.streamAbort = null
    this.inputAbort?.abort()
    this.inputAbort = null
    this.teardownPeer()
    if (this.rafId) {
      cancelAnimationFrame(this.rafId)
      this.rafId = 0
    }
    this.resetStream()
    this.inputQueue = []
    try {
      this.video.pause?.()
      this.video.srcObject = null
    } catch {
      /* ignore */
    }
    if (GUEST_ACCESS) {
      this.video.removeAttribute('src')
      this.video.load()
      this.canvas.getContext('2d')?.clearRect(0, 0, this.canvas.width, this.canvas.height)
    }
  }

  private status(t: string) {
    this.cb.onStatus?.(t)
  }

  // ---- orientation --------------------------------------------------------
  effOrient() {
    return this.manualOrient != null ? this.manualOrient : this.orient
  }

  setAutoOrient() {
    this.manualOrient = null
    this.applyOrient()
    this.cb.onOrient?.(this.effOrient(), false)
  }

  rotate() {
    let i = ROT.indexOf(this.effOrient())
    if (i < 0) i = 0
    this.manualOrient = ROT[(i + 1) % 4]
    this.applyOrient()
    this.cb.onOrient?.(this.effOrient(), true)
  }

  // The stage's client rect, cached between layout changes: pointer moves read
  // it at up to 60 Hz and must not force a layout each time. applyOrient()
  // runs on every stage resize (hooks/useControl observes it) and refreshes it.
  private rect: StageRect | null = null
  private stageRect(): StageRect {
    if (!this.rect) {
      const r = this.stage.getBoundingClientRect()
      this.rect = { left: r.left, top: r.top, width: r.width || 1, height: r.height || 1 }
    }
    return this.rect
  }

  applyOrient() {
    this.rect = null
    const { width, height } = this.stageRect()
    const deg = DEG[this.effOrient()] || 0
    const cw = this.canvas.width || 1
    const ch = this.canvas.height || 1
    const r90 = deg === 90 || deg === -90
    const el = this.dispEl
    if (el !== this.canvas) {
      // WebRTC <video>: size with object-fit (layout) so the browser keeps it on
      // the zero-copy hardware overlay; a CSS scale/rotate would drop it onto the
      // slow compositor -> lag. Rotate only when actually needed.
      el.style.objectFit = 'contain'
      if (!deg) {
        el.style.position = ''
        el.style.left = ''
        el.style.top = ''
        el.style.width = width + 'px'
        el.style.height = height + 'px'
        el.style.transform = ''
      } else {
        el.style.position = 'absolute'
        el.style.left = '50%'
        el.style.top = '50%'
        el.style.width = (r90 ? height : width) + 'px'
        el.style.height = (r90 ? width : height) + 'px'
        el.style.transform = `translate(-50%,-50%) rotate(${deg}deg)`
      }
      return
    }
    const sc = fitScale(this.stageRect(), r90 ? ch : cw, r90 ? cw : ch)
    // Absolute-center like the WebRTC <video> path (grid centering drifted the
    // large intrinsic-size canvas downward on some layouts).
    el.style.position = 'absolute'
    el.style.left = '50%'
    el.style.top = '50%'
    el.style.transform = `translate(-50%,-50%) rotate(${deg}deg) scale(${sc})`
  }

  // Map a client (px) point on the displayed (rotated/scaled) surface back to
  // normalized framebuffer coordinates (the screen's fixed space).
  private clientToNorm(cx: number, cy: number): [number, number] {
    return clientToNorm(cx, cy, this.stageRect(), DEG[this.effOrient()] || 0, this.canvas.width || 1, this.canvas.height || 1)
  }

  // ---- input --------------------------------------------------------------
  private guestInputReady() {
    if (GUEST_ACCESS && this.control?.readyState === 'open' && this.control.bufferedAmount > 16384) {
      this.endGuest()
      return false
    }
    return true
  }
  // Touch phase 0=down 1=move 2=up; finger 0..10.
  sendTouchAt(p: number, cx: number, cy: number, finger: number) {
    // A gesture starts with a fresh rect: the stage can move without resizing
    // (the visual viewport scrolled under a soft keyboard), which no resize
    // observer reports. One layout read per gesture, none per move.
    if (p === 0) this.rect = null
    const [nx, ny] = this.clientToNorm(cx, cy)
    this.sendTouchNorm(p, GUEST_ACCESS ? Math.max(0, Math.min(1, nx)) : nx, GUEST_ACCESS ? Math.max(0, Math.min(1, ny)) : ny, finger)
  }

  // Send an already-normalized touch (the input map for live pointers, and the
  // replay path for recorded macros). Captures into the recording when active.
  private sendTouchNorm(p: number, nx: number, ny: number, finger: number) {
    if (this.stopped || this.guestInputBlocked || (GUEST_ACCESS && !guestHas('input.touch')) || !this.guestInputReady()) return
    const rx = Number.isFinite(nx) ? Math.round(nx * 10000) / 10000 : 0
    const ry = Number.isFinite(ny) ? Math.round(ny * 10000) / 10000 : 0
    if (this.rec && !this.recPaused)
      this.rec.push({ t: performance.now() - this.recT0, k: 't', p, i: finger, x: rx, y: ry })
    if (this.control && this.control.readyState === 'open') {
      try {
        this.control.send(`{"t":"t","p":${p},"i":${finger},"x":${rx},"y":${ry}}`)
      } catch {
        /* ignore */
      }
      return
    }
    if (GUEST_ACCESS) return
    this.queueInput({ p, f: finger, x: rx.toFixed(4), y: ry.toFixed(4) })
  }

  private queueInput(ev: { p: number; f: number; x: string; y: string }) {
    if (ev.p === 1) {
      const i = this.inputQueue.findIndex((x) => x.p === 1 && x.f === ev.f)
      if (i >= 0) {
        this.inputQueue[i] = ev
        return
      }
    }
    if (this.inputQueue.length >= 64) {
      const dropIdx = this.inputQueue.findIndex((x) => x.p === 1)
      if (dropIdx >= 0) this.inputQueue.splice(dropIdx, 1)
      else this.inputQueue.shift()
    }
    this.inputQueue.push(ev)
    this.pumpInput()
  }

  private pumpInput() {
    if (this.stopped || this.inputBusy || !this.inputQueue.length) return
    this.inputBusy = true
    const ev = this.inputQueue.shift()!
    const ac = new AbortController()
    this.inputAbort = ac
    api(`/input?phase=${ev.p}&id=${ev.f}&x=${ev.x}&y=${ev.y}`, { signal: ac.signal })
      .catch(() => {})
      .finally(() => {
        if (this.inputAbort === ac) this.inputAbort = null
        this.inputBusy = false
        if (!this.stopped) this.pumpInput()
      })
  }

  key(usage: number, down: number) {
    if (this.stopped || this.guestInputBlocked || (GUEST_ACCESS && !guestHas('input.keyboard')) || !this.guestInputReady()) return
    if (this.rec && !this.recPaused) this.rec.push({ t: performance.now() - this.recT0, k: 'k', u: usage, d: down })
    if (this.control && this.control.readyState === 'open') {
      try {
        this.control.send(`{"t":"k","pg":7,"u":${usage},"d":${down}}`)
      } catch {
        /* ignore */
      }
      return
    }
    if (GUEST_ACCESS) return
    api(`/key?p=7&u=${usage}&d=${down}`).catch(() => {})
  }

  // Hardware buttons (HID Consumer page 0x0C): a press+release tap.
  sysPress(name: string) {
    if (this.stopped || this.guestInputBlocked || (GUEST_ACCESS && !guestButtonHas(name)) || !this.guestInputReady()) return
    const u = SYS[name]
    if (!u) return
    if (this.control && this.control.readyState === 'open') {
      const channel = this.control
      try {
        channel.send(`{"t":"k","pg":12,"u":${u},"d":1}`)
        if (GUEST_ACCESS) {
          const timer = setTimeout(() => {
            this.sysPressTimers.delete(timer)
            if (this.stopped || this.control !== channel || channel.readyState !== 'open') return
            if (this.guestInputBlocked || !this.guestInputReady()) return
            try {
              channel.send(`{"t":"k","pg":12,"u":${u},"d":0}`)
            } catch {
              /* ignore */
            }
          }, 70)
          this.sysPressTimers.add(timer)
        } else {
          let released = false
          let timer: ReturnType<typeof setTimeout> | null = null
          const release = () => {
            if (released) return
            released = true
            if (timer != null) { clearTimeout(timer); this.sysPressTimers.delete(timer); timer = null }
            this.pendingSysReleases.delete(release)
            if (this.control === channel && channel.readyState === 'open') {
              try {
                channel.send(`{"t":"k","pg":12,"u":${u},"d":0}`)
                return
              } catch {
                /* fall back to HTTP release */
              }
            }
            api(`/key?p=12&u=${u}&d=0`, { keepalive: true }).catch(() => {})
          }
          this.pendingSysReleases.add(release)
          timer = setTimeout(release, 70)
          this.sysPressTimers.add(timer)
        }
      } catch {
        /* ignore */
      }
      return
    }
    if (GUEST_ACCESS) return
    let released = false
    let pressSettled = false
    let timer: ReturnType<typeof setTimeout> | null = null
    const sendUp = () => api(`/key?p=12&u=${u}&d=0`, { keepalive: true }).catch(() => {})
    const release = () => {
      if (released) return
      released = true
      if (timer != null) { clearTimeout(timer); this.sysPressTimers.delete(timer); timer = null }
      this.pendingSysReleases.delete(release)
      sendUp()
    }
    this.pendingSysReleases.add(release)
    api(`/key?p=12&u=${u}&d=1`).then(() => {
      pressSettled = true
      if (released) {
        sendUp()
        return
      }
      timer = setTimeout(release, 70)
      this.sysPressTimers.add(timer)
    }).catch(() => {
      if (!pressSettled) {
        released = true
        this.pendingSysReleases.delete(release)
      }
    })
  }

  // SpringBoard actions (page 0xF0): 1=Control Center, 2=Cover Sheet.
  springboard(u: number) {
    if (this.stopped || this.guestInputBlocked || (GUEST_ACCESS && !guestHas('input.button.system_ui')) || !this.guestInputReady()) return
    if (this.control && this.control.readyState === 'open') {
      try {
        this.control.send(JSON.stringify({ t: 'k', pg: 240, u, d: GUEST_ACCESS ? 2 : 1 }))
      } catch {
        /* ignore */
      }
      return
    }
    if (GUEST_ACCESS) return
    api(`/key?p=240&u=${u}&d=1`).catch(() => {})
  }

  // ---- diagnostics --------------------------------------------------------
  // Pull live receive-side WebRTC stats so we can see *why* a viewer (e.g. an
  // iPhone vs a Mac) struggles: decode cost/frame, jitter-buffer depth, drops,
  // freezes, the negotiated ICE path. fps is derived from the framesDecoded
  // delta because Safari often omits the framesPerSecond field.
  async sampleStats(): Promise<DiagStats | null> {
    if (!this.pc) return this.streamStats()
    const pc = this.pc
    let report: RTCStatsReport
    try {
      report = await pc.getStats()
    } catch {
      return null
    }
    if (this.pc !== pc) return null
    type Any = Record<string, unknown>
    let v: Any | null = null
    let transport: Any | null = null
    let pair: Any | null = null
    report.forEach((r) => {
      const x = r as unknown as Any
      if (x.type === 'inbound-rtp' && x.kind === 'video') v = x
      else if (x.type === 'transport') transport = x
    })
    const get = (id: unknown) => (typeof id === 'string' ? (report.get(id) as unknown as Any | undefined) : undefined)
    if (transport) pair = get((transport as Any).selectedCandidatePairId) ?? null
    if (!pair) report.forEach((r) => {
      const x = r as unknown as Any
      if (x.type === 'candidate-pair' && (x.nominated || x.selected)) pair = x
    })
    let local = '?'
    let remote = '?'
    if (pair) {
      local = (get((pair as Any).localCandidateId)?.candidateType as string) || '?'
      remote = (get((pair as Any).remoteCandidateId)?.candidateType as string) || '?'
    }
    const rtt = pair ? (pair as Any).currentRoundTripTime : undefined
    const link = { rttMs: typeof rtt === 'number' ? Math.round(rtt * 1000) : '?', path: `${local}/${remote}`, peer: this.peerGen }
    // No video (a guest with tools only, or before the first frame): the
    // candidate pair still says which way the link travels and how far.
    if (!v) {
      if (!pair) return null
      return { fps: 0, res: '', decodeMs: 0, jitterMs: 0, dropped: 0, freezes: 0, freezeS: 0, pli: 0, video: false, ...link }
    }
    const vv = v as Any
    const decoded = (vv.framesDecoded as number) || 0
    const now = performance.now()
    let fps = (vv.framesPerSecond as number) ?? 0
    if (this.statsPrev) {
      const dt = (now - this.statsPrev.t) / 1000
      if (dt > 0.2) fps = Math.max(0, Math.round((decoded - this.statsPrev.decoded) / dt))
    }
    this.statsPrev = { decoded, t: now }
    const emitted = (vv.jitterBufferEmittedCount as number) || 0
    const jitterMs = emitted ? Math.round((1000 * (vv.jitterBufferDelay as number)) / emitted) : 0
    const decodeMs = decoded ? +((1000 * (vv.totalDecodeTime as number)) / decoded).toFixed(1) : 0
    return {
      fps,
      res: `${(vv.frameWidth as number) || 0}×${(vv.frameHeight as number) || 0}`,
      decodeMs,
      jitterMs,
      dropped: (vv.framesDropped as number) || 0,
      freezes: (vv.freezeCount as number) || 0,
      freezeS: +(((vv.totalFreezesDuration as number) || 0)).toFixed(1),
      pli: (vv.pliCount as number) || 0,
      video: true,
      ...link,
    }
  }

  // The HTTP /stream path has no WebRTC stats: once frames decode, it reports
  // its frame rate and size so the status reads live, not "connecting".
  private streamStats(): DiagStats | null {
    if (!this.streamStarted || !this.frames) return null
    const now = performance.now()
    let fps = 0
    if (this.statsPrev) {
      const dt = (now - this.statsPrev.t) / 1000
      if (dt > 0.2) fps = Math.max(0, Math.round((this.frames - this.statsPrev.decoded) / dt))
    }
    this.statsPrev = { decoded: this.frames, t: now }
    return {
      fps, res: `${this.canvas.width}×${this.canvas.height}`, decodeMs: 0, jitterMs: 0, dropped: 0,
      freezes: 0, freezeS: 0, pli: 0, rttMs: '?', path: 'stream', video: true, peer: this.peerGen,
    }
  }

  // Change the device's shared encode profile (scale 0..1, fps, bitrate bps).
  // Lets a weak viewer dial the stream down without touching other viewers'
  // clients — the device re-applies it to the single VTCompressionSession.
  setQuality(scale: number, fps: number, bitrate: number) {
    if (GUEST_ACCESS) return
    api(`/config?scale=${scale}&fps=${fps}&bitrate=${bitrate}`).catch(() => {})
  }

  // Download a captured frame as a PNG, rotated to the current orientation so it's
  // upright. Both sources (the <video> overlay and the device's framebuffer PNG)
  // are the raw native-portrait surface; only the browser knows how the screen is
  // held, so it does the rotation here -- the same DEG[effOrient] the live overlay
  // uses for display.
  private rotatedBlob(src: CanvasImageSource, sw: number, sh: number): Promise<Blob> {
    if (!sw || !sh) return Promise.reject(new Error('No screen frame is available.'))
    const deg = DEG[this.effOrient()] || 0
    const r90 = deg === 90 || deg === -90
    const t = document.createElement('canvas')
    t.width = r90 ? sh : sw
    t.height = r90 ? sw : sh
    const x = t.getContext('2d')
    if (!x) return Promise.reject(new Error('Screenshot rendering is unavailable.'))
    x.translate(t.width / 2, t.height / 2)
    x.rotate((deg * Math.PI) / 180)
    x.drawImage(src, -sw / 2, -sh / 2)
    return new Promise((resolve, reject) => t.toBlob((blob) => blob ? resolve(blob) : reject(new Error('Screenshot encoding failed.')), 'image/png'))
  }

  // Local fallback: save the current <video> frame (stream quality, but upright).
  screenshot() {
    const v = this.video
    return this.rotatedBlob(v, v.videoWidth, v.videoHeight)
  }

  // Full-res device PNG (the raw native-portrait framebuffer): save it rotated to
  // the current orientation. When already upright (portrait) keep the original
  // bytes untouched; otherwise rotate through a canvas so a landscape screen isn't
  // saved sideways.
  async orientedBlob(blob: Blob): Promise<Blob> {
    if (!(DEG[this.effOrient()] || 0)) {
      return blob
    }
    const url = URL.createObjectURL(blob)
    try {
      const img = await new Promise<HTMLImageElement>((res, rej) => {
        const i = new Image()
        i.onload = () => res(i)
        i.onerror = rej
        i.src = url
      })
      return await this.rotatedBlob(img, img.naturalWidth, img.naturalHeight)
    } finally {
      URL.revokeObjectURL(url)
    }
  }

  // ---- macro record / play ------------------------------------------------
  recordStart() {
    this.stopPlay() // recording from within a playback restarts fresh
    this.rec = []
    this.recT0 = performance.now()
    this.recPaused = false
  }
  // Pause/resume freeze the timeline (recT0 is shifted by the paused span) so the
  // gap doesn't appear in playback.
  recordPause() {
    if (this.rec && !this.recPaused) {
      this.recPausedAt = performance.now()
      this.recPaused = true
    }
  }
  recordResume() {
    if (this.rec && this.recPaused) {
      this.recT0 += performance.now() - this.recPausedAt
      this.recPaused = false
    }
  }
  recordStop(): MacroEvent[] {
    const m = this.rec || []
    this.rec = null
    this.recPaused = false
    return m
  }

  stopPlay() {
    this.playback.stop()
  }
  pausePlay() { this.playback.pause() }
  resumePlay() { this.playback.resume() }

  // Replay a recorded macro with its original timing. Cancellable: the wait is
  // sliced so stopPlay() (or starting a record) aborts within ~50ms. Replays
  // aren't captured (rec stays null during play). Resolves when done or aborted.
  async play(macro: MacroEvent[], state: (state: PlaybackState) => void) {
    if (!macro.length || this.rec) return
    await this.playback.play(macro, (e) => {
      if (e.k === 't') this.sendTouchNorm(e.p ?? 1, e.x ?? 0, e.y ?? 0, e.i ?? 0)
      else this.key(e.u ?? 0, e.d ?? 0)
    }, state)
  }

  // ---- local /stream (WebCodecs) path -------------------------------------
  // Device-direct mode (no relay): pull the H.264 elementary stream over the
  // chunked HTTP body, decode with WebCodecs, and present through a small
  // PTS-paced jitter buffer aligned to the display refresh. The vanilla page
  // drew each frame the instant it decoded, so network jitter showed as
  // micro-stutter; buffering ~60ms and releasing on a playout clock makes it
  // as smooth as the WebRTC path while staying fully device-local.
  private async startStream() {
    if (typeof VideoDecoder === 'undefined') {
      // WebCodecs is a secure-context API: over plain HTTP on a LAN IP it's gated
      // off in standard Chromium (and others), so the decoder is unavailable.
      // Fail gracefully with a clear status instead of throwing a ReferenceError
      // that would leave the page looking dead.
      this.status('video unavailable here (WebCodecs needs a secure context)')
      return
    }
    this.status('connecting')
    this.peerGen++
    this.statsPrev = null
    this.dispEl = this.canvas
    this.canvas.style.display = ''
    this.streamAbort?.abort()
    const abort = new AbortController()
    this.streamAbort = abort
    let resp: Response
    try {
      resp = await api('/stream', { signal: abort.signal })
    } catch {
      if (!this.stopped) this.status('stream failed')
      return
    }
    if (this.stopped || abort.signal.aborted) return
    if (!resp.body) {
      this.status('no stream')
      return
    }
    if (!this.rafId) this.rafId = requestAnimationFrame(this.present)
    const reader = resp.body.getReader()
    const framer = new StreamFrameBuffer()
    this.status('')
    try {
      for (;;) {
        if (this.stopped) return
        let chunk: ReadableStreamReadResult<Uint8Array>
        try {
          chunk = await reader.read()
        } catch {
          if (!this.stopped) this.status('stream error')
          break
        }
        if (this.stopped) return
        if (chunk.done) {
          this.status('stream ended')
          break
        }
        framer.append(chunk.value!)
        // Check decoder backlog before draining the read chunk so a coalesced
        // TCP burst of several frames (which increments decodeQueueSize
        // synchronously) does not falsely drop deltas across a 2-10s GOP.
        const severeBacklog = (this.dec?.decodeQueueSize ?? 0) >= 30
        let frame: { type: number; data: Uint8Array } | null
        try {
          while ((frame = framer.nextFrame()) !== null) {
            const { type, data } = frame
            if (type === 2) {
              if (data.length >= 1 && data[0] !== this.orient) {
                this.orient = data[0]
                this.applyOrient()
                if (this.manualOrient == null) this.cb.onOrient?.(this.orient, false)
              }
              continue
            }
            if (type === 3) {
              this.resetStream()
              continue
            }
            if (type === 4) continue // local PCM audio — follow-up
            if (type !== 0 && type !== 1) continue
            if (data.length < 8) continue
            const pts = ptsFromPayload(data)
            const au = data.subarray(8)
            const key = type === 1
            if (!this.streamStarted) {
              if (!key) continue // wait for a keyframe to start decoding
              const cs = codecFromAU(au)
              if (cs) this.codec = cs
              this.mkdec()
              this.streamStarted = true
              this.needKey = false
            } else if (key) {
              this.needKey = false
            } else if (this.needKey || severeBacklog) {
              // Severe decoder overload: drop delta frames and resync on the
              // next keyframe rather than growing unbounded decode latency.
              this.needKey = true
              continue
            }
            try {
              this.dec!.decode(new EncodedVideoChunk({ type: key ? 'key' : 'delta', timestamp: pts, data: au }))
            } catch {
              this.needKey = true
            }
          }
        } catch {
          this.resetStream()
          framer.reset()
          this.status('stream error')
          break
        }
      }
    } finally {
      if (this.streamAbort === abort) this.streamAbort = null
      if (this.rafId) {
        cancelAnimationFrame(this.rafId)
        this.rafId = 0
      }
      this.resetStream()
      framer.reset()
      try {
        await reader.cancel()
      } catch {
        /* ignore */
      }
    }
  }

  private mkdec() {
    if (this.dec) {
      try {
        this.dec.close()
      } catch {
        /* ignore */
      }
    }
    const dec = new VideoDecoder({
      output: (f) => {
        if (this.stopped || this.dec !== dec) {
          try { f.close() } catch { /* ignore */ }
          return
        }
        // present() always draws the newest frame, so release any older
        // unpresented VideoFrame immediately instead of pinning GPU surfaces.
        while (this.vq.length) {
          try { this.vq.shift()?.close() } catch { /* ignore */ }
        }
        this.vq.push(f)
        this.frames++
        this.cb.onFrame?.()
      },
      error: () => {
        if (this.dec === dec) this.resetStream()
      },
    })
    this.dec = dec
    dec.configure({ codec: this.codec, optimizeForLatency: true } as VideoDecoderConfig)
  }

  // Present the freshest decoded frame and drop any older queued ones, aligned to
  // the display refresh. Vsync pacing removes the vanilla's draw-on-decode judder
  // while keeping latency at ~one frame (LAN jitter is low, so a playout buffer
  // would only add lag).
  private present = () => {
    if (this.stopped) {
      this.rafId = 0
      return
    }
    this.rafId = requestAnimationFrame(this.present)
    const q = this.vq
    if (!q.length) return
    const f = q.pop()!
    while (q.length) {
      try {
        q.shift()?.close()
      } catch {
        /* ignore */
      }
    }
    this.drawFrame(f)
    try {
      f.close()
    } catch {
      /* ignore */
    }
  }

  private drawFrame(f: VideoFrame) {
    const ctx = this.ctx2d ?? (this.ctx2d = this.canvas.getContext('2d'))
    if (!ctx) return
    if (this.canvas.width !== f.displayWidth || this.canvas.height !== f.displayHeight) {
      this.canvas.width = f.displayWidth
      this.canvas.height = f.displayHeight
      this.applyOrient()
    }
    ctx.drawImage(f, 0, 0)
  }

  private resetStream() {
    this.streamStarted = false
    this.needKey = true
    if (this.dec) {
      const dec = this.dec
      this.dec = null
      try {
        dec.close()
      } catch {
        /* ignore */
      }
    }
    for (const f of this.vq) {
      try {
        f.close()
      } catch {
        /* ignore */
      }
    }
    this.vq = []
  }

  // ---- WebRTC -------------------------------------------------------------
  // wsUrl is the signaling socket: the relay's /signal for internet sessions, or
  // the device's own /ws/signal for device-local P2P.
  private startWebRTC(wsUrl: string) {
    this.wsUrl = wsUrl
    // Re-entrant: a reconnect calls this again, so clear timers and any prior
    // peer/socket from the prior dial to avoid stacking intervals, sockets, or peers.
    this.teardownPeer()
    if (this.orientTimer) {
      clearInterval(this.orientTimer)
      this.orientTimer = undefined
    }
    if (this.rtcFallbackTimer) {
      clearTimeout(this.rtcFallbackTimer)
      this.rtcFallbackTimer = 0
    }
    const vid = this.video
    vid.autoplay = true
    vid.playsInline = true
    vid.muted = true
    vid.style.cssText = 'transform-origin:center center;pointer-events:none;background:#000'

    const framesAtDial = this.frames
    const needsVideo = !GUEST_ACCESS || guestHas('screen.view')
    const deadline = (milliseconds: number, reason: string) => {
      if (this.rtcFallbackTimer) clearTimeout(this.rtcFallbackTimer)
      this.rtcFallbackTimer = window.setTimeout(() => this.scheduleReconnect(reason), milliseconds)
    }
    let remoteReady = false
    const pend: RTCIceCandidateInit[] = []
    // Relay signaling supplies ICE in ready; construct once with those servers.
    // Some browsers reject setConfiguration even before negotiation. Silently
    // ignoring that failure leaves relay-only guests with no usable candidate.
    const createPeer = (iceServers: RTCIceServer[] = []) => {
      const pc = new RTCPeerConnection({ iceServers, ...(GUEST_ACCESS && !GUEST_ACCESS.allow_direct ? { iceTransportPolicy: 'relay' as const } : {}) })
      this.pc = pc
      // A new connection: its counters (frames, freezes) start from zero.
      this.peerGen++
      this.statsPrev = null
      pc.ontrack = (e) => {
        if (this.stopped || this.pc !== pc) return
        vid.srcObject = e.streams[0] || new MediaStream([e.track])
        try {
          // Direct-LAN local sessions need a small playout buffer (~50ms) to ride out
          // bursty delivery; the relay path stays at 0 (its RTT already buffers).
          ;(e.receiver as RTCRtpReceiver & { playoutDelayHint?: number }).playoutDelayHint = this.localMode ? 0.05 : 0
        } catch {
          /* ignore */
        }
        this.canvas.style.display = 'none'
        if (!vid.parentElement) this.stage.appendChild(vid)
        this.dispEl = vid
        vid.play().catch(() => {})
        // Size the <video> to the stream's pixel size; applyOrient scales/rotates it
        // to fit (the canvas keeps the same width/height as the input-map reference).
        const fit = () => {
          if (this.stopped || this.pc !== pc) return
          if (vid.videoWidth) {
            this.canvas.width = vid.videoWidth
            this.canvas.height = vid.videoHeight
            this.applyOrient()
            this.frames++
            if (this.rtcFallbackTimer) {
              clearTimeout(this.rtcFallbackTimer)
              this.rtcFallbackTimer = 0
            }
            this.rtcAttempts = 0 // a healthy link; let the next drop retry from scratch
            this.status('')
            this.cb.onFrame?.()
          }
        }
        this.videoFitCleanup?.()
        vid.addEventListener('loadedmetadata', fit)
        vid.addEventListener('resize', fit)
        this.videoFitCleanup = () => {
          vid.removeEventListener('loadedmetadata', fit)
          vid.removeEventListener('resize', fit)
        }
        fit()
      }

      pc.ondatachannel = (e) => {
        if (this.stopped || this.pc !== pc) { e.channel.close(); return }
        const ch = e.channel
        if (GUEST_ACCESS) {
          const permitted = ch.label === 'state' || ch.label === 'guest-operations' ||
            (ch.label === 'control' && GUEST_ACCESS.permissions.some((p) => p.startsWith('input.'))) ||
            (ch.label === 'audio' && guestHas('audio.playback.listen')) ||
            (ch.label === 'room-mic' && guestHas('audio.microphone.listen')) ||
            (ch.label === 'mic-in' && (guestHas('talk.speaker') || guestHas('talk.virtual_microphone')))
          if (!permitted) { ch.close(); this.endGuest('The device opened an unexpected channel. Access was closed.'); return }
        }
        if (ch.label === 'guest-operations') {
          this.cb.onGuestOperations?.(ch)
        } else if (ch.label === 'state') {
          ch.onmessage = (event) => {
            if (this.stopped || this.pc !== pc) return
            try {
              const state = JSON.parse(event.data) as { orientation?: number; input_blocked?: boolean; input_busy?: boolean }
              if (state.input_blocked) {
                this.guestInputBlocked = true
                this.cb.onInputBlocked?.()
                this.status('Owner took control. Connect again to request input.')
              }
              if (state.input_busy === true) this.status('Input is in use by another session')
              if (state.input_busy === false && !this.guestInputBlocked) this.status('Connected')
              const o = state.orientation
              if (typeof o === 'number' && o >= 1 && o <= 4 && o !== this.orient) {
                this.orient = o
                this.applyOrient()
                this.cb.onOrient?.(o, false)
              }
            } catch { /* ignore malformed state */ }
          }
        } else if (ch.label === 'control') {
          this.control = ch
          this.cb.onControlChannel?.(ch)
        } else if (ch.label === 'pointer' || ch.label === 'pointer-motion') {
          this.cb.onPointerChannel?.(ch)
        } else if (ch.label === 'audio') {
          this.cb.onAudioChannel?.(ch)
        } else if (ch.label === 'files') {
          this.cb.onFilesChannel?.(ch)
        } else if (ch.label === 'mic-in') {
          this.cb.onMicChannel?.(ch)
        } else if (ch.label === 'room-mic') {
          this.cb.onRoomMicChannel?.(ch)
        }
      }

      pc.onconnectionstatechange = () => {
        if (this.stopped || this.pc !== pc) return
        const st = pc.connectionState
        if (st === 'failed') {
          this.scheduleReconnect('The WebRTC connection failed.')
        } else if (st === 'disconnected') {
          // A 'disconnected' is often a transient blip that recovers on its own;
          // only re-dial if it hasn't healed within a short grace.
          if (!this.disconnectGrace)
            this.disconnectGrace = window.setTimeout(() => {
              this.disconnectGrace = 0
              if (this.pc === pc && (pc.connectionState === 'disconnected' || pc.connectionState === 'failed'))
                this.scheduleReconnect('The WebRTC connection did not recover.')
            }, 4000)
        } else if (st === 'connected') {
          if (this.rtcFallbackTimer) { clearTimeout(this.rtcFallbackTimer); this.rtcFallbackTimer = 0 }
          if (needsVideo && this.frames === framesAtDial) deadline(7000, 'The device did not deliver a screen frame.')
          if (GUEST_ACCESS && !guestHas('screen.view')) this.status('Connected')
          if (this.disconnectGrace) {
            clearTimeout(this.disconnectGrace)
            this.disconnectGrace = 0
          }
        }
      }

      pc.onicecandidate = (e) => {
        // An empty candidate marks the end of gathering, not a routable ICE
        // candidate. Our signaling contract carries candidates only.
        if (e.candidate?.candidate && !this.stopped && this.pc === pc && ws.readyState === 1)
          ws.send(JSON.stringify({
            kind: 'candidate',
            payload: { candidate: e.candidate.candidate, mid: e.candidate.sdpMid || '0' },
          }))
      }
      return pc
    }

    const ws = new WebSocket(wsUrl)
    this.ws = ws
    // TURN/TCP allocation and ICE need their own bounded connection window.
    // The first-frame deadline starts only after transport connection, so a
    // valid slow handshake is not misclassified as a broken screen encoder.
    deadline(30000, 'The WebRTC connection timed out.')
    ws.onmessage = async (ev) => {
      if (this.stopped || this.ws !== ws) return
      let m: { kind?: string; payload?: unknown }
      try {
        m = JSON.parse(ev.data)
      } catch {
        return
      }
      if (m.kind === 'ready') {
        if (this.pc) return // ICE is fixed for this signaling generation.
        try {
          createPeer(Array.isArray(m.payload) ? m.payload as RTCIceServer[] : [])
        } catch {
          this.scheduleReconnect('The browser could not configure the device connection.')
        }
      } else if (m.kind === 'offer') {
        try {
          // Direct LAN peers may send the offer without a relay ready message.
          if (GUEST_ACCESS && !this.pc) { this.endGuest('The signaling service did not configure the device connection.'); return }
          const pc = this.pc || createPeer()
          const p = m.payload as { sdp: string }
          await pc.setRemoteDescription({ type: 'offer', sdp: p.sdp })
          if (this.stopped || this.pc !== pc) return
          remoteReady = true
          for (const c of pend.splice(0)) {
            if (this.stopped || this.pc !== pc) return
            try {
              await pc.addIceCandidate(c)
            } catch {
              /* ignore */
            }
          }
          if (this.stopped || this.pc !== pc) return
          const a = await pc.createAnswer()
          await pc.setLocalDescription(a)
          if (this.stopped || this.pc !== pc || ws.readyState !== WebSocket.OPEN) return
          ws.send(JSON.stringify({ kind: 'answer', payload: { sdp: pc.localDescription!.sdp } }))
        } catch {
          this.status('negotiate err')
        }
      } else if (m.kind === 'candidate') {
        const p = m.payload as { candidate?: string; mid?: string }
        const ic = { candidate: (p.candidate || '').replace(/^a=/, ''), sdpMid: p.mid || '0' }
        if (remoteReady) {
          try {
            await this.pc?.addIceCandidate(ic)
          } catch {
            /* ignore */
          }
        } else if (pend.length < 128) pend.push(ic)
      }
    }
    ws.onerror = () => { if (!this.stopped && this.ws === ws) this.status('signal err') }
    if (GUEST_ACCESS) {
      ws.onclose = (event) => { if (this.ws === ws) this.endGuest(`The signaling connection closed (${event.code}).`) }
      return // Guests receive orientation through their authorized state channel.
    }
    ws.onclose = () => {
      if (this.stopped || this.ws !== ws) return
      const st = this.pc?.connectionState
      if (st !== 'connected') this.scheduleReconnect()
    }

    // Orientation: poll /orient (through the proxy) and re-apply on change.
    this.orientTimer = window.setInterval(async () => {
      if (this.stopped || this.orientInFlight || (typeof document !== 'undefined' && document.hidden)) return
      this.orientInFlight = true
      const ac = new AbortController()
      this.orientAbort = ac
      try {
        const r = await api('/orient', { signal: ac.signal })
        if (this.stopped || ac.signal.aborted) return
        const o = parseInt(await r.text(), 10)
        if (!this.stopped && o >= 1 && o <= 4 && o !== this.orient) {
          this.orient = o
          this.applyOrient()
          if (this.manualOrient == null) this.cb.onOrient?.(o, false)
        }
      } catch {
        /* ignore */
      } finally {
        if (this.orientAbort === ac) this.orientAbort = null
        this.orientInFlight = false
      }
    }, 1500)
  }
}

export { RELAY_MODE }
