// Browser half of `npm run dev:fixtures`: a stand-in device that lives in the
// page. It draws an invented home screen on a canvas, offers it to the real
// ControlEngine over a loopback RTCPeerConnection (so video, orientation,
// touch, keys, files and guest operations travel the production code paths),
// and answers the terminal sockets with a small fake shell. HTTP endpoints are
// served by fixture-plugin.ts. Nothing here ships: `vite build` never loads it.

type Fixture = { device: 'ipad' | 'iphone'; orient: number; entry: 'lan' | 'relay' | 'guest'; deviceId: string }
type GuestBootstrap = { permissions: string[] }

const w = window as unknown as Record<string, unknown>
const fixture = w.RCTL_FIXTURE as Fixture
const guest = (w.RCTL_GUEST_BOOTSTRAP as GuestBootstrap | undefined) ?? null
const guestHas = (permission: string) => !guest || guest.permissions.includes(permission)
const EXCHANGE_ROOT = '/var/mobile/Media/rctl-exchange'

const encoder = new TextEncoder()
const decoder = new TextDecoder()
const toBase64 = (bytes: Uint8Array) => {
  let text = ''
  for (let i = 0; i < bytes.length; i += 0x8000) text += String.fromCharCode(...bytes.subarray(i, i + 0x8000))
  return btoa(text)
}
const fromBase64 = (value: string) => Uint8Array.from(atob(value), (char) => char.charCodeAt(0))
const blobBytes = async (blob: Blob) => new Uint8Array(await blob.arrayBuffer())
const canvasBytes = (canvas: HTMLCanvasElement, type: string) =>
  new Promise<Uint8Array>((resolve, reject) => canvas.toBlob((blob) => (blob ? blobBytes(blob).then(resolve) : reject(new Error('encode_failed'))), type, 0.86))

async function getJSON<T>(path: string, init?: RequestInit): Promise<T> {
  const response = await fetch(path, init)
  if (!response.ok) throw new Error('unavailable')
  return (await response.json()) as T
}

// Media previews are SVG on the fixture server; guest transfers carry raster
// bytes like the device does, so draw them into a PNG first.
async function rasterize(url: string, size: number): Promise<Uint8Array> {
  const image = new Image()
  image.src = url
  await image.decode()
  const canvas = document.createElement('canvas')
  canvas.width = size
  canvas.height = size
  canvas.getContext('2d')!.drawImage(image, 0, 0, size, size)
  return canvasBytes(canvas, 'image/png')
}

/* ------------------------------ The screen ------------------------------ */

type Glyph = 'globe' | 'bars' | 'leaf' | 'wave' | 'ring' | 'tides' | 'plane' | 'flower' | 'orbit' | 'frame' | 'grid' | 'hex' | 'flame' | 'arcs' | 'lines' | 'clock'
const APPS: { name: string; hue: number; glyph: Glyph }[] = [
  { name: 'Atlas', hue: 205, glyph: 'globe' }, { name: 'Ledger', hue: 150, glyph: 'bars' },
  { name: 'Field', hue: 110, glyph: 'leaf' }, { name: 'Pulse', hue: 350, glyph: 'wave' },
  { name: 'Studio', hue: 265, glyph: 'ring' }, { name: 'Tides', hue: 190, glyph: 'tides' },
  { name: 'Courier', hue: 25, glyph: 'plane' }, { name: 'Garden', hue: 320, glyph: 'flower' },
  { name: 'Orbit', hue: 230, glyph: 'orbit' }, { name: 'Frame', hue: 40, glyph: 'frame' },
  { name: 'Metro', hue: 0, glyph: 'grid' }, { name: 'Hive', hue: 48, glyph: 'hex' },
  { name: 'Ember', hue: 14, glyph: 'flame' }, { name: 'Signal', hue: 170, glyph: 'arcs' },
  { name: 'Paper', hue: 60, glyph: 'lines' }, { name: 'Hours', hue: 215, glyph: 'clock' },
  { name: 'Canvas', hue: 285, glyph: 'frame' }, { name: 'Harbor', hue: 195, glyph: 'tides' },
  { name: 'Lumen', hue: 52, glyph: 'ring' }, { name: 'Trails', hue: 135, glyph: 'leaf' },
]
const DOCK: typeof APPS = [
  { name: 'Inbox', hue: 210, glyph: 'lines' }, { name: 'Sky', hue: 198, glyph: 'arcs' },
  { name: 'Tune', hue: 338, glyph: 'wave' }, { name: 'Routes', hue: 128, glyph: 'globe' },
  { name: 'Lens', hue: 0, glyph: 'ring' }, { name: 'Chat', hue: 150, glyph: 'arcs' },
]
const KEY_TEXT: Record<number, string> = { 0x28: 'Return', 0x29: 'Escape', 0x2a: 'Delete', 0x2b: 'Tab', 0x2c: 'Space' }

class FixtureScreen {
  readonly canvas = document.createElement('canvas')
  private ctx: CanvasRenderingContext2D
  private stream: MediaStream | null = null
  private readonly points: { w: number; h: number }
  private readonly scale: number
  private touches = new Map<number, { x: number; y: number }>()
  private ripples: { x: number; y: number; t: number }[] = []
  private locked = false
  private banner: { text: string; t: number } | null = null
  private started = performance.now()

  constructor(private kind: 'ipad' | 'iphone', private orient: number) {
    // The framebuffer is the device's fixed portrait space; the client
    // rotates presentation by the reported orientation.
    const [fbw, fbh] = kind === 'ipad' ? [834, 1194] : [585, 1266]
    this.canvas.width = fbw
    this.canvas.height = fbh
    this.ctx = this.canvas.getContext('2d')!
    const portrait = kind === 'ipad' ? { w: 834, h: 1194 } : { w: 390, h: 844 }
    this.points = this.landscape ? { w: portrait.h, h: portrait.w } : portrait
    this.scale = fbw / portrait.w
    // A canvas outside the document is not painted by every engine; keep it
    // attached, out of sight and out of the accessibility tree.
    Object.assign(this.canvas.style, { position: 'fixed', left: '-10000px', top: '0', width: '1px', height: '1px', pointerEvents: 'none' })
    this.canvas.setAttribute('aria-hidden', 'true')
    document.documentElement.appendChild(this.canvas)
    this.draw()
    window.setInterval(() => this.draw(), 1000 / 30)
  }

  private get landscape() { return this.orient === 3 || this.orient === 4 }

  track(): MediaStreamTrack {
    this.stream ??= this.canvas.captureStream(30)
    return this.stream.getVideoTracks()[0]
  }

  // Normalized fixed-space input back into logical (upright) points.
  private toLogical(nx: number, ny: number) {
    const fx = nx * this.canvas.width / this.scale
    const fy = ny * this.canvas.height / this.scale
    return this.landscape ? { x: fy, y: this.points.h - fx } : { x: fx, y: fy }
  }

  touch(phase: number, finger: number, nx: number, ny: number) {
    // The last normalized touch, for checking the input mapping from a test
    // driver (stage-rect mapping in split view).
    w.RCTL_FIXTURE_LAST_TOUCH = { phase, nx, ny }
    const point = this.toLogical(nx, ny)
    if (phase === 0) {
      this.ripples.push({ ...point, t: performance.now() })
      if (this.locked) { this.locked = false; this.flash('Unlocked') }
    }
    if (phase === 2) this.touches.delete(finger)
    else this.touches.set(finger, point)
  }

  key(page: number, usage: number, down: number) {
    if (!down) return
    if (page === 12) {
      if (usage === 0x40) { this.locked = false; this.flash('Home') }
      else if (usage === 0x30) this.locked = !this.locked
      else if (usage === 0xe9) this.flash('Volume up')
      else if (usage === 0xea) this.flash('Volume down')
    } else if (page === 240) this.flash(usage === 1 ? 'Control Center' : 'Notifications')
    else if (page === 7) {
      const letter = usage >= 0x04 && usage <= 0x1d ? String.fromCharCode(97 + usage - 0x04) : usage >= 0x1e && usage <= 0x27 ? String((usage - 0x1d) % 10) : KEY_TEXT[usage]
      if (letter) this.flash(`Key: ${letter}`)
    }
  }

  flash(text: string) { this.banner = { text, t: performance.now() } }

  private draw() {
    const c = this.ctx
    const now = performance.now()
    const t = (now - this.started) / 1000
    c.setTransform(1, 0, 0, 1, 0, 0)
    if (this.landscape) {
      c.translate(this.canvas.width, 0)
      c.rotate(Math.PI / 2)
    }
    c.scale(this.scale, this.scale)
    const { w, h } = this.points
    if (this.locked) this.drawLock(c, w, h)
    else this.drawHome(c, w, h, t)
    this.drawTouches(c, now)
    this.drawBanner(c, w, now)
  }

  private wallpaper(c: CanvasRenderingContext2D, w: number, h: number, t: number, dim = 0) {
    const base = c.createLinearGradient(0, 0, w * 0.4, h)
    base.addColorStop(0, '#1d2a44')
    base.addColorStop(0.55, '#3a2a4f')
    base.addColorStop(1, '#4a2f35')
    c.fillStyle = base
    c.fillRect(0, 0, w, h)
    const blobs: [number, number, number, string, number][] = [
      [0.18, 0.2, 0.55, 'rgba(64, 170, 180, 0.55)', 0],
      [0.82, 0.3, 0.5, 'rgba(240, 150, 90, 0.45)', 2],
      [0.55, 0.9, 0.6, 'rgba(150, 110, 220, 0.45)', 4],
    ]
    for (const [bx, by, br, color, phase] of blobs) {
      const x = (bx + Math.sin(t / 9 + phase) * 0.04) * w
      const y = (by + Math.cos(t / 11 + phase) * 0.04) * h
      const r = br * Math.max(w, h)
      const g = c.createRadialGradient(x, y, 0, x, y, r)
      g.addColorStop(0, color)
      g.addColorStop(1, 'rgba(0, 0, 0, 0)')
      c.fillStyle = g
      c.fillRect(0, 0, w, h)
    }
    if (dim) { c.fillStyle = `rgba(0, 0, 0, ${dim})`; c.fillRect(0, 0, w, h) }
  }

  private statusBar(c: CanvasRenderingContext2D, w: number) {
    const date = new Date()
    c.fillStyle = '#fff'
    c.font = '600 13px -apple-system, system-ui, sans-serif'
    c.textBaseline = 'middle'
    c.textAlign = 'left'
    c.fillText(date.toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' }), 22, 14)
    c.textAlign = 'right'
    c.font = '500 12px -apple-system, system-ui, sans-serif'
    c.fillText('84%', w - 50, 14)
    // A generic battery outline and signal bars; deliberately not any vendor's glyphs.
    c.strokeStyle = 'rgba(255,255,255,0.9)'
    c.lineWidth = 1
    roundRect(c, w - 44, 8, 22, 12, 3.5)
    c.stroke()
    c.fillRect(w - 42, 10, 15, 8)
    c.fillRect(w - 21, 12, 2, 4)
    for (let i = 0; i < 4; i++) c.fillRect(w - 100 + i * 5, 18 - (i + 1) * 3, 3, (i + 1) * 3)
  }

  private drawHome(c: CanvasRenderingContext2D, w: number, h: number, t: number) {
    this.wallpaper(c, w, h, t)
    this.statusBar(c, w)
    const pad = this.kind === 'ipad'
    const icon = pad ? 70 : 60
    let gridLeft: number, gridTop: number, cols: number, rows: number, gapX: number, gapY: number
    if (pad && this.landscape) {
      this.widgetClock(c, 44, 58, 300, 148)
      this.widgetAgenda(c, 44, 226, 300, 196)
      gridLeft = 404; gridTop = 64; cols = 5; rows = 4; gapX = (w - gridLeft - 44 - cols * icon) / (cols - 1); gapY = 54
    } else if (pad) {
      this.widgetClock(c, 44, 58, 360, 160)
      this.widgetAgenda(c, w - 404, 58, 360, 160)
      gridLeft = 64; gridTop = 270; cols = 5; rows = 5; gapX = (w - 128 - cols * icon) / (cols - 1); gapY = 62
    } else {
      this.widgetClock(c, 22, 58, w - 44, 150)
      gridLeft = 26; gridTop = 236; cols = 4; rows = 4; gapX = (w - 52 - cols * icon) / (cols - 1); gapY = 44
    }
    for (let row = 0; row < rows; row++) for (let col = 0; col < cols; col++) {
      const app = APPS[(row * cols + col) % APPS.length]
      this.appIcon(c, app, gridLeft + col * (icon + gapX), gridTop + row * (icon + gapY), icon, true)
    }
    // Page dots and the dock.
    const dockApps = pad ? DOCK : DOCK.slice(0, 4)
    const dockIcon = pad ? 62 : 56
    const dockGap = pad ? 18 : 22
    const dockW = dockApps.length * dockIcon + (dockApps.length - 1) * dockGap + 36
    const dockH = dockIcon + 30
    const dockX = (w - dockW) / 2
    const dockY = h - dockH - (pad ? 14 : 22)
    for (let i = 0; i < 3; i++) {
      c.fillStyle = i === 0 ? 'rgba(255,255,255,0.95)' : 'rgba(255,255,255,0.4)'
      c.beginPath()
      c.arc(w / 2 + (i - 1) * 14, dockY - 18, 3.5, 0, Math.PI * 2)
      c.fill()
    }
    c.fillStyle = 'rgba(255,255,255,0.22)'
    roundRect(c, dockX, dockY, dockW, dockH, pad ? 28 : 32)
    c.fill()
    dockApps.forEach((app, i) => this.appIcon(c, app, dockX + 18 + i * (dockIcon + dockGap), dockY + 15, dockIcon, false))
  }

  private widget(c: CanvasRenderingContext2D, x: number, y: number, ww: number, wh: number) {
    c.fillStyle = 'rgba(255,255,255,0.16)'
    roundRect(c, x, y, ww, wh, 24)
    c.fill()
    c.strokeStyle = 'rgba(255,255,255,0.18)'
    c.lineWidth = 0.5
    c.stroke()
  }

  private widgetClock(c: CanvasRenderingContext2D, x: number, y: number, ww: number, wh: number) {
    this.widget(c, x, y, ww, wh)
    const date = new Date()
    c.textAlign = 'left'
    c.textBaseline = 'alphabetic'
    c.fillStyle = 'rgba(255,255,255,0.7)'
    c.font = '600 13px -apple-system, system-ui, sans-serif'
    c.fillText(date.toLocaleDateString([], { weekday: 'long' }).toUpperCase(), x + 20, y + 32)
    c.fillStyle = '#fff'
    c.font = '300 64px -apple-system, system-ui, sans-serif'
    c.fillText(date.toLocaleTimeString([], { hour: '2-digit', minute: '2-digit', hour12: false }), x + 18, y + 98)
    c.font = '500 14px -apple-system, system-ui, sans-serif'
    c.fillStyle = 'rgba(255,255,255,0.75)'
    c.fillText(date.toLocaleDateString([], { month: 'long', day: 'numeric' }), x + 20, y + wh - 20)
  }

  private widgetAgenda(c: CanvasRenderingContext2D, x: number, y: number, ww: number, wh: number) {
    this.widget(c, x, y, ww, wh)
    c.textAlign = 'left'
    c.textBaseline = 'alphabetic'
    c.fillStyle = 'rgba(255,255,255,0.7)'
    c.font = '600 13px -apple-system, system-ui, sans-serif'
    c.fillText('UP NEXT', x + 20, y + 32)
    const rows: [string, string, string][] = [['10:00', 'Standup', '#7fd1c7'], ['13:30', 'Review sketches', '#f2b27a'], ['16:00', 'Ship notes', '#b9a2f0']]
    rows.slice(0, wh > 170 ? 3 : 2).forEach(([time, title, color], i) => {
      const ry = y + 62 + i * 42
      c.fillStyle = color
      roundRect(c, x + 20, ry - 14, 4, 30, 2)
      c.fill()
      c.fillStyle = '#fff'
      c.font = '600 15px -apple-system, system-ui, sans-serif'
      c.fillText(title, x + 34, ry)
      c.fillStyle = 'rgba(255,255,255,0.65)'
      c.font = '500 12px -apple-system, system-ui, sans-serif'
      c.fillText(time, x + 34, ry + 16)
    })
  }

  private appIcon(c: CanvasRenderingContext2D, app: (typeof APPS)[number], x: number, y: number, size: number, label: boolean) {
    const g = c.createLinearGradient(x, y, x, y + size)
    g.addColorStop(0, `hsl(${app.hue} 62% 62%)`)
    g.addColorStop(1, `hsl(${(app.hue + 18) % 360} 58% 44%)`)
    c.fillStyle = g
    roundRect(c, x, y, size, size, size * 0.23)
    c.fill()
    c.save()
    c.translate(x + size / 2, y + size / 2)
    c.scale(size / 60, size / 60)
    c.strokeStyle = 'rgba(255,255,255,0.95)'
    c.fillStyle = 'rgba(255,255,255,0.95)'
    c.lineWidth = 3.2
    c.lineCap = 'round'
    c.lineJoin = 'round'
    glyph(c, app.glyph)
    c.restore()
    if (!label) return
    c.fillStyle = '#fff'
    c.font = '500 12px -apple-system, system-ui, sans-serif'
    c.textAlign = 'center'
    c.textBaseline = 'alphabetic'
    c.shadowColor = 'rgba(0,0,0,0.35)'
    c.shadowBlur = 4
    c.fillText(app.name, x + size / 2, y + size + 17)
    c.shadowBlur = 0
  }

  private drawLock(c: CanvasRenderingContext2D, w: number, h: number) {
    this.wallpaper(c, w, h, 0, 0.55)
    const date = new Date()
    c.fillStyle = '#fff'
    c.textAlign = 'center'
    c.textBaseline = 'alphabetic'
    c.font = '500 18px -apple-system, system-ui, sans-serif'
    c.fillText(date.toLocaleDateString([], { weekday: 'long', month: 'long', day: 'numeric' }), w / 2, h * 0.2)
    c.font = '200 96px -apple-system, system-ui, sans-serif'
    c.fillText(date.toLocaleTimeString([], { hour: '2-digit', minute: '2-digit', hour12: false }), w / 2, h * 0.2 + 96)
    c.font = '500 14px -apple-system, system-ui, sans-serif'
    c.fillStyle = 'rgba(255,255,255,0.7)'
    c.fillText('Tap or press Home to unlock', w / 2, h - 40)
  }

  private drawTouches(c: CanvasRenderingContext2D, now: number) {
    this.ripples = this.ripples.filter((ripple) => now - ripple.t < 450)
    for (const ripple of this.ripples) {
      const p = (now - ripple.t) / 450
      c.strokeStyle = `rgba(255,255,255,${0.7 * (1 - p)})`
      c.lineWidth = 2
      c.beginPath()
      c.arc(ripple.x, ripple.y, 14 + p * 30, 0, Math.PI * 2)
      c.stroke()
    }
    for (const touch of this.touches.values()) {
      c.fillStyle = 'rgba(255,255,255,0.35)'
      c.beginPath()
      c.arc(touch.x, touch.y, 20, 0, Math.PI * 2)
      c.fill()
    }
  }

  private drawBanner(c: CanvasRenderingContext2D, w: number, now: number) {
    if (!this.banner || now - this.banner.t > 1600) return
    const alpha = Math.min(1, (1600 - (now - this.banner.t)) / 300)
    c.font = '600 14px -apple-system, system-ui, sans-serif'
    const width = c.measureText(this.banner.text).width + 40
    c.fillStyle = `rgba(20,20,24,${0.82 * alpha})`
    roundRect(c, (w - width) / 2, 34, width, 36, 18)
    c.fill()
    c.fillStyle = `rgba(255,255,255,${alpha})`
    c.textAlign = 'center'
    c.textBaseline = 'middle'
    c.fillText(this.banner.text, w / 2, 52)
  }
}

function roundRect(c: CanvasRenderingContext2D, x: number, y: number, w: number, h: number, r: number) {
  c.beginPath()
  c.moveTo(x + r, y)
  c.arcTo(x + w, y, x + w, y + h, r)
  c.arcTo(x + w, y + h, x, y + h, r)
  c.arcTo(x, y + h, x, y, r)
  c.arcTo(x, y, x + w, y, r)
  c.closePath()
}

// Simple geometric glyphs on a 60-unit icon centred at 0,0.
function glyph(c: CanvasRenderingContext2D, kind: Glyph) {
  const circle = (x: number, y: number, r: number, fill = false) => { c.beginPath(); c.arc(x, y, r, 0, Math.PI * 2); if (fill) c.fill(); else c.stroke() }
  const line = (...points: number[]) => { c.beginPath(); c.moveTo(points[0], points[1]); for (let i = 2; i < points.length; i += 2) c.lineTo(points[i], points[i + 1]); c.stroke() }
  switch (kind) {
    case 'globe': circle(0, 0, 16); c.beginPath(); c.ellipse(0, 0, 7, 16, 0, 0, Math.PI * 2); c.stroke(); line(-16, 0, 16, 0); break
    case 'bars': [-12, -2, 8].forEach((x, i) => { c.fillRect(x - 3, 12 - (i + 1) * 8, 7, (i + 1) * 8) }); break
    case 'leaf': c.beginPath(); c.ellipse(0, 0, 9, 17, Math.PI / 4, 0, Math.PI * 2); c.stroke(); line(-10, 10, 10, -10); break
    case 'wave': line(-17, 0, -10, -10, -3, 10, 4, -10, 11, 10, 17, 0); break
    case 'ring': circle(0, 0, 15); circle(0, 0, 6, true); break
    case 'tides': line(-16, -6, -8, -10, 0, -6, 8, -2, 16, -6); line(-16, 4, -8, 0, 0, 4, 8, 8, 16, 4); line(-16, 14, -8, 10, 0, 14, 8, 18, 16, 14); break
    case 'plane': c.beginPath(); c.moveTo(-15, 2); c.lineTo(16, -12); c.lineTo(4, 15); c.lineTo(0, 4); c.closePath(); c.stroke(); break
    case 'flower': for (let i = 0; i < 5; i++) circle(Math.cos((i / 5) * Math.PI * 2) * 9, Math.sin((i / 5) * Math.PI * 2) * 9, 6); circle(0, 0, 4, true); break
    case 'orbit': c.beginPath(); c.ellipse(0, 0, 18, 8, -0.4, 0, Math.PI * 2); c.stroke(); circle(0, 0, 6, true); circle(13, -9, 3, true); break
    case 'frame': c.strokeRect(-14, -14, 28, 28); line(-14, 6, -4, -2, 4, 6, 9, 1, 14, 6); break
    case 'grid': for (const x of [-10, 2]) for (const y of [-10, 2]) c.fillRect(x, y, 8, 8); break
    case 'hex': c.beginPath(); for (let i = 0; i < 6; i++) c.lineTo(Math.cos((i / 6) * Math.PI * 2) * 15, Math.sin((i / 6) * Math.PI * 2) * 15); c.closePath(); c.stroke(); break
    case 'flame': c.beginPath(); c.moveTo(0, -17); c.bezierCurveTo(14, -2, 12, 16, 0, 16); c.bezierCurveTo(-12, 16, -14, -2, 0, -17); c.stroke(); break
    case 'arcs': for (const r of [6, 12, 18]) { c.beginPath(); c.arc(-8, 10, r, -Math.PI / 2, 0); c.stroke() } circle(-8, 10, 2.5, true); break
    case 'lines': line(-13, -10, 13, -10); line(-13, -2, 13, -2); line(-13, 6, 5, 6); line(-13, 14, 9, 14); break
    case 'clock': circle(0, 0, 16); line(0, -9, 0, 0, 7, 4); break
  }
}

// The live camera: an invented scene, not a photo of anyone or anything.
class CameraScene {
  readonly canvas = document.createElement('canvas')
  private stream: MediaStream | null = null
  private started = performance.now()
  position = 'back'
  constructor() {
    this.canvas.width = 640
    this.canvas.height = 480
    Object.assign(this.canvas.style, { position: 'fixed', left: '-10000px', top: '0', width: '1px', height: '1px' })
    this.canvas.setAttribute('aria-hidden', 'true')
    document.documentElement.appendChild(this.canvas)
    this.draw()
    window.setInterval(() => this.draw(), 1000 / 15)
  }
  track() {
    this.stream ??= this.canvas.captureStream(15)
    return this.stream.getVideoTracks()[0]
  }
  draw() {
    const c = this.canvas.getContext('2d')!
    const t = (performance.now() - this.started) / 1000
    const g = c.createLinearGradient(0, 0, 0, 480)
    g.addColorStop(0, '#c9c2b4')
    g.addColorStop(0.62, '#a89c88')
    g.addColorStop(0.63, '#6f5f4c')
    g.addColorStop(1, '#4f4336')
    c.fillStyle = g
    c.fillRect(0, 0, 640, 480)
    c.fillStyle = 'rgba(255,255,255,0.35)'
    c.fillRect(380, 60, 180, 150)
    c.fillStyle = '#3f6b4f'
    const sway = Math.sin(t) * 6
    for (let i = 0; i < 5; i++) { c.beginPath(); c.ellipse(180 + sway + (i - 2) * 16, 230 - i * 8, 14, 46, (i - 2) * 0.35, 0, Math.PI * 2); c.fill() }
    c.fillStyle = '#b5683f'
    c.fillRect(150, 270, 66, 60)
    c.fillStyle = 'rgba(0,0,0,0.55)'
    c.fillRect(16, 16, 150, 26)
    c.fillStyle = '#fff'
    c.font = '500 13px ui-monospace, monospace'
    c.fillText(`${this.position === 'front' ? 'FRONT' : 'REAR'} ${String(Math.floor(t / 60)).padStart(2, '0')}:${String(Math.floor(t % 60)).padStart(2, '0')}`, 26, 34)
  }
  async jpeg() { this.draw(); return canvasBytes(this.canvas, 'image/jpeg') }
}

const screen = new FixtureScreen(fixture.device, fixture.orient)
let cameraScene: CameraScene | null = null
const camera = () => (cameraScene ??= new CameraScene())

/* ------------------------------ Fake shell ------------------------------ */

const PROMPT = '\x1b[1;32mroot@studio-tablet\x1b[0m:\x1b[1;34m~\x1b[0m# '
class FakeShell {
  private line = ''
  constructor(private out: (text: string) => void) {
    out('\x1b[2mrctl fixture shell. Nothing here touches a device; try `help`.\x1b[0m\r\n' + PROMPT)
  }
  input(text: string) {
    for (let i = 0; i < text.length; i++) {
      const char = text[i]
      if (char === '\x1b') { while (i < text.length && !/[A-Za-z~]/.test(text[i + 1] ?? 'A')) i++; i++; continue }
      if (char === '\r' || char === '\n') { this.out('\r\n'); this.run(this.line.trim()); this.line = ''; this.out(PROMPT) }
      else if (char === '\x7f' || char === '\b') { if (this.line) { this.line = this.line.slice(0, -1); this.out('\b \b') } }
      else if (char === '\x03') { this.out('^C\r\n' + PROMPT); this.line = '' }
      else if (char === '\x0c') { this.out('\x1b[2J\x1b[H' + PROMPT + this.line) }
      else if (char === '\t') { /* no completion */ }
      else if (char >= ' ') { this.line += char; this.out(char) }
    }
  }
  private run(command: string) {
    const [name, ...args] = command.split(/\s+/)
    const lines: Record<string, string> = {
      help: 'Commands: ls, uname, whoami, uptime, date, colors, echo, clear',
      ls: '\x1b[1;34mDocuments\x1b[0m  \x1b[1;34mDownloads\x1b[0m  \x1b[1;34mMedia\x1b[0m  \x1b[32mfield-notes.txt\x1b[0m  palette.json  \x1b[1;31marchive.tar.gz\x1b[0m',
      uname: 'Darwin studio-tablet 21.5.0 Darwin Kernel Version 21.5.0 arm64',
      whoami: 'root',
      uptime: ' 3 days,  4:12, 1 user, load averages: 1.21 1.08 0.96',
      date: new Date().toString(),
      colors: [30, 31, 32, 33, 34, 35, 36, 37].map((n) => `\x1b[${n}m\u2588\u2588 ${n}\x1b[0m \x1b[1;${n}m\u2588\u2588 ${n + 60}\x1b[0m`).join('  '),
    }
    if (!name) return
    if (name === 'clear') { this.out('\x1b[2J\x1b[H'); return }
    if (name === 'echo') { this.out(args.join(' ') + '\r\n'); return }
    this.out((lines[name] ?? `\x1b[31msh: ${name}: command not found\x1b[0m`) + '\r\n')
  }
}

/* --------------------------- WebSocket stand-in --------------------------- */

type Handler = { open(socket: FakeSocket): void | Promise<void>; receive(data: unknown): void | Promise<void>; close(): void }
const report = (error: unknown) => console.error('[fixture device]', error)

class FakeSocket extends EventTarget {
  static readonly CONNECTING = 0
  static readonly OPEN = 1
  static readonly CLOSING = 2
  static readonly CLOSED = 3
  readonly CONNECTING = 0
  readonly OPEN = 1
  readonly CLOSING = 2
  readonly CLOSED = 3
  readyState = 0
  binaryType: BinaryType = 'blob'
  bufferedAmount = 0
  protocol = ''
  extensions = ''
  onopen: ((event: Event) => void) | null = null
  onmessage: ((event: MessageEvent) => void) | null = null
  onclose: ((event: CloseEvent) => void) | null = null
  onerror: ((event: Event) => void) | null = null
  readonly url: string
  constructor(url: URL, private handler: Handler) {
    super()
    this.url = url.href
    window.setTimeout(() => {
      if (this.readyState !== 0) return
      this.readyState = 1
      this.emit(new Event('open'), this.onopen)
      Promise.resolve().then(() => handler.open(this)).catch(report)
    }, 10)
  }
  private emit<E extends Event>(event: E, listener: ((event: E) => void) | null) {
    listener?.call(this, event)
    this.dispatchEvent(event)
  }
  deliver(data: string | Uint8Array) {
    if (this.readyState !== 1) return
    const payload = typeof data === 'string' ? data : this.binaryType === 'arraybuffer' ? data.slice().buffer : new Blob([data.slice()])
    this.emit(new MessageEvent('message', { data: payload }), this.onmessage)
  }
  send(data: unknown) {
    if (this.readyState !== 1) throw new DOMException('WebSocket is not open', 'InvalidStateError')
    queueMicrotask(() => { Promise.resolve().then(() => this.handler.receive(data)).catch(report) })
  }
  close() {
    if (this.readyState >= 2) return
    this.readyState = 3
    this.handler.close()
    this.emit(new CloseEvent('close', { code: 1000, wasClean: true }), this.onclose)
  }
}

/* ----------------------------- Device peer ------------------------------ */

const FILE_CHUNK = 16 * 1024

function attachFiles(channel: RTCDataChannel) {
  channel.binaryType = 'arraybuffer'
  let upload: { path: string; parts: Uint8Array[] } | null = null
  const sendFile = async (path: string) => {
    try {
      let bytes: Uint8Array
      if (path === '/tmp/rctl_cam.jpg') bytes = await camera().jpeg()
      else {
        const response = await fetch(`/v1/pull_stream?path=${encodeURIComponent(path)}`)
        if (!response.ok) throw new Error('not_found')
        bytes = await blobBytes(await response.blob())
      }
      channel.send(JSON.stringify({ op: 'get_meta', name: path.split('/').pop(), size: bytes.length }))
      for (let offset = 0; offset < bytes.length; offset += FILE_CHUNK) channel.send(bytes.slice(offset, offset + FILE_CHUNK))
      channel.send(JSON.stringify({ op: 'get_eof' }))
    } catch (error) {
      channel.send(JSON.stringify({ op: 'err', msg: error instanceof Error ? error.message : 'read_failed' }))
    }
  }
  channel.onmessage = async (event) => {
    if (typeof event.data !== 'string') { upload?.parts.push(new Uint8Array(event.data as ArrayBuffer)); return }
    const message = JSON.parse(event.data) as { op: string; path?: string }
    if (message.op === 'get' && message.path) void sendFile(message.path)
    else if (message.op === 'put' && message.path) upload = { path: message.path, parts: [] }
    else if (message.op === 'put_eof' && upload) {
      const { path, parts } = upload
      upload = null
      const response = await fetch(`/v1/push?path=${encodeURIComponent(path)}`, { method: 'POST', body: new Blob(parts.map((part) => part.slice())) })
      channel.send(JSON.stringify(response.ok ? { op: 'put_ok' } : { op: 'err', msg: 'write_failed' }))
    }
  }
}

function attachControl(channel: RTCDataChannel) {
  channel.onmessage = (event) => {
    try {
      const message = JSON.parse(event.data as string) as { t: string; p?: number; i?: number; x?: number; y?: number; pg?: number; u?: number; d?: number }
      if (message.t === 't') screen.touch(message.p ?? 0, message.i ?? 0, message.x ?? 0, message.y ?? 0)
      else if (message.t === 'k') screen.key(message.pg ?? 7, message.u ?? 0, message.d ?? 0)
    } catch { /* malformed input is dropped, as on the device */ }
  }
}

// Both peers live in this page. Each host candidate goes over as it is and
// as a loopback copy: mDNS names that sandboxed or headless browsers cannot
// resolve need the copy, while browsers whose sockets are bound to interface
// addresses only connect on the original. ICE keeps whichever pair works.
const loopback = (candidate: string) => {
  const fields = candidate.split(' ')
  if (fields[7] === 'host' && fields.length > 7) fields[4] = '127.0.0.1'
  return fields.join(' ')
}
const variants = (candidate: string) => [...new Set([candidate, loopback(candidate)])]

// WebKit exposes no host candidate at all until the page has captured media,
// and two in-page peers then never meet. Probe once; if nothing gathers and
// capture is available, take the microphone for an instant (a one-time
// permission prompt, dev only) and release it again.
let candidatesReady: Promise<void> | null = null
function ensureCandidates() {
  candidatesReady ??= (async () => {
    const probe = new RTCPeerConnection()
    probe.createDataChannel('probe')
    const found = new Promise<boolean>((resolve) => {
      probe.onicecandidate = (event) => resolve(!!event.candidate)
      setTimeout(() => resolve(false), 1200)
    })
    await probe.setLocalDescription(await probe.createOffer())
    const gathered = await found
    probe.close()
    if (gathered || !navigator.mediaDevices?.getUserMedia) return
    console.info('[fixture device] This browser hides ICE candidates until media capture; requesting the microphone once.')
    const stream = await navigator.mediaDevices.getUserMedia({ audio: true }).catch(() => null)
    stream?.getTracks().forEach((track) => track.stop())
  })()
  return candidatesReady
}

function peer(kind: 'screen' | 'camera' | 'operations', withReady: boolean): Handler {
  let pc: RTCPeerConnection | null = null
  let remote = false
  let sender: RTCRtpSender | null = null
  const pending: RTCIceCandidateInit[] = []
  return {
    async open(socket) {
      await ensureCandidates()
      if (socket.readyState !== 1) return
      if (withReady) socket.deliver(JSON.stringify({ kind: 'ready', payload: [] }))
      pc = new RTCPeerConnection()
      const connection = pc
      if (kind !== 'operations') {
        const track = kind === 'camera' ? camera().track() : screen.track()
        track.contentHint = 'detail'
        sender = connection.addTrack(track, new MediaStream([track]))
      }
      const state = connection.createDataChannel('state')
      state.onopen = () => state.send(JSON.stringify({ v: 1, orientation: kind === 'camera' ? 1 : fixture.orient, input_busy: false }))
      if (kind !== 'camera') {
        const labels = guest
          ? ['guest-operations', ...(guest.permissions.some((p) => p.startsWith('input.')) ? ['control'] : []),
             ...(guestHas('audio.playback.listen') ? ['audio'] : []), ...(guestHas('audio.microphone.listen') ? ['room-mic'] : []),
             ...(guestHas('talk.speaker') || guestHas('talk.virtual_microphone') ? ['mic-in'] : [])]
          : ['control', 'files', 'audio', 'pointer', 'pointer-motion', 'mic-in', 'room-mic']
        for (const label of labels) {
          const channel = connection.createDataChannel(label, label === 'pointer-motion' ? { ordered: false, maxRetransmits: 0 } : {})
          if (label === 'control') attachControl(channel)
          else if (label === 'files') attachFiles(channel)
          else if (label === 'guest-operations') attachGuestOperations(channel)
        }
      }
      connection.onicecandidate = (event) => {
        if (!event.candidate?.candidate) return
        for (const candidate of variants(event.candidate.candidate))
          socket.deliver(JSON.stringify({ kind: 'candidate', payload: { candidate, mid: event.candidate.sdpMid || '0' } }))
      }
      await connection.setLocalDescription(await connection.createOffer())
      socket.deliver(JSON.stringify({ kind: 'offer', payload: { sdp: connection.localDescription!.sdp } }))
    },
    async receive(data) {
      if (!pc || typeof data !== 'string') return
      const message = JSON.parse(data) as { kind: string; payload: { sdp?: string; candidate?: string; mid?: string } }
      if (message.kind === 'answer' && message.payload.sdp) {
        await pc.setRemoteDescription({ type: 'answer', sdp: message.payload.sdp })
        remote = true
        // Start sharp: a loopback link has the bandwidth, and the default
        // ramp-up would show a blurry screen for the first seconds.
        if (sender) {
          const parameters = sender.getParameters()
          parameters.degradationPreference = 'maintain-resolution'
          for (const encoding of parameters.encodings ?? []) encoding.maxBitrate = 8_000_000
          await sender.setParameters(parameters).catch(() => {})
        }
        for (const candidate of pending.splice(0)) await pc.addIceCandidate(candidate).catch(() => {})
      } else if (message.kind === 'candidate' && message.payload.candidate) {
        for (const text of variants(message.payload.candidate)) {
          const candidate = { candidate: text, sdpMid: message.payload.mid || '0' }
          if (remote) await pc.addIceCandidate(candidate).catch(() => {})
          else pending.push(candidate)
        }
      }
    },
    close() { pc?.close(); pc = null },
  }
}

function shellSocket(): Handler {
  let shell: FakeShell | null = null
  return {
    open(socket) { shell = new FakeShell((text) => socket.deliver(encoder.encode(text))) },
    receive(data) {
      if (!(data instanceof Uint8Array) && !(data instanceof ArrayBuffer)) return
      const bytes = data instanceof Uint8Array ? data : new Uint8Array(data)
      if (bytes[0] === 1) shell?.input(decoder.decode(bytes.subarray(1)))
    },
    close() { shell = null },
  }
}

/* --------------------------- Guest operations --------------------------- */

function attachGuestOperations(channel: RTCDataChannel) {
  const transfers = new Map<string, { bytes: Uint8Array; name: string }>()
  let transferId = 0
  let upload: { path: string; parts: Uint8Array[] } | null = null
  let terminalOut: string[] = []
  let shell: FakeShell | null = null
  const recording = { microphone: false, camera: false }
  const transfer = (bytes: Uint8Array, name: string) => {
    const id = `fixture-transfer-${++transferId}`
    transfers.set(id, { bytes, name })
    return { transfer: id, size: bytes.length, name }
  }
  const exchange = (path = '') => `${EXCHANGE_ROOT}${path ? '/' + path : ''}`
  const pull = async (path: string) => blobBytes(await (await fetch(`/v1/pull_stream?path=${encodeURIComponent(path)}`)).blob())
  const post = (path: string, body: unknown) => getJSON(path, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body) })

  const operations: Record<string, (args: Record<string, unknown>) => Promise<unknown> | unknown> = {
    'confirmation.issue': () => ({ token: `fixture-token-${Date.now()}` }),
    'device.info': () => getJSON('/v1/deviceinfo'),
    'device.diagnostics': () => getJSON('/v1/diagnostics'),
    'device.brightness': ({ value }) => getJSON(`/v1/brightness?v=${Number(value)}`),
    'device.orientation': ({ orientation }) => ({ orientation }),
    'screen.snapshot': async () => transfer(await canvasBytes(screen.canvas, 'image/png'), 'screen.png'),
    'clipboard.read': () => getJSON('/v1/clipboard'),
    'clipboard.write': async ({ text }) => { await fetch('/v1/clipboard', { method: 'POST', body: String(text) }); return { written: true } },
    'apps.list': () => getJSON('/v1/apps'),
    'apps.launch': ({ bundle }) => { screen.flash(`Opening ${String(bundle) || 'app'}`); return { launched: bundle } },
    'apps.open_url': ({ url }) => ({ opened: url }),
    'input.text': ({ text }) => { screen.flash(`Typed ${String(text).length} characters`); return { typed: String(text).length } },
    'input.pointer': ({ action, sequence }) => action === 'acquire' ? { sequence: 0 } : { sequence: Number(sequence) || 0 },
    'audio.playback': ({ on }) => ({ on }),
    'audio.microphone': ({ on }) => ({ on }),
    'audio.output': ({ enabled }) => ({ enabled }),
    'audio.record': ({ on }) => { recording.microphone = !!on; return { recording: !!on } },
    'capture.status': () => ({ ...(guestHas('audio.microphone.record') ? { microphone: recording.microphone } : {}), ...(guestHas('camera.record') ? { camera: recording.camera } : {}) }),
    'capture.download': ({ kind }) => transfer(encoder.encode(`fixture ${String(kind)} recording`), kind === 'camera' ? 'camera.mp4' : 'microphone.m4a'),
    'talk.route': ({ mode }) => ({ mode }),
    'camera.live': ({ on, position }) => { camera().position = String(position || 'back'); return { on } },
    'camera.snapshot': async ({ position }) => { camera().position = String(position || 'back'); return transfer(await camera().jpeg(), 'camera.jpg') },
    'camera.record': ({ on }) => { recording.camera = !!on; return { recording: !!on } },
    'media.browse': async ({ cursor }) => {
      const page = await getJSON<{ items: { id: string; name: string; type: string; deletable?: boolean }[]; next: number | null }>(`/v1/media?type=all&limit=24&cursor=${Number(cursor) || 0}`)
      return { items: page.items.map(({ id, name, type, deletable }) => ({ id, name, type, deletable })), next: page.next }
    },
    'media.preview': async ({ id }) => transfer(await rasterize(`/v1/media_preview?id=${encodeURIComponent(String(id))}`, 1024), 'preview.png'),
    'media.original': async ({ id }) => transfer(await rasterize(`/v1/media_preview?id=${encodeURIComponent(String(id))}`, 1600), `${String(id)}.png`),
    'media.delete': ({ id }) => post(`/v1/media_delete?id=${encodeURIComponent(String(id))}`, {}),
    'files.list': async ({ path }) => {
      const listing = await getJSON<{ entries?: { name: string; dir: boolean; size: number }[]; error?: string }>(`/v1/ls?path=${encodeURIComponent(exchange(String(path || '')))}`)
      if (listing.error) throw new Error(listing.error)
      return { items: (listing.entries || []).map((entry) => ({ name: entry.name, directory: entry.dir, size: entry.size })) }
    },
    'files.preview': async ({ path }) => transfer(await pull(exchange(String(path))), String(path).split('/').pop() || 'file'),
    'files.open': async ({ path }) => transfer(await pull(exchange(String(path))), String(path).split('/').pop() || 'file'),
    'files.upload.begin': ({ path }) => { upload = { path: String(path), parts: [] }; return { accepted: true } },
    'files.upload.chunk': ({ data }) => { upload?.parts.push(fromBase64(String(data))); return { accepted: true } },
    'files.upload.commit': async () => {
      if (!upload) throw new Error('no_upload')
      const { path, parts } = upload
      upload = null
      await fetch(`/v1/push?path=${encodeURIComponent(exchange(path))}`, { method: 'POST', body: new Blob(parts.map((part) => part.slice())) })
      return { committed: true }
    },
    'files.upload.cancel': () => { upload = null; return { cancelled: true } },
    'files.delete': ({ path }) => post('/v1/rm', { path: exchange(String(path)) }),
    'system.inventory': async ({ kind }) => {
      const items = kind === 'tweaks'
        ? (await getJSON<{ tweaks: unknown[] }>('/v1/tweaks')).tweaks
        : (await getJSON<{ packages: { id: string; name: string; version: string }[] }>('/v1/packages')).packages.map(({ id, name, version }) => ({ id, name, version }))
      return { items, next: null, total: items.length }
    },
    'system.package_download': ({ name }) => transfer(encoder.encode(`fixture library ${String(name)}`), `${String(name) || 'tweak'}.dylib`),
    'system.tweak_toggle': ({ name, enabled }) => ({ name, enabled }),
    'system.package_remove': ({ id }) => ({ removed: id }),
    'system.respring': () => { screen.flash('Respring'); return { restarting: true } },
    'terminal.open': () => { terminalOut = []; shell = new FakeShell((text) => terminalOut.push(text)); return { opened: true } },
    'terminal.read': async () => {
      if (!terminalOut.length) await new Promise((resolve) => setTimeout(resolve, 60))
      const text = terminalOut.join('')
      terminalOut = []
      return { data: toBase64(encoder.encode(text)), eof: false }
    },
    'terminal.write': ({ data }) => { const bytes = fromBase64(String(data)); shell?.input(decoder.decode(bytes)); return { written: bytes.length } },
    'terminal.resize': ({ cols, rows }) => ({ cols, rows }),
    'terminal.close': () => { shell = null; return { closed: true } },
    'transfer.read': ({ transfer: id, offset }) => {
      const entry = transfers.get(String(id))
      if (!entry) throw new Error('not_found')
      const start = Number(offset) || 0
      const chunk = entry.bytes.subarray(start, start + 24576)
      return { data: toBase64(chunk), offset: start, eof: start + chunk.length >= entry.bytes.length }
    },
    'transfer.close': ({ transfer: id }) => { transfers.delete(String(id)); return { closed: true } },
  }
  channel.onmessage = async (event) => {
    let id = 0
    try {
      const message = JSON.parse(String(event.data)) as { id: number; op: string; args?: Record<string, unknown> }
      id = message.id
      const operation = operations[message.op]
      if (!operation) throw new Error('unknown_operation')
      const result = await operation(message.args ?? {})
      if (channel.readyState === 'open') channel.send(JSON.stringify({ id, result }))
    } catch (error) {
      if (channel.readyState === 'open') channel.send(JSON.stringify({ id, error: error instanceof Error ? error.message.replaceAll(' ', '_') : 'failed' }))
    }
  }
}

/* --------------------------- Simulated link ------------------------------ */

// `?net=degraded` makes the controller's WebRTC stats read like a slow,
// stuttering path (a long round trip, a freeze every few seconds) so the
// connection indicator's degraded state can be seen. Loopback itself is
// always fast; only the reported numbers change.
if (new URLSearchParams(location.search).get('net') === 'degraded') {
  const realGetStats = RTCPeerConnection.prototype.getStats
  const started = performance.now()
  RTCPeerConnection.prototype.getStats = async function (this: RTCPeerConnection, ...args: [MediaStreamTrack?]) {
    const report = await realGetStats.apply(this, args)
    const patched = new Map<string, unknown>()
    report.forEach((value: Record<string, unknown>, key: string) => {
      const entry = { ...value }
      if (entry.type === 'candidate-pair') entry.currentRoundTripTime = 0.16 + Math.random() * 0.03
      if (entry.type === 'inbound-rtp' && entry.kind === 'video') {
        entry.freezeCount = Math.floor((performance.now() - started) / 6000)
        entry.totalFreezesDuration = Number(entry.freezeCount) * 0.4
      }
      patched.set(key, entry)
    })
    return patched as unknown as RTCStatsReport
  }
}

/* -------------------------------- Routing -------------------------------- */

function route(url: URL): Handler | null {
  if (url.host !== location.host) return null
  const media = url.searchParams.get('media')
  const kind = media === 'camera' ? 'camera' : media === 'operations' ? 'operations' : 'screen'
  if (url.pathname === '/ws/signal') return peer(kind, false)
  if (url.pathname.startsWith('/signal/devices/') || url.pathname === '/api/guest/signal') return peer(kind, true)
  if (url.pathname === '/ws/term' || url.pathname.startsWith('/term/devices/')) return shellSocket()
  return null
}

const RealWebSocket = window.WebSocket
window.WebSocket = new Proxy(RealWebSocket, {
  construct(target, args: [string | URL, (string | string[])?], newTarget) {
    const url = new URL(String(args[0]), location.href)
    const handler = route(url)
    return handler ? (new FakeSocket(url, handler) as unknown as WebSocket) : Reflect.construct(target, args, newTarget)
  },
})

export {}
