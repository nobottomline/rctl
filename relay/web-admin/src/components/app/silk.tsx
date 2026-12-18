import { useEffect, useRef } from "react"
import { useTheme } from "@/components/theme-provider"
import { cn } from "@/lib/utils"

/*
 * Signature background: slow silk folds tinted with the theme accent. No
 * third-party shader code. It renders at reduced resolution, caps at
 * ~30 fps, pauses when offscreen or hidden, draws a single still frame for
 * reduced motion, and gives way to a still gradient when effects are off
 * or WebGL is missing.
 */

const VERTEX = `
attribute vec2 p;
void main() { gl_Position = vec4(p, 0.0, 1.0); }
`

const FRAGMENT = `
precision mediump float;
uniform vec2 uRes;
uniform float uTime;
uniform vec3 uBg;
uniform vec3 uA;
uniform vec3 uB;
uniform float uDark;
uniform float uStrength;

float hash(vec2 p) { return fract(sin(dot(p, vec2(127.1, 311.7))) * 43758.5453); }
float noise(vec2 p) {
  vec2 i = floor(p), f = fract(p);
  vec2 u = f * f * (3.0 - 2.0 * f);
  return mix(mix(hash(i), hash(i + vec2(1.0, 0.0)), u.x),
             mix(hash(i + vec2(0.0, 1.0)), hash(i + vec2(1.0, 1.0)), u.x), u.y);
}
float fbm(vec2 p) {
  float v = 0.0, a = 0.5;
  for (int i = 0; i < 4; i++) { v += a * noise(p); p = p * 2.03 + 11.7; a *= 0.5; }
  return v;
}

void main() {
  vec2 uv = gl_FragCoord.xy / uRes;
  vec2 p = vec2(uv.x * uRes.x / uRes.y, uv.y) * 1.35;
  float t = uTime * 0.035;
  vec2 q = vec2(fbm(p + vec2(t, -t * 0.6)), fbm(p + vec2(4.7, 1.9) - t * 0.8));
  float f = fbm(p + 2.4 * q + vec2(t * 0.4, t * 0.2));
  float folds = sin((p.x * 1.1 - p.y * 0.85 + 2.6 * f) * 3.1 + t * 3.0);
  float ridge = pow(smoothstep(0.35, 1.0, folds), 2.2);
  float body = smoothstep(0.25, 0.95, f);
  float glow = ridge * 0.75 + body * 0.22;
  vec3 col = mix(uBg, uA, min(glow * mix(0.32, 0.42, uDark) * uStrength, 1.0));
  col = mix(col, uB, min(pow(ridge, 6.0) * 0.18 * uStrength, 1.0));
  // Keep the text area calm: fade towards the left and the bottom edge.
  float fade = smoothstep(0.05, 0.95, uv.x) * smoothstep(0.0, 0.45, uv.y) * 0.85 + 0.15 * smoothstep(0.4, 1.0, uv.x);
  col = mix(uBg, col, clamp(fade, 0.0, 1.0));
  gl_FragColor = vec4(col, 1.0);
}
`

function rgb(hex: string): [number, number, number] {
  const n = Number.parseInt(hex.slice(1), 16)
  return [((n >> 16) & 255) / 255, ((n >> 8) & 255) / 255, (n & 255) / 255]
}

/** Themes whose silk folds in neutral ink rather than the accent. */
const NEUTRAL_BASES = new Set(["frost", "smoke"])
/** Ink folds read heavier than accent ones at the same mix. */
const NEUTRAL_STRENGTH = 0.28

/** Upper bound for the drawing buffer; soft gradients need few pixels. */
const DESKTOP_MAX_PIXELS = 520_000
const MOBILE_MAX_PIXELS = 140_000

function isMobileSilk(): boolean {
  return (
    window.innerWidth < 768 || window.matchMedia("(pointer: coarse)").matches
  )
}

type SilkGL = {
  gl: WebGLRenderingContext
  uBg: WebGLUniformLocation | null
  uA: WebGLUniformLocation | null
  uB: WebGLUniformLocation | null
  uDark: WebGLUniformLocation | null
  uStrength: WebGLUniformLocation | null
  redraw: () => void
}

export function Silk({
  className,
  strength = 1,
}: {
  className?: string
  /** How strongly the folds show over the background; 1 is the default. */
  strength?: number
}) {
  const canvas = useRef<HTMLCanvasElement>(null)
  const ctx = useRef<SilkGL | null>(null)
  const paletteMounted = useRef(false)
  const { active, effects } = useTheme()
  const colors = active.tokens
  // The glass themes (Frost, Smoke and themes built on them) fold in their
  // own neutral ink, so the page stays grey and the signal color stays on
  // the logo; the warm themes keep folds of their accent.
  const neutral = NEUTRAL_BASES.has(active.base)
  const tones = {
    bg: colors.background,
    a: neutral ? colors.text : colors.accent,
    b: colors.text,
    dark: active.kind === "dark",
    strength: neutral ? strength * NEUTRAL_STRENGTH : strength,
  }
  const palette = useRef(tones)

  // Context and loop: deferred past first paint so WebGL init and shader
  // compilation never block initial screen opening.
  useEffect(() => {
    const el = canvas.current
    if (!el || !effects) return

    let disposed = false
    let initRaf1 = 0
    let initRaf2 = 0
    let cleanupGL: (() => void) | null = null

    const initGL = (): (() => void) | null => {
      if (disposed) return null
      const gl = el.getContext("webgl", {
        antialias: false,
        alpha: false,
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
      gl.bufferData(
        gl.ARRAY_BUFFER,
        new Float32Array([-1, -1, 1, -1, -1, 1, 1, 1]),
        gl.STATIC_DRAW
      )
      const loc = gl.getAttribLocation(program, "p")
      gl.enableVertexAttribArray(loc)
      gl.vertexAttribPointer(loc, 2, gl.FLOAT, false, 0, 0)

      const u = (name: string) => gl.getUniformLocation(program, name)
      const uRes = u("uRes")
      const uTime = u("uTime")
      const state: SilkGL = {
        gl,
        uBg: u("uBg"),
        uA: u("uA"),
        uB: u("uB"),
        uDark: u("uDark"),
        uStrength: u("uStrength"),
        redraw: () => {},
      }
      const applyPalette = () => {
        const p = palette.current
        gl.uniform3fv(state.uBg, rgb(p.bg))
        gl.uniform3fv(state.uA, rgb(p.a))
        gl.uniform3fv(state.uB, rgb(p.b))
        gl.uniform1f(state.uDark, p.dark ? 1 : 0)
        gl.uniform1f(state.uStrength, p.strength)
      }
      applyPalette()

      // React may run this effect twice on one canvas (StrictMode, a quick
      // remount): the canvas keeps its size, but the new program starts with
      // uRes at zero, which would flatten the folds into one flat tint.
      let sized = false
      let mobile = isMobileSilk()
      const resize = (cssW?: number, cssH?: number): boolean => {
        mobile = isMobileSilk()
        const dpr = Math.min(window.devicePixelRatio || 1, 2) * 0.5
        const maxPixels = mobile ? MOBILE_MAX_PIXELS : DESKTOP_MAX_PIXELS
        let w = Math.max(1, (cssW ?? el.clientWidth) * dpr)
        let h = Math.max(1, (cssH ?? el.clientHeight) * dpr)
        const over = Math.sqrt((w * h) / maxPixels)
        if (over > 1) {
          w /= over
          h /= over
        }
        w = Math.round(w)
        h = Math.round(h)
        if (!sized || el.width !== w || el.height !== h) {
          sized = true
          el.width = w
          el.height = h
          gl.viewport(0, 0, w, h)
          gl.uniform2f(uRes, w, h)
          return true
        }
        return false
      }

      const still = window.matchMedia(
        "(prefers-reduced-motion: reduce)"
      ).matches
      const offset = 37 + Math.random() * 20
      let frame = 0
      let last = 0
      let visible = true
      let lastTime = offset
      const draw = (seconds: number) => {
        if (!sized) return
        gl.uniform1f(uTime, seconds)
        gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4)
      }
      const loop = (now: number) => {
        frame = 0
        if (!visible || document.hidden) return
        frame = requestAnimationFrame(loop)
        const minFrameMs = mobile ? 50 : 33
        if (now - last < minFrameMs) return
        last = now
        lastTime = offset + now / 1000
        draw(lastTime)
      }
      const start = () => {
        if (still) return draw(lastTime)
        if (!frame && visible && !document.hidden)
          frame = requestAnimationFrame(loop)
      }
      state.redraw = () => {
        applyPalette()
        draw(lastTime)
      }
      ctx.current = state

      resize()
      const resizeObserver = new ResizeObserver((entries) => {
        const entry = entries[0]
        const rect = entry?.contentRect
        if (resize(rect?.width, rect?.height)) draw(lastTime)
      })
      resizeObserver.observe(el)

      const observer = new IntersectionObserver(([entry]) => {
        visible = entry.isIntersecting
        start()
      })
      observer.observe(el)
      const onVisibility = () => start()
      document.addEventListener("visibilitychange", onVisibility)
      draw(lastTime)
      start()

      return () => {
        cancelAnimationFrame(frame)
        resizeObserver.disconnect()
        observer.disconnect()
        document.removeEventListener("visibilitychange", onVisibility)
        ctx.current = null
        gl.deleteBuffer(buffer)
        gl.deleteProgram(program)
        gl.deleteShader(vs)
        gl.deleteShader(fs)
        gl.getExtension("WEBGL_lose_context")?.loseContext()
      }
    }

    initRaf1 = requestAnimationFrame(() => {
      initRaf1 = 0
      if (disposed) return
      initRaf2 = requestAnimationFrame(() => {
        initRaf2 = 0
        if (disposed) return
        cleanupGL = initGL()
      })
    })

    return () => {
      disposed = true
      if (initRaf1) cancelAnimationFrame(initRaf1)
      if (initRaf2) cancelAnimationFrame(initRaf2)
      cleanupGL?.()
    }
  }, [effects])

  // Palette changes update uniforms in place; the context is kept.
  useEffect(() => {
    palette.current = {
      bg: tones.bg,
      a: tones.a,
      b: tones.b,
      dark: tones.dark,
      strength: tones.strength,
    }
    if (!paletteMounted.current) {
      paletteMounted.current = true
      return
    }
    ctx.current?.redraw()
  }, [tones.bg, tones.a, tones.b, tones.dark, tones.strength])

  // A still gradient underneath: what shows with effects off, without
  // WebGL, and for the moment before the first frame.
  return (
    <>
      <div aria-hidden className={cn("silk-still pointer-events-none absolute inset-0", className)} />
      {effects && (
        <canvas
          ref={canvas}
          aria-hidden
          className={cn("pointer-events-none absolute inset-0 size-full", className)}
        />
      )}
    </>
  )
}
