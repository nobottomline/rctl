import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type PointerEvent,
} from "react"
import { useTheme } from "@/components/theme-provider"
import { cn } from "@/lib/utils"

/*
 * The relay field: the relay at the center, each enrolled device a node on
 * a tilted orbit. The orbit and the color say how the device stands with
 * the relay, by the console's one definition (lib/online):
 *
 *   green, inner ring    online, nothing needed
 *   ember, middle ring   needs attention (waiting for approval, a protocol
 *                        this relay cannot speak, an update ready)
 *   dim, outer ring      offline
 *
 * Only connected devices have a link to the center (dashed while they need
 * attention). A soft pulse travels along a link while someone is in a
 * session on that device. At most 16 nodes are drawn; the rest are counted.
 *
 * Raw WebGL1, no library. The canvas is transparent over the card, renders
 * below device resolution, caps at ~30 fps, pauses offscreen or hidden,
 * draws one still frame for reduced motion, and falls back to a static SVG
 * of the same layout when WebGL is missing or effects are off.
 */

export type FieldState = "online" | "attention" | "offline"

export type FieldNode = {
  id: string
  name: string
  state: FieldState
  /** Connected to the relay now (an attention node may be either). */
  linked: boolean
  /** Someone is in a session on this device right now. */
  live: boolean
}

export const MAX_NODES = 16
/** Up to this many nodes every name shows; past it, only the ones that matter. */
const ALL_LABELS_UP_TO = 8
/** Radii of the three orbits as a share of the field's radius. */
const RINGS = [0.42, 0.7, 0.98]
/** Each orbit's slow drift, radians per second; alternating directions. */
const DRIFT = [0.028, -0.018, 0.012]
const PHASE = [-1.15, 0.7, 2.2]
const RING_OF: Record<FieldState, number> = {
  online: 0,
  attention: 1,
  offline: 2,
}
/** The shader's node kinds: 0 online, 1 attention and linked, 2 offline, 3 attention and unlinked. */
const kindOf = (n: FieldNode) =>
  n.state === "online" ? 0 : n.state === "offline" ? 2 : n.linked ? 1 : 3

function hash(text: string): number {
  let h = 2166136261
  for (let i = 0; i < text.length; i++) {
    h ^= text.charCodeAt(i)
    h = Math.imul(h, 16777619)
  }
  return (h >>> 0) / 4294967295
}

type Geometry = { cx: number; cy: number; radius: number; tilt: number; reserve: number }

/** Where the relay sits and how wide the orbits are, in CSS pixels. */
function geometry(w: number, h: number, stacked: boolean, reserve: number): Geometry {
  if (stacked)
    return { cx: w * 0.5, cy: h * 0.5, radius: Math.min(w * 0.45, h * 1.02), tilt: 0.46, reserve: 0 }
  // Centred in the room right of the words, with space for names around it.
  const room = Math.max(0, w - reserve)
  return { cx: reserve + room / 2, cy: h * 0.5, radius: Math.min(room * 0.42, h * 1.04), tilt: 0.4, reserve }
}

/** Below this radius the orbits are too tight for every name to fit. */
const ROOMY_RADIUS = 250

type Placed = { x: number; y: number; depth: number }

type LabelItem = { id: string; x: number; y: number; w: number; h: number }

/**
 * Where each name goes: beside its node on the side away from the relay
 * (above it on a narrow field), kept inside the edges, and moved to the
 * next free spot (the other side, a line up, a line down) when it would
 * cover a name already placed. Runs per frame; at most 16 names.
 */
function layoutLabels(items: LabelItem[], g: Geometry, width: number, height: number, stacked: boolean) {
  const placed: { l: number; t: number; r: number; b: number }[] = []
  const out = new Map<string, string>()
  const clampX = (l: number, w: number) => Math.min(Math.max(l, 4), width - w - 4)
  const clampY = (t: number, h: number) => Math.min(Math.max(t, 4), height - h - 4)
  for (const it of items) {
    const candidates: [number, number][] = []
    if (stacked) {
      const l = clampX(it.x - it.w / 2, it.w)
      candidates.push([l, it.y - 12 - it.h], [l, it.y + 12], [l, it.y - 16 - 2 * it.h])
    } else {
      let left = it.x < g.cx
      if (left && it.x < g.reserve + it.w + 24) left = false
      if (!left && it.x > width - it.w - 24) left = true
      const side = (onLeft: boolean) => (onLeft ? it.x - 14 - it.w : it.x + 14)
      const mid = it.y - it.h / 2
      candidates.push(
        [side(left), mid],
        [side(!left), mid],
        [side(left), mid - it.h - 4],
        [side(left), mid + it.h + 4]
      )
    }
    let choice = candidates[0]
    for (const c of candidates) {
      const l = clampX(c[0], it.w)
      const t = clampY(c[1], it.h)
      const free = placed.every((p) => l > p.r + 4 || l + it.w < p.l - 4 || t > p.b + 2 || t + it.h < p.t - 2)
      if (free) {
        choice = [l, t]
        break
      }
    }
    const l = Math.round(clampX(choice[0], it.w))
    const t = Math.round(clampY(choice[1], it.h))
    placed.push({ l, t, r: l + it.w, b: t + it.h })
    out.set(it.id, `translate3d(${l}px, ${t}px, 0)`)
  }
  return out
}

/** A name's size before it is measured (the static field draws without measuring). */
const guessSize = (name: string) => ({ w: Math.min(176, name.length * 6.6 + 22), h: 22 })

/** Every node's place at time `t` (seconds). Stable for a given set. */
function place(nodes: FieldNode[], g: Geometry, t: number): Map<string, Placed> {
  const byRing: FieldNode[][] = [[], [], []]
  for (const n of nodes) byRing[RING_OF[n.state]].push(n)
  const out = new Map<string, Placed>()
  byRing.forEach((ring, k) => {
    // Order by a hash of the id, so a device keeps its neighbours from
    // poll to poll and the ring only re-spaces when the set changes.
    const sorted = [...ring].sort((a, b) => hash(a.id) - hash(b.id))
    const rx = g.radius * RINGS[k]
    const ry = rx * g.tilt
    sorted.forEach((n, i) => {
      const a = PHASE[k] + DRIFT[k] * t + (i * Math.PI * 2) / Math.max(1, sorted.length)
      const s = Math.sin(a)
      out.set(n.id, { x: g.cx + Math.cos(a) * rx, y: g.cy + s * ry, depth: (s + 1) / 2 })
    })
  })
  return out
}

const VERTEX = `
attribute vec2 p;
void main() { gl_Position = vec4(p, 0.0, 1.0); }
`

const FRAGMENT = `
#ifdef GL_FRAGMENT_PRECISION_HIGH
precision highp float;
#else
precision mediump float;
#endif
uniform float uPx;
uniform float uTime;
uniform vec2 uCenter;
uniform float uRadius;
uniform float uTilt;
uniform vec3 uInk;
uniform vec3 uOnline;
uniform vec3 uEmber;
uniform float uDark;
uniform vec4 uNode[${MAX_NODES}];
uniform vec4 uMeta[${MAX_NODES}];
uniform int uCount;
uniform vec2 uRes;

void over(inout vec4 acc, vec3 c, float a) {
  a = clamp(a, 0.0, 1.0);
  acc = vec4(c * a, a) + acc * (1.0 - a);
}

float segment(vec2 p, vec2 a, vec2 b, out float h) {
  vec2 pa = p - a, ba = b - a;
  h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-4), 0.0, 1.0);
  return length(pa - ba * h);
}

float ellipse(vec2 d, float rx, float ry) {
  vec2 q = d / vec2(rx, ry);
  float l = max(length(q), 1e-4);
  float g = length(q / vec2(rx, ry)) / l;
  return abs(l - 1.0) / max(g, 1e-6);
}

void main() {
  vec2 p = gl_FragCoord.xy;
  vec2 d = p - uCenter;
  vec4 acc = vec4(0.0);
  float px = uPx;

  // A faint haze around the relay, fading before the card's edges.
  float haze = exp(-length(d / vec2(1.0, uTilt * 1.6)) / (uRadius * 0.42));
  vec2 toEdge = min(p, uRes - p);
  float edge = smoothstep(0.0, 0.3 * min(uRes.x, uRes.y), min(toEdge.x, toEdge.y));
  over(acc, uInk, haze * edge * mix(0.035, 0.06, uDark));

  // Orbits: hairlines, the far half fainter, as if the plane were tilted.
  float front = smoothstep(uRadius * 0.12, -uRadius * 0.12, d.y);
  for (int k = 0; k < 3; k++) {
    float r = uRadius * (k == 0 ? ${RINGS[0]} : (k == 1 ? ${RINGS[1]} : ${RINGS[2]}));
    float e = ellipse(d, r, r * uTilt);
    float line = 1.0 - smoothstep(0.35 * px, 1.25 * px, e);
    over(acc, uInk, line * mix(0.07, 0.12, front) * mix(1.0, 1.25, uDark));
  }

  // The relay's heartbeat: a ripple leaving the center every few seconds.
  float beat = fract(uTime / 4.2);
  float rr = mix(12.0 * px, uRadius * ${RINGS[0]}, beat);
  float re = ellipse(d, rr, rr * uTilt);
  over(acc, uOnline, (1.0 - smoothstep(0.0, 2.2 * px, re)) * pow(1.0 - beat, 2.0) * 0.28);

  for (int i = 0; i < ${MAX_NODES}; i++) {
    if (i >= uCount) break;
    vec4 n = uNode[i];
    vec4 m = uMeta[i];
    float kind = n.w;
    float hover = m.x;
    float live = m.y;
    float shown = m.z;
    // Only connected devices are linked: online solid, attention dashed.
    if (kind > 1.5) continue;
    float h;
    float s = segment(p, uCenter, n.xy, h);
    float along = h * length(n.xy - uCenter);
    float dash = kind > 0.5 ? step(0.45, fract(along / (7.0 * px))) : 1.0;
    float ends = smoothstep(14.0 * px, 22.0 * px, along) * smoothstep(0.0, 10.0 * px, length(p - n.xy) - 4.0 * px);
    float link = (1.0 - smoothstep(0.3 * px, 1.2 * px, s)) * dash * ends * shown;
    vec3 linkColor = kind > 0.5 ? uEmber : mix(uInk, uOnline, 0.4 + 0.6 * max(live, hover));
    over(acc, linkColor, link * (0.16 + 0.3 * hover + 0.45 * live));
    // A session: a pulse travelling from the device to the relay.
    if (live > 0.01) {
      float t = fract(uTime * 0.32 + m.w);
      float e = t * t * (3.0 - 2.0 * t);
      vec2 at = mix(n.xy, uCenter, e);
      float g = exp(-pow(length(p - at) / (4.5 * px), 2.0));
      float fade = sin(3.14159 * t);
      over(acc, uOnline, g * fade * live * 0.9 * ends);
    }
  }

  for (int i = 0; i < ${MAX_NODES}; i++) {
    if (i >= uCount) break;
    vec4 n = uNode[i];
    vec4 m = uMeta[i];
    float kind = n.w;
    float hover = m.x;
    float shown = m.z;
    float r = 5.0 * px * n.z * mix(0.4, 1.0, shown) * (1.0 + 0.18 * hover);
    float dist = length(p - n.xy);
    bool online = kind < 0.5;
    bool offline = kind > 1.5 && kind < 2.5;
    bool hollow = kind > 1.5;
    vec3 c = online ? uOnline : (offline ? uInk : uEmber);
    float breathe = 0.85 + 0.15 * sin(uTime * 1.3 + m.w * 6.2831);
    if (online) {
      float halo = exp(-pow(dist / (r * 3.4), 2.0));
      over(acc, c, halo * (0.26 + 0.25 * hover) * breathe * mix(1.0, 1.35, uDark) * shown);
    } else if (!offline) {
      float halo = exp(-pow(dist / (r * 3.0), 2.0));
      over(acc, c, halo * (kind > 2.5 ? 0.14 : 0.26) * breathe * shown);
    }
    float core = 1.0 - smoothstep(r - 0.8 * px, r + 0.4 * px, dist);
    if (hollow) {
      // Not connected: a ring, ink when offline, ember when it also needs attention.
      float ring = 1.0 - smoothstep(0.5 * px, 1.3 * px, abs(dist - r));
      over(acc, c, core * (offline ? 0.07 + 0.08 * hover : 0.16) * shown);
      over(acc, c, ring * (offline ? 0.32 + 0.4 * hover : 0.8) * shown * mix(0.75, 1.0, n.z));
    } else {
      over(acc, c, core * shown);
      float spec = 1.0 - smoothstep(0.0, r * 0.55, length(p - n.xy - vec2(-0.3, 0.3) * r));
      over(acc, vec3(1.0), spec * 0.32 * shown);
    }
    // The picked-out device: a ring around it.
    float sel = 1.0 - smoothstep(0.5 * px, 1.4 * px, abs(dist - r * 2.3));
    over(acc, offline ? uInk : c, sel * hover * 0.7);
  }

  // The relay itself.
  float cd = length(d);
  float cr = 8.0 * px;
  over(acc, uInk, exp(-pow(cd / (cr * 2.6), 2.0)) * mix(0.12, 0.2, uDark));
  over(acc, uInk, 1.0 - smoothstep(cr - 0.8 * px, cr + 0.4 * px, cd));
  over(acc, uOnline, 1.0 - smoothstep(2.6 * px, 3.6 * px, cd));

  gl_FragColor = acc;
}
`

/**
 * Ember: the theme's accent, or its warning color where the accent is the
 * ink itself (the monochrome themes), so attention never reads as offline.
 */
export function emberOf(t: { accent: string; text: string; warning: string }): string {
  return t.accent.toLowerCase() === t.text.toLowerCase() ? t.warning : t.accent
}

function rgb(hex: string): [number, number, number] {
  const n = Number.parseInt(hex.slice(1), 16)
  return [((n >> 16) & 255) / 255, ((n >> 8) & 255) / 255, (n & 255) / 255]
}

const DESKTOP_MAX_PIXELS = 760_000
const MOBILE_MAX_PIXELS = 260_000

type Anim = { x: number; y: number; depth: number; hover: number; shown: number; live: number }

export function RelayField({
  nodes,
  highlight,
  onHighlight,
  onOpen,
  stacked,
  reserve,
  className,
  label,
}: {
  nodes: FieldNode[]
  /** The device to pick out (a hovered row or node). */
  highlight: string | null
  onHighlight?: (id: string | null) => void
  onOpen?: (id: string) => void
  /** Relay in the middle (phones), rather than right of the text. */
  stacked: boolean
  /** Side by side: how many CSS pixels on the left stay clear for the words, by the field's width. */
  reserve?: (width: number) => number
  className?: string
  /** What the field shows, in words. */
  label: string
}) {
  const box = useRef<HTMLDivElement>(null)
  const canvas = useRef<HTMLCanvasElement>(null)
  const labels = useRef(new Map<string, HTMLSpanElement>())
  /** Where the loop last drew each node, in CSS pixels, for hit-testing. */
  const drawn = useRef(new Map<string, { x: number; y: number }>())
  const [size, setSize] = useState<{ w: number; h: number } | null>(null)
  const [glFailed, setGlFailed] = useState(false)
  const { active, effects } = useTheme()
  const tokens = active.tokens
  const dark = active.kind === "dark"

  const shown = useMemo(() => nodes.slice(0, MAX_NODES), [nodes])
  const geo = size ? geometry(size.w, size.h, stacked, reserve ? reserve(size.w) : 0) : null

  // The latest props, read by the frame loop without restarting it.
  const live = useRef({ nodes: shown, highlight, geo, stacked })
  const palette = useRef({ tokens, dark })
  const redraw = useRef<() => void>(() => {})

  useLayoutEffect(() => {
    const el = box.current
    if (!el) return
    const measure = () => {
      const r = el.getBoundingClientRect()
      setSize((s) =>
        s && Math.abs(s.w - r.width) < 0.5 && Math.abs(s.h - r.height) < 0.5
          ? s
          : { w: r.width, h: r.height }
      )
    }
    measure()
    const observer = new ResizeObserver(measure)
    observer.observe(el)
    return () => observer.disconnect()
  }, [])

  const useGL = effects && !glFailed

  useEffect(() => {
    const el = canvas.current
    if (!el || !useGL) return
    let disposed = false
    let cleanup: (() => void) | null = null

    const init = (): (() => void) | null => {
      const gl = el.getContext("webgl", {
        antialias: false,
        alpha: true,
        premultipliedAlpha: true,
        powerPreference: "low-power",
      })
      if (!gl || gl.isContextLost()) return null
      const compile = (type: number, source: string) => {
        const shader = gl.createShader(type)!
        gl.shaderSource(shader, source)
        gl.compileShader(shader)
        return shader
      }
      const vs = compile(gl.VERTEX_SHADER, VERTEX)
      const fs = compile(gl.FRAGMENT_SHADER, FRAGMENT)
      const program = gl.createProgram()!
      gl.attachShader(program, vs)
      gl.attachShader(program, fs)
      gl.linkProgram(program)
      if (!gl.getProgramParameter(program, gl.LINK_STATUS)) {
        gl.deleteProgram(program)
        gl.deleteShader(vs)
        gl.deleteShader(fs)
        return null
      }
      gl.useProgram(program)
      const buffer = gl.createBuffer()
      gl.bindBuffer(gl.ARRAY_BUFFER, buffer)
      gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1, -1, 1, -1, -1, 1, 1, 1]), gl.STATIC_DRAW)
      const loc = gl.getAttribLocation(program, "p")
      gl.enableVertexAttribArray(loc)
      gl.vertexAttribPointer(loc, 2, gl.FLOAT, false, 0, 0)
      gl.clearColor(0, 0, 0, 0)
      const u = (name: string) => gl.getUniformLocation(program, name)
      const U = {
        px: u("uPx"),
        time: u("uTime"),
        center: u("uCenter"),
        radius: u("uRadius"),
        tilt: u("uTilt"),
        ink: u("uInk"),
        online: u("uOnline"),
        ember: u("uEmber"),
        dark: u("uDark"),
        node: u("uNode[0]"),
        meta: u("uMeta[0]"),
        count: u("uCount"),
        res: u("uRes"),
      }
      const nodeData = new Float32Array(MAX_NODES * 4)
      const measured = new WeakMap<HTMLElement, { w: number; h: number }>()
      const metaData = new Float32Array(MAX_NODES * 4)
      const anim = new Map<string, Anim>()

      const still = window.matchMedia("(prefers-reduced-motion: reduce)").matches
      const mobile = () => window.innerWidth < 768 || window.matchMedia("(pointer: coarse)").matches
      let scale = 1
      let cssW = 0
      let cssH = 0
      const resize = () => {
        const r = el.getBoundingClientRect()
        cssW = r.width
        cssH = r.height
        let k = Math.min(window.devicePixelRatio || 1, 2) * 0.75
        const max = mobile() ? MOBILE_MAX_PIXELS : DESKTOP_MAX_PIXELS
        const over = Math.sqrt((cssW * k * cssH * k) / max)
        if (over > 1) k /= over
        const w = Math.max(1, Math.round(cssW * k))
        const h = Math.max(1, Math.round(cssH * k))
        if (el.width !== w || el.height !== h) {
          el.width = w
          el.height = h
          gl.viewport(0, 0, w, h)
        }
        scale = w / Math.max(1, cssW)
      }

      const offset = 20 + Math.random() * 10
      let lastTime = offset
      const frame = (seconds: number, ease: number) => {
        const { nodes: list, highlight: hi, geo: g } = live.current
        if (!g || !cssW) return
        const { tokens: t, dark: isDark } = palette.current
        const target = place(list, g, still ? 0 : seconds - offset)
        let i = 0
        for (const n of list) {
          const to = target.get(n.id)!
          let a = anim.get(n.id)
          if (!a) {
            a = { ...to, hover: 0, shown: still ? 1 : 0, live: n.live ? 1 : 0 }
            anim.set(n.id, a)
          }
          a.x += (to.x - a.x) * ease
          a.y += (to.y - a.y) * ease
          a.depth += (to.depth - a.depth) * ease
          a.hover += ((hi === n.id ? 1 : 0) - a.hover) * Math.min(1, ease * 1.6)
          a.shown += (1 - a.shown) * ease
          a.live += ((n.live ? 1 : 0) - a.live) * ease
          nodeData.set([a.x * scale, (cssH - a.y) * scale, 0.82 + 0.3 * a.depth, kindOf(n)], i * 4)
          metaData.set([a.hover, a.live, a.shown, hash(n.id)], i * 4)
          drawn.current.set(n.id, { x: a.x, y: a.y })
          i++
        }
        // Names, placed together so none covers another.
        const items: LabelItem[] = []
        for (const n of list) {
          const tag = labels.current.get(n.id)
          const at = anim.get(n.id)
          if (!tag || !at) continue
          let size = measured.get(tag)
          if (!size) {
            size = { w: tag.offsetWidth, h: tag.offsetHeight }
            measured.set(tag, size)
          }
          items.push({ id: n.id, x: at.x, y: at.y, ...size })
        }
        for (const [id, transform] of layoutLabels(items, g, cssW, cssH, live.current.stacked))
          labels.current.get(id)!.style.transform = transform
        for (const id of anim.keys())
          if (!target.has(id)) {
            anim.delete(id)
            drawn.current.delete(id)
          }

        gl.uniform1f(U.px, scale)
        gl.uniform2f(U.res, el.width, el.height)
        gl.uniform1f(U.time, seconds)
        gl.uniform2f(U.center, g.cx * scale, (cssH - g.cy) * scale)
        gl.uniform1f(U.radius, g.radius * scale)
        gl.uniform1f(U.tilt, g.tilt)
        gl.uniform3fv(U.ink, rgb(t.text))
        gl.uniform3fv(U.online, rgb(t.positive))
        gl.uniform3fv(U.ember, rgb(emberOf(t)))
        gl.uniform1f(U.dark, isDark ? 1 : 0)
        gl.uniform4fv(U.node, nodeData)
        gl.uniform4fv(U.meta, metaData)
        gl.uniform1i(U.count, i)
        gl.clear(gl.COLOR_BUFFER_BIT)
        gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4)
      }

      let raf = 0
      let last = 0
      let visible = true
      const loop = (now: number) => {
        raf = 0
        if (!visible || document.hidden) return
        raf = requestAnimationFrame(loop)
        const minMs = mobile() ? 40 : 33
        if (now - last < minMs) return
        last = now
        lastTime = offset + now / 1000
        frame(lastTime, 0.16)
      }
      const start = () => {
        if (still) return frame(lastTime, 1)
        if (!raf && visible && !document.hidden) raf = requestAnimationFrame(loop)
      }
      redraw.current = () => {
        if (still || !raf) frame(lastTime, 1)
      }

      resize()
      frame(lastTime, 1)
      const ro = new ResizeObserver(() => {
        resize()
        frame(lastTime, 1)
      })
      ro.observe(el)
      const io = new IntersectionObserver(([entry]) => {
        visible = entry.isIntersecting
        start()
      })
      io.observe(el)
      const onVisibility = () => start()
      document.addEventListener("visibilitychange", onVisibility)
      const onLost = (event: Event) => {
        event.preventDefault()
        setGlFailed(true)
      }
      el.addEventListener("webglcontextlost", onLost)
      start()

      return () => {
        cancelAnimationFrame(raf)
        ro.disconnect()
        io.disconnect()
        document.removeEventListener("visibilitychange", onVisibility)
        el.removeEventListener("webglcontextlost", onLost)
        redraw.current = () => {}
        gl.deleteBuffer(buffer)
        gl.deleteProgram(program)
        gl.deleteShader(vs)
        gl.deleteShader(fs)
        gl.getExtension("WEBGL_lose_context")?.loseContext()
      }
    }

    // Past first paint, so compiling the shader never delays the page.
    const id = requestAnimationFrame(() => {
      if (disposed) return
      cleanup = init()
      if (!cleanup) setGlFailed(true)
    })
    return () => {
      disposed = true
      cancelAnimationFrame(id)
      cleanup?.()
    }
  }, [useGL])

  // A still frame (reduced motion, paused) follows data, hover and theme.
  useLayoutEffect(() => {
    live.current = { nodes: shown, highlight, geo, stacked }
    palette.current = { tokens, dark }
    redraw.current()
  })

  const nearest = useCallback(
    (event: { clientX: number; clientY: number }): string | null => {
      if (!geo || !box.current) return null
      const r = box.current.getBoundingClientRect()
      const x = event.clientX - r.left
      const y = event.clientY - r.top
      const at = place(shown, geo, 0)
      let best: string | null = null
      let bestD = 22
      for (const [id, rest] of at) {
        const p = (useGL && drawn.current.get(id)) || rest
        const d = Math.hypot(p.x - x, p.y - y)
        if (d < bestD) {
          best = id
          bestD = d
        }
      }
      return best
    },
    [geo, shown, useGL]
  )

  // Names: all of them while there are few; past that, the devices in a
  // session, the ones needing attention, and the one picked out.
  const roomy = !stacked && !!geo && geo.radius >= ROOMY_RADIUS
  const everyName = roomy && shown.length <= ALL_LABELS_UP_TO
  const tagged = shown.filter(
    (n) => everyName || n.live || n.id === highlight || (roomy && n.state === "attention")
  )
  const hidden = nodes.length - shown.length
  const still = geo ? place(shown, geo, 0) : null
  const staticTags = !useGL
  const staticPlaces =
    staticTags && still && geo && size
      ? layoutLabels(
          tagged.map((n) => ({ id: n.id, ...still.get(n.id)!, ...guessSize(n.name) })),
          geo,
          size.w,
          size.h,
          stacked
        )
      : null

  return (
    <div
      ref={box}
      role={label ? "img" : undefined}
      aria-label={label || undefined}
      aria-hidden={label ? undefined : true}
      className={cn("relative overflow-hidden select-none", className)}
      onPointerMove={
        onHighlight
          ? (e: PointerEvent<HTMLDivElement>) => {
              if (e.pointerType === "mouse") onHighlight(nearest(e))
            }
          : undefined
      }
      onPointerLeave={onHighlight ? () => onHighlight(null) : undefined}
      onClick={
        onOpen
          ? (e) => {
              const id = nearest(e)
              if (id) onOpen(id)
            }
          : undefined
      }
      style={{ cursor: highlight && onOpen ? "pointer" : undefined }}
    >
      {useGL ? (
        <canvas ref={canvas} aria-hidden className="pointer-events-none absolute inset-0 size-full" />
      ) : (
        geo &&
        size && <StaticField nodes={shown} geo={geo} size={size} highlight={highlight} />
      )}
      {tagged.map((n) => {
        return (
          <span
            key={n.id}
            ref={(el) => {
              if (el) labels.current.set(n.id, el)
              else labels.current.delete(n.id)
            }}
            aria-hidden
            data-picked={n.id === highlight ? "" : undefined}
            className="field-label pointer-events-none absolute top-0 left-0 flex max-w-[11rem] items-center gap-1.5 rounded-full px-2 py-0.5 text-[11.5px] font-medium whitespace-nowrap text-foreground"
            style={{ transform: staticPlaces?.get(n.id) ?? "translate3d(-999px,-999px,0)" }}
          >
            <span className="truncate">{n.name}</span>
            {n.live && <span className="shrink-0 text-positive">· live</span>}
          </span>
        )
      })}
      {hidden > 0 && (
        <span className="field-label pointer-events-none absolute right-4 bottom-4 rounded-full px-2 py-0.5 font-figure text-[11.5px] text-muted-foreground">
          +{hidden} more
        </span>
      )}
    </div>
  )
}

/** The same field, drawn once in SVG: no WebGL, or effects turned off. */
function StaticField({
  nodes,
  geo,
  size,
  highlight,
}: {
  nodes: FieldNode[]
  geo: Geometry
  size: { w: number; h: number }
  highlight: string | null
}) {
  const at = place(nodes, geo, 0)
  return (
    <svg aria-hidden className="absolute inset-0 size-full" viewBox={`0 0 ${size.w} ${size.h}`}>
      {RINGS.map((r) => (
        <ellipse
          key={r}
          cx={geo.cx}
          cy={geo.cy}
          rx={geo.radius * r}
          ry={geo.radius * r * geo.tilt}
          fill="none"
          className="stroke-foreground/10"
        />
      ))}
      {nodes.map((n) => {
        const p = at.get(n.id)!
        if (!n.linked || n.state === "offline") return null
        return (
          <line
            key={`l${n.id}`}
            x1={geo.cx}
            y1={geo.cy}
            x2={p.x}
            y2={p.y}
            strokeDasharray={n.state === "online" ? undefined : "4 4"}
            className={cn(
              n.state === "online" && (n.live ? "stroke-positive/60" : "stroke-foreground/18"),
              n.state === "attention" && "stroke-ember/50"
            )}
          />
        )
      })}
      {nodes.map((n) => {
        const p = at.get(n.id)!
        const r = 5 * (0.82 + 0.3 * p.depth)
        return (
          <g key={n.id}>
            {n.id === highlight && (
              <circle cx={p.x} cy={p.y} r={r * 2.3} fill="none" className="stroke-foreground/50" />
            )}
            <circle
              cx={p.x}
              cy={p.y}
              r={r}
              className={cn(
                n.state === "online" && "fill-positive",
                n.state === "attention" &&
                  (n.linked ? "fill-ember" : "fill-ember/15 stroke-ember"),
                n.state === "offline" && "fill-foreground/8 stroke-foreground/35"
              )}
            />
          </g>
        )
      })}
      <circle cx={geo.cx} cy={geo.cy} r={8} className="fill-foreground" />
      <circle cx={geo.cx} cy={geo.cy} r={3} className="fill-positive" />
    </svg>
  )
}
