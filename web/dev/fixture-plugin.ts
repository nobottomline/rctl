// Dev-only Vite plugin behind `npm run dev:fixtures`: it stands in for both
// servers that host the control page. It injects the same window globals the
// relay injects (owner relay page, guest page) and answers the device HTTP API
// with invented state from fixture-data.ts. The browser half (fixture-device.ts)
// plays the device's WebRTC peer, DataChannels and terminal. Loaded only by
// vite.config.ts in `--mode fixtures`; `vite build` never sees this file.
import { readFileSync } from 'node:fs'
import type { IncomingMessage, ServerResponse } from 'node:http'
import type { Plugin } from 'vite'
import * as data from './fixture-data'

type Device = 'ipad' | 'iphone'
type Entry = 'lan' | 'relay' | 'guest'
type Params = { device: Device; orient: number; entry: Entry; perms: string; label: string; fail: Set<string>; compat: boolean }

const DEVICE_ID = 'fixture-tablet'
const root = new URL('../../', import.meta.url)
const productVersion = readFileSync(new URL('control', root), 'utf8').match(/^Version:\s*(\S+)/m)?.[1] || 'dev'
const protocolVersion = JSON.parse(readFileSync(new URL('protocol/version.json', root), 'utf8')) as { major: number; minor: number }
const permissionIds = (JSON.parse(readFileSync(new URL('protocol/guest-permissions.json', root), 'utf8')) as { permissions: { id: string }[] })
  .permissions.map((permission) => permission.id)

const GUEST_PRESETS: Record<string, string[]> = {
  full: permissionIds,
  view: ['screen.view'],
  control: ['screen.view', 'input.touch', 'input.keyboard', 'input.button.home', 'input.button.lock', 'input.button.volume', 'input.button.system_ui', 'audio.playback.listen'],
  tools: permissionIds.filter((id) => id !== 'screen.view' && !id.startsWith('input.')),
}

function params(url: URL): Params {
  const device: Device = url.searchParams.get('device') === 'iphone' ? 'iphone' : 'ipad'
  const orientParam = url.searchParams.get('orient')
  const landscape = orientParam ? orientParam === 'landscape' : device === 'ipad'
  const entry: Entry = url.pathname.startsWith('/guest/') ? 'guest' : url.pathname.startsWith('/control/devices/') ? 'relay' : 'lan'
  return {
    device,
    orient: landscape ? 3 : 1,
    entry,
    perms: GUEST_PRESETS[url.searchParams.get('perms') || ''] ? url.searchParams.get('perms')! : 'full',
    label: (url.searchParams.get('label') || 'Design review').slice(0, 120),
    fail: new Set((url.searchParams.get('fail') || '').split(',').filter(Boolean)),
    compat: url.searchParams.has('compat'),
  }
}

// API requests carry the page URL as their Referer, so per-page fixture
// options (device, orientation, simulated failures) reach the handlers.
function pageParams(req: IncomingMessage): Params {
  try { return params(new URL(req.headers.referer || 'http://fixture/')) } catch { return params(new URL('http://fixture/')) }
}

function readBody(req: IncomingMessage): Promise<Buffer> {
  return new Promise((resolve, reject) => {
    const chunks: Buffer[] = []
    req.on('data', (chunk: Buffer) => chunks.push(chunk))
    req.on('end', () => resolve(Buffer.concat(chunks)))
    req.on('error', reject)
  })
}

function send(res: ServerResponse, status: number, body: unknown, type = 'application/json') {
  const payload = typeof body === 'string' || Buffer.isBuffer(body) ? body : JSON.stringify(body)
  res.statusCode = status
  res.setHeader('Content-Type', type)
  res.setHeader('Cache-Control', 'no-store')
  res.end(payload)
}

// Deterministic abstract "photos": a sky, a sun and layered ridges.
function photoSVG(id: string, size: number, video: boolean) {
  // FNV-1a, then xorshift: neighbouring ids get unrelated palettes.
  let seed = [...id].reduce((hash, char) => Math.imul(hash ^ char.charCodeAt(0), 16777619) >>> 0, 2166136261) || 1
  const rand = () => { seed ^= seed << 13; seed >>>= 0; seed ^= seed >>> 17; seed ^= seed << 5; seed >>>= 0; return seed / 2 ** 32 }
  rand(); rand()
  const hue = Math.floor(rand() * 360)
  const sky = [`hsl(${hue} 62% ${68 + rand() * 14}%)`, `hsl(${(hue + 40) % 360} 58% ${44 + rand() * 18}%)`]
  const ridges = [0, 1, 2].map((layer) => {
    const base = 0.55 + layer * 0.14
    const points = Array.from({ length: 7 }, (_, i) => `${(i / 6) * size},${(base - rand() * 0.16) * size}`).join(' ')
    return `<polygon points="0,${size} ${points} ${size},${size}" fill="hsl(${(hue + 180 + layer * 12) % 360} ${30 + layer * 8}% ${34 - layer * 9}%)"/>`
  }).join('')
  const sun = `<circle cx="${(0.2 + rand() * 0.6) * size}" cy="${(0.22 + rand() * 0.18) * size}" r="${size * (0.06 + rand() * 0.05)}" fill="hsl(${(hue + 20) % 360} 90% 92%)" opacity="0.9"/>`
  const tint = video ? `<rect width="${size}" height="${size}" fill="rgb(0 0 0 / 0.12)"/>` : ''
  return `<svg xmlns="http://www.w3.org/2000/svg" width="${size}" height="${size}" viewBox="0 0 ${size} ${size}"><defs><linearGradient id="s" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="${sky[0]}"/><stop offset="1" stop-color="${sky[1]}"/></linearGradient></defs><rect width="${size}" height="${size}" fill="url(#s)"/>${sun}${ridges}${tint}</svg>`
}

function fixtureState() {
  const started = Date.now()
  return {
    started,
    tree: data.fileTree(),
    media: data.mediaLibrary(started),
    packages: data.packages(started),
    tweaks: data.tweaks(),
    dylibs: data.dylibs(),
    brightness: 0.62,
    deviceSpeaker: true,
    volume: 0.5,
    talkRoute: 'speaker',
    clipboard: 'Meeting moved to 15:30',
    mic: { recording: false, startedAt: 0, seconds: 42, bytes: 1_128_448 },
    camera: { enabled: false, state: 'off', position: 'back', recording: false, recordStartedAt: 0, record_ms: 0, record_bytes: 0 },
    keyboardSequence: 0,
    guest: { expiresAt: 0, ended: false },
  }
}

export default function fixtures(): Plugin {
  let state = fixtureState()

  const findNode = (path: string) => {
    let node = state.tree
    for (const part of path.split('/').filter(Boolean)) {
      const next = node.children?.find((child) => child.name === part)
      if (!next) return null
      node = next
    }
    return node
  }
  const parentOf = (path: string) => {
    const parts = path.split('/').filter(Boolean)
    const name = parts.pop() || ''
    return { parent: findNode('/' + parts.join('/')), name }
  }
  const cameraStatus = () => {
    const c = state.camera
    const ms = c.recording ? Date.now() - c.recordStartedAt : c.record_ms
    return {
      enabled: c.enabled, state: c.state, position: c.position, owner: c.state === 'live' ? 'Field' : undefined,
      recording: c.recording, record_ms: ms, record_bytes: c.recording ? Math.floor(ms * 180) : c.record_bytes,
      record_path: c.record_bytes || c.recording ? '/var/mobile/rctl/camera-recording.h264' : '',
    }
  }
  const micStatus = () => {
    const m = state.mic
    const seconds = m.recording ? Math.floor((Date.now() - m.startedAt) / 1000) : m.seconds
    return { recording: m.recording, seconds, bytes: m.recording ? seconds * 26_000 : m.bytes }
  }
  const guestAccess = (perms: string, label: string) => ({
    session_id: 'fixture-session-1',
    grant_id: 'fixture-grant-1',
    label,
    permissions: GUEST_PRESETS[perms],
    authorization_revision: 1,
    expires_at: Math.floor(state.guest.expiresAt / 1000),
    allow_direct: true,
  })

  // Device endpoints, after the relay prefixes are stripped.
  async function device(req: IncomingMessage, res: ServerResponse, url: URL, page: Params) {
    const q = url.searchParams
    const path = url.pathname
    const failing = (panel: string) => page.fail.has(panel)
    const ok = { ok: true }
    switch (path) {
      case '/orient': return send(res, 200, String(page.orient), 'text/plain')
      case '/config': case '/input': case '/key': return send(res, 200, 'ok', 'text/plain')
      case '/v1/capabilities': return send(res, 200, {
        product: 'rctl', component: 'daemon', daemon: { version: page.compat ? '0.4.2' : productVersion }, browser: { version: productVersion },
        protocol: { major: protocolVersion.major, minor: page.compat ? protocolVersion.minor - 1 : protocolVersion.minor },
        features: ['screen.webrtc', 'audio.playback', 'audio.virtual_mic', 'media.library', 'guest.operations_v1', 'keyboard.game_v1', 'pointer.capture_v1'],
      })
      case '/v1/deviceinfo': return failing('console') ? send(res, 503, { error: 'unavailable' }) : send(res, 200, data.deviceInfo(page.device, state.brightness))
      case '/v1/brightness': state.brightness = Math.max(0, Math.min(1, Number(q.get('v')) || 0)); return send(res, 200, ok)
      case '/v1/diagnostics': return send(res, 200, data.diagnostics)
      case '/v1/orientation': return req.method === 'POST' ? send(res, 200, ok) : send(res, 200, { supported: true, locked: false, orientation: 0 })
      case '/v1/apps': return send(res, 200, data.apps)
      case '/v1/clipboard':
        if (req.method === 'POST') { state.clipboard = (await readBody(req)).toString('utf8').slice(0, 4096); return send(res, 200, ok) }
        return send(res, 200, { text: state.clipboard })
      case '/v1/audio_output':
        if (q.has('device')) state.deviceSpeaker = q.get('device') === '1'
        return send(res, 200, { device: state.deviceSpeaker, volume: state.volume })
      case '/v1/audio_capture': case '/v1/mic_capture': return send(res, 200, ok)
      case '/v1/talk_route':
        if (q.get('mode')) state.talkRoute = q.get('mode')!
        return send(res, 200, { mode: state.talkRoute })
      case '/v1/mic_record': {
        const m = state.mic
        if (q.get('on') === '1' && !m.recording) Object.assign(m, { recording: true, startedAt: Date.now() })
        else if (q.get('on') === '0' && m.recording) { const s = micStatus(); Object.assign(m, { recording: false, seconds: s.seconds, bytes: s.bytes }) }
        else if (q.get('discard') === '1') Object.assign(m, { recording: false, seconds: 0, bytes: 0 })
        return send(res, 200, micStatus())
      }
      case '/v1/keyboard': {
        const body = JSON.parse((await readBody(req)).toString('utf8') || '{}') as { action?: string; sequence?: number }
        state.keyboardSequence = body.sequence ?? state.keyboardSequence
        return send(res, 200, { ok: true, active: body.action !== 'release', lease_ms: 1500, sequence: state.keyboardSequence })
      }
      case '/v1/ls': {
        if (failing('files')) return send(res, 503, { error: 'unavailable' })
        const target = q.get('path') || '/'
        const node = findNode(target)
        if (!node?.dir) return send(res, 200, { error: 'not_found' })
        return send(res, 200, { path: target, entries: (node.children || []).map(({ name, dir, size }) => ({ name, dir, size })) })
      }
      case '/v1/push': {
        const body = await readBody(req)
        const { parent, name } = parentOf(q.get('path') || '')
        if (!parent?.children || !name) return send(res, 400, { error: 'bad_path' })
        parent.children = parent.children.filter((child) => child.name !== name)
        parent.children.push({ name, dir: false, size: body.length })
        return send(res, 200, ok)
      }
      case '/v1/pull_stream': {
        const target = q.get('path') || ''
        const name = target.split('/').pop() || 'file'
        const asset = state.media.find((item) => item.path === target || item.motion_path === target)
        res.setHeader('Content-Disposition', `attachment; filename="${name}"`)
        if (asset) return send(res, 200, photoSVG(asset.id, 1200, asset.type === 'video'), 'image/svg+xml')
        return send(res, 200, `Fixture content for ${target}\nGenerated by the rctl dev fixture server.\n`, 'application/octet-stream')
      }
      case '/v1/confirmation': case '/v1/media_delete_token': return send(res, 200, { token: `fixture-${Math.random().toString(36).slice(2)}` })
      case '/v1/rm': {
        const body = JSON.parse((await readBody(req)).toString('utf8') || '{}') as { path?: string }
        const { parent, name } = parentOf(body.path || '')
        if (!parent?.children) return send(res, 404, { error: 'not_found' })
        parent.children = parent.children.filter((child) => child.name !== name)
        return send(res, 200, ok)
      }
      case '/v1/media': {
        if (failing('media')) return send(res, 503, { error: 'unavailable' })
        const type = q.get('type') || 'all'
        const needle = (q.get('q') || '').toLowerCase()
        const cursor = Number(q.get('cursor')) || 0
        const limit = Math.min(120, Number(q.get('limit')) || 60)
        const list = state.media.filter((item) => (type === 'all' || item.type === type) && (!needle || item.name.toLowerCase().includes(needle)))
        const items = list.slice(cursor, cursor + limit)
        return send(res, 200, { items, total: list.length, next: cursor + limit < list.length ? cursor + limit : null })
      }
      case '/v1/media_thumb': case '/v1/media_preview': {
        const asset = state.media.find((item) => item.id === q.get('id'))
        if (!asset) return send(res, 404, { error: 'not_found' })
        return send(res, 200, photoSVG(asset.id, path === '/v1/media_thumb' ? 240 : 1200, asset.type === 'video'), 'image/svg+xml')
      }
      case '/v1/media_delete':
        state.media = state.media.filter((item) => item.id !== q.get('id'))
        return send(res, 200, ok)
      case '/v1/packages': return failing('system') ? send(res, 503, { error: 'unavailable' }) : send(res, 200, { packages: state.packages })
      case '/v1/tweaks': return failing('system') ? send(res, 503, { error: 'unavailable' }) : send(res, 200, { tweaks: state.tweaks })
      case '/v1/dylibs': return failing('system') ? send(res, 503, { error: 'unavailable' }) : send(res, 200, { dylibs: state.dylibs })
      case '/v1/pkg_meta': {
        const pkg = state.packages.find((item) => item.id === q.get('id'))
        return send(res, 200, pkg ? { desc: pkg.desc, author: pkg.author, maintainer: pkg.author, section: pkg.section, version: pkg.version } : {})
      }
      case '/v1/pkg_files': return send(res, 200, { files: data.pkgFiles(q.get('id') || 'package') })
      case '/v1/owner': {
        const tweak = state.tweaks.find((item) => item.path === q.get('path'))
        const pkg = tweak && state.packages.find((item) => item.name === tweak.name)
        return send(res, 200, pkg ? { package: pkg.id } : {})
      }
      case '/v1/tweak_toggle': {
        const body = JSON.parse((await readBody(req)).toString('utf8') || '{}') as { path?: string; enabled?: boolean }
        state.tweaks = state.tweaks.map((tweak) => tweak.path === body.path ? { ...tweak, enabled: !!body.enabled } : tweak)
        return send(res, 200, ok)
      }
      case '/v1/pkg_remove': {
        const body = JSON.parse((await readBody(req)).toString('utf8') || '{}') as { id?: string }
        if (body.id === 'com.greatlove.rctl') return send(res, 403, { error: 'protected_package' })
        state.packages = state.packages.filter((pkg) => pkg.id !== body.id)
        return send(res, 200, { ok: true, output: '' })
      }
      case '/v1/respring': return send(res, 200, ok)
      case '/v1/script': {
        try { JSON.parse((await readBody(req)).toString('utf8')); return send(res, 200, ok) } catch { return send(res, 400, { error: 'invalid_script' }) }
      }
      // The browser falls back to the live frame, which is the fixture screen.
      case '/v1/screenshot': return send(res, 503, { error: 'unavailable' })
      case '/v1/camera': return send(res, 200, { ready: true, path: '/tmp/rctl_cam.jpg' })
      case '/v1/cam_live':
        if (q.get('on') === '1') Object.assign(state.camera, { enabled: true, state: 'live', position: q.get('pos') || state.camera.position })
        else Object.assign(state.camera, { enabled: false, state: 'off', recording: false })
        return send(res, 200, cameraStatus())
      case '/v1/cam_status': return send(res, 200, cameraStatus())
      case '/v1/cam_record':
        if (q.get('on') === '1') Object.assign(state.camera, { recording: true, recordStartedAt: Date.now() })
        else if (state.camera.recording) { const s = cameraStatus(); Object.assign(state.camera, { recording: false, record_ms: s.record_ms, record_bytes: s.record_bytes }) }
        return send(res, 200, cameraStatus())
      case '/v1/say': case '/v1/banner': case '/v1/spook': case '/v1/flash': case '/v1/sound': case '/v1/openurl':
      case '/v1/type': case '/v1/toast': case '/v1/alert': case '/v1/launch':
        return send(res, 200, ok)
    }
    return send(res, 404, { error: 'not_found' })
  }

  return {
    name: 'rctl-fixtures',
    apply: 'serve',
    configureServer(server) {
      server.middlewares.use(async (req, res, next) => {
        const url = new URL(req.url || '/', 'http://fixture')
        const page = pageParams(req)
        try {
          if (url.pathname === '/api/guest/session') {
            if (state.guest.ended) return send(res, 401, { error: 'unauthorized' })
            return send(res, 200, guestAccess(page.perms, page.label))
          }
          if (url.pathname === '/api/guest/session/end') { state.guest.ended = true; return send(res, 200, { ok: true }) }
          const prefix = url.pathname.match(/^\/(?:proxy|stream)\/devices\/[^/]+(\/.*)$/)
          if (prefix) url.pathname = prefix[1]
          if (/^\/(v1\/.+|input|key|config|orient)$/.test(url.pathname)) return await device(req, res, url, page)
        } catch (error) {
          return send(res, 500, { error: String(error) })
        }
        next()
      })
    },
    transformIndexHtml: {
      order: 'pre',
      handler(html, ctx) {
        const url = new URL(ctx.originalUrl || ctx.path || '/', 'http://fixture')
        const page = params(url)
        // A fresh page load is a fresh fixture session: state from earlier
        // runs (deleted files, an ended guest session) does not leak in.
        state = fixtureState()
        state.guest.expiresAt = Date.now() + 2 * 3600 * 1000
        const globals: Record<string, unknown> = {
          RCTL_FIXTURE: { device: page.device, orient: page.orient, entry: page.entry, deviceId: DEVICE_ID },
        }
        if (page.entry === 'relay') Object.assign(globals, {
          RCTL_PROXY_BASE: `/proxy/devices/${DEVICE_ID}`, RCTL_STREAM_BASE: `/stream/devices/${DEVICE_ID}`,
          RCTL_TERM_WS_BASE: `/term/devices/${DEVICE_ID}`, RCTL_RELAY_DEVICE_ID: DEVICE_ID, RCTL_WEBRTC: 1,
          RCTL_RELAY_VERSION: productVersion, RCTL_RELAY_PROTOCOL_MAJOR: protocolVersion.major, RCTL_RELAY_PROTOCOL_MINOR: protocolVersion.minor,
        })
        if (page.entry === 'guest') Object.assign(globals, { RCTL_GUEST_BOOTSTRAP: guestAccess(page.perms, page.label), RCTL_WEBRTC: 1 })
        const assign = Object.entries(globals).map(([key, value]) => `window.${key}=${inlineJSON(value)};`).join('')
        // Same placement as the relay: globals first in <head>, then the fake
        // device, which must evaluate before the app's modules read them.
        return html
          .replace('<head>', `<head><script>${assign}</script>`)
          .replace('<script type="module" src="/src/main.tsx">', '<script type="module" src="/dev/fixture-device.ts"></script><script type="module" src="/src/main.tsx">')
      },
    },
  }
}

// JSON for an inline <script>: `<` can close the element (`</script>`) and
// U+2028/U+2029 end a line in older JavaScript parsers, so all three are
// escaped. Query values (`?label=`) reach these globals.
function inlineJSON(value: unknown): string {
  return JSON.stringify(value).replace(/</g, '\\u003c').replace(/\u2028/g, '\\u2028').replace(/\u2029/g, '\\u2029')
}
