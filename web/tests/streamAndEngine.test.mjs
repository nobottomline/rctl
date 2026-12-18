import test from 'node:test'
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import { stripTypeScriptTypes } from 'node:module'

let gen = 0
const moduleURL = (source) => `data:text/javascript;base64,${Buffer.from(source).toString('base64')}`

async function loadEngine(t, overrides = {}) {
  const events = []
  const globals = {
    window: { setTimeout, setInterval, clearTimeout, clearInterval },
    location: { protocol: 'http:', host: '127.0.0.1:8080' },
    innerWidth: 1000,
    innerHeight: 1000,
    requestAnimationFrame: () => 1,
    cancelAnimationFrame: () => {},
    ...overrides,
  }
  for (const [k, v] of Object.entries(globals)) {
    const prev = Object.getOwnPropertyDescriptor(globalThis, k)
    Object.defineProperty(globalThis, k, { configurable: true, writable: true, value: v })
    t.after(() => (prev ? Object.defineProperty(globalThis, k, prev) : delete globalThis[k]))
  }
  const readTS = async (name) => stripTypeScriptTypes(await readFile(new URL(`../src/lib/${name}.ts`, import.meta.url), 'utf8'))
  const rctlURL = moduleURL(`${await readTS('rctl')}\n// gen ${++gen}`)
  const macroURL = moduleURL(await readTS('macroPlayback'))
  const geometryURL = moduleURL(await readTS('stageGeometry'))
  const engineSrc = (await readTS('engine'))
    .replace("'./rctl'", JSON.stringify(rctlURL))
    .replace("'./macroPlayback'", JSON.stringify(macroURL))
    .replace("'./stageGeometry'", JSON.stringify(geometryURL))
  const mod = await import(moduleURL(engineSrc))
  return { ...mod, events }
}

function makeFrame(type, payload) {
  const pkt = new Uint8Array(5 + payload.length)
  pkt[0] = type
  pkt[1] = (payload.length >>> 24) & 0xff
  pkt[2] = (payload.length >>> 16) & 0xff
  pkt[3] = (payload.length >>> 8) & 0xff
  pkt[4] = payload.length & 0xff
  pkt.set(payload, 5)
  return pkt
}

function makeVideoFrame(isKey, ptsUs, au) {
  const payload = new Uint8Array(8 + au.length)
  const hi = Math.floor(ptsUs / 4294967296)
  const lo = ptsUs >>> 0
  payload[0] = (hi >>> 24) & 0xff
  payload[1] = (hi >>> 16) & 0xff
  payload[2] = (hi >>> 8) & 0xff
  payload[3] = hi & 0xff
  payload[4] = (lo >>> 24) & 0xff
  payload[5] = (lo >>> 16) & 0xff
  payload[6] = (lo >>> 8) & 0xff
  payload[7] = lo & 0xff
  payload.set(au, 8)
  return makeFrame(isKey ? 1 : 0, payload)
}

test('StreamFrameBuffer reassembles frames across arbitrary byte splits and handles compaction', async (t) => {
  const { StreamFrameBuffer } = await loadEngine(t)
  const framer = new StreamFrameBuffer()
  const p1 = new Uint8Array([10, 20, 30, 40, 50])
  const p2 = new Uint8Array(70000)
  for (let i = 0; i < p2.length; i++) p2[i] = i & 0xff
  const p3 = new Uint8Array([7])

  const stream = new Uint8Array(5 + p1.length + 5 + p2.length + 5 + p3.length)
  let off = 0
  for (const part of [makeFrame(1, p1), makeFrame(0, p2), makeFrame(2, p3)]) {
    stream.set(part, off)
    off += part.length
  }

  const out = []
  // Feed in tiny irregular chunks (1, 2, 3, 7, 13, 997...) to split headers and bodies
  let cursor = 0
  const steps = [1, 2, 1, 3, 7, 13, 1024, 4096]
  let si = 0
  while (cursor < stream.length) {
    const step = steps[si++ % steps.length]
    framer.append(stream.subarray(cursor, Math.min(stream.length, cursor + step)))
    cursor += step
    let f
    while ((f = framer.nextFrame()) !== null) {
      out.push({ type: f.type, data: new Uint8Array(f.data) })
    }
  }
  assert.equal(out.length, 3)
  assert.equal(out[0].type, 1)
  assert.deepEqual(out[0].data, p1)
  assert.equal(out[1].type, 0)
  assert.deepEqual(out[1].data, p2)
  assert.equal(out[2].type, 2)
  assert.deepEqual(out[2].data, p3)
})

test('StreamFrameBuffer rejects impossible frame lengths instead of growing unboundedly', async (t) => {
  const { StreamFrameBuffer } = await loadEngine(t)
  const framer = new StreamFrameBuffer()
  // Header claiming 256 MiB length
  framer.append(new Uint8Array([1, 0x10, 0x00, 0x00, 0x00]))
  assert.throws(() => framer.nextFrame(1024 * 1024), RangeError)
})

test('codeToUsage maps keys cleanly and never leaks Object.prototype properties', async (t) => {
  const { codeToUsage } = await loadEngine(t)
  assert.equal(codeToUsage('KeyA'), 0x04)
  assert.equal(codeToUsage('KeyZ'), 0x1d)
  assert.equal(codeToUsage('Digit1'), 0x1e)
  assert.equal(codeToUsage('Digit9'), 0x26)
  assert.equal(codeToUsage('Digit0'), 0x27)
  assert.equal(codeToUsage('Space'), 0x2c)
  assert.equal(codeToUsage('MetaRight'), 0xe7)
  assert.equal(codeToUsage('Unknown'), 0)
  assert.equal(codeToUsage('toString'), 0)
  assert.equal(codeToUsage('constructor'), 0)
  assert.equal(codeToUsage('__proto__'), 0)
})

test('startStream tolerates coalesced bursts, drops only on severe backlog, parses 8B SPS, releases old frames, and cancels RAF on exit', async (t) => {
  const decoded = []
  let decoderInst = null
  const closedFrames = []
  let rafCount = 0
  let cancelCount = 0
  class MockEncodedVideoChunk {
    constructor(init) { this.type = init.type; this.timestamp = init.timestamp; this.data = new Uint8Array(init.data) }
  }
  class MockVideoDecoder {
    decodeQueueSize = 0
    constructor(cb) { this.cb = cb; decoderInst = this }
    configure(cfg) { this.cfg = cfg }
    decode(chunk) {
      decoded.push(chunk.type)
      this.decodeQueueSize++
    }
    close() { this.closed = true }
  }

  // Exact 8-byte Annex-B SPS NAL (00 00 00 01 67 64 00 1f) must configure avc1.64001f
  const keyAU = new Uint8Array([0, 0, 0, 1, 0x67, 0x64, 0x00, 0x1f])
  const deltaAU = new Uint8Array([0, 0, 0, 1, 0x41, 0x99])
  // Coalesced TCP chunk of 5 frames (1 key + 4 deltas): must NOT drop deltas even though
  // decodeQueueSize increments synchronously 0->5 during this chunk!
  const burstParts = [
    makeVideoFrame(true, 1000, keyAU),
    makeVideoFrame(false, 2000, deltaAU),
    makeVideoFrame(false, 3000, deltaAU),
    makeVideoFrame(false, 4000, deltaAU),
    makeVideoFrame(false, 5000, deltaAU),
  ]
  const burst = new Uint8Array(burstParts.reduce((n, p) => n + p.length, 0))
  let off = 0
  for (const p of burstParts) { burst.set(p, off); off += p.length }

  const fBacklog = makeVideoFrame(false, 6000, deltaAU) // dropped when decodeQueueSize >= 30 at read start
  const fNeedKey = makeVideoFrame(false, 7000, deltaAU) // stays dropped until keyframe
  const fResync = makeVideoFrame(true, 8000, keyAU) // resync keyframe
  const fAfter = makeVideoFrame(false, 9000, deltaAU) // decoded once queue drains

  let readIndex = 0
  const reads = [burst, fBacklog, fNeedKey, fResync, fAfter]
  let streamFinished
  const streamDone = new Promise((r) => { streamFinished = r })

  const { ControlEngine } = await loadEngine(t, {
    VideoDecoder: MockVideoDecoder,
    EncodedVideoChunk: MockEncodedVideoChunk,
    requestAnimationFrame: () => ++rafCount,
    cancelAnimationFrame: () => { cancelCount++ },
    fetch: async () => ({
      ok: true,
      body: {
        getReader() {
          return {
            async read() {
              if (readIndex === 1 && decoderInst) {
                // Verify output callback immediately closes superseded VideoFrames (max 1 pinned)
                decoderInst.cb.output({ close() { closedFrames.push('old') } })
                decoderInst.cb.output({ close() { closedFrames.push('new') } })
                assert.deepEqual(closedFrames, ['old'])
                decoderInst.decodeQueueSize = 30 // severe persistent backlog
              }
              if (readIndex === 3 && decoderInst) decoderInst.decodeQueueSize = 0
              if (readIndex < reads.length) return { done: false, value: reads[readIndex++] }
              return { done: true, value: undefined }
            },
            async cancel() { streamFinished() },
          }
        },
      },
    }),
  })

  const canvas = { style: {}, width: 100, height: 100, getContext: () => ({ drawImage() {}, clearRect() {} }) }
  const video = { style: {}, pause() {}, removeAttribute() {}, load() {} }
  const stage = { getBoundingClientRect: () => ({ left: 0, top: 0, width: 1000, height: 1000 }) }
  const eng = new ControlEngine(stage, canvas, video)
  eng.start()
  await streamDone
  assert.equal(decoderInst.cfg.codec, 'avc1.64001f')
  assert.deepEqual(decoded, ['key', 'delta', 'delta', 'delta', 'delta', 'key', 'delta'])
  assert.equal(rafCount, 1)
  assert.equal(cancelCount, 1, 'stream exit must cancel its RAF loop')
  assert.deepEqual(closedFrames, ['old', 'new'], 'stream exit must close remaining queued VideoFrame')

  // Late VideoFrame arriving after decoder reset/stop must still be closed
  eng.stop()
  decoderInst.cb.output({ close() { closedFrames.push('late') } })
  assert.deepEqual(closedFrames, ['old', 'new', 'late'])
})

test('stop() aborts an in-flight /stream fetch and removes stacked video listeners on reconnect', async (t) => {
  let streamAborted = false
  const listeners = new Map()
  const video = {
    style: {},
    videoWidth: 400,
    videoHeight: 800,
    srcObject: { live: true },
    pause() { this.paused = true },
    play: async () => {},
    removeAttribute() {},
    load() {},
    addEventListener(type, fn) {
      if (!listeners.has(type)) listeners.set(type, new Set())
      listeners.get(type).add(fn)
    },
    removeEventListener(type, fn) {
      listeners.get(type)?.delete(fn)
    },
  }
  const canvas = { style: {}, width: 400, height: 800, getContext: () => ({ drawImage() {}, clearRect() {} }) }

  const { ControlEngine } = await loadEngine(t, {
    VideoDecoder: class { configure() {} decode() {} close() {} },
    EncodedVideoChunk: class {},
    fetch: (_url, init) => new Promise((_resolve, reject) => {
      init?.signal?.addEventListener('abort', () => {
        streamAborted = true
        reject(new DOMException('aborted', 'AbortError'))
      })
    }),
  })
  const stage = { appendChild() {}, getBoundingClientRect: () => ({ left: 0, top: 0, width: 1000, height: 1000 }) }
  const eng = new ControlEngine(stage, canvas, video)
  eng.start()
  await Promise.resolve()
  eng.stop()
  assert.equal(streamAborted, true)
  assert.equal(video.srcObject, null)
  assert.equal(video.paused, true)

  // Verify WebRTC ontrack cleans up previous video fit listeners across reconnects
  const peers = []
  class MockPC {
    constructor() { peers.push(this) }
    close() {}
  }
  class MockWS {
    static OPEN = 1
    readyState = 1
    send() {}
    close() {}
  }
  const { ControlEngine: WEngine } = await loadEngine(t, {
    RTCPeerConnection: MockPC,
    WebSocket: MockWS,
    fetch: async () => ({ ok: true, text: async () => '1' }),
  })
  const weng = new WEngine(stage, canvas, video)
  weng.startWebRTC('ws://127.0.0.1:8080/ws/signal')
  await peers[0]?.ontrack
  // Trigger ready + ontrack twice via direct PeerConnection creation
  weng.ws.onmessage({ data: JSON.stringify({ kind: 'ready', payload: [] }) })
  peers[0].ontrack({ streams: [{}], receiver: {} })
  assert.equal(listeners.get('loadedmetadata')?.size, 1)
  assert.equal(listeners.get('resize')?.size, 1)

  // Reconnect and attach a second peer track
  weng.startWebRTC('ws://127.0.0.1:8080/ws/signal')
  weng.ws.onmessage({ data: JSON.stringify({ kind: 'ready', payload: [] }) })
  peers[1].ontrack({ streams: [{}], receiver: {} })
  assert.equal(listeners.get('loadedmetadata')?.size, 1, 'prior video listeners must be removed')
  assert.equal(listeners.get('resize')?.size, 1, 'prior video listeners must be removed')

  weng.stop()
  assert.equal(listeners.get('loadedmetadata')?.size, 0)
  assert.equal(listeners.get('resize')?.size, 0)
})

test('clientToNorm maps coordinates accurately across all four orientations without trig drift', async (t) => {
  const { ControlEngine } = await loadEngine(t, { innerWidth: 1000, innerHeight: 1000 })
  const canvas = { style: {}, width: 500, height: 1000, getContext: () => ({ clearRect() {} }) }
  const video = { style: {}, pause() {}, removeAttribute() {}, load() {} }
  const sent = []
  const stage = { getBoundingClientRect: () => ({ left: 0, top: 0, width: 1000, height: 1000 }) }
  const eng = new ControlEngine(stage, canvas, video)
  eng.control = { readyState: 'open', bufferedAmount: 0, send: (s) => sent.push(JSON.parse(s)) }

  // Center maps to (0.5, 0.5) in every orientation
  for (const orient of [1, 4, 2, 3]) {
    eng.manualOrient = orient
    eng.sendTouchAt(0, 500, 500, 0)
  }
  assert.deepEqual(sent.map((e) => [e.x, e.y]), [[0.5, 0.5], [0.5, 0.5], [0.5, 0.5], [0.5, 0.5]])

  // Top-right corner in portrait (orient=1, canvas occupies x=[250..750], y=[0..1000])
  sent.length = 0
  eng.manualOrient = 1
  eng.sendTouchAt(0, 750, 0, 0)
  assert.deepEqual([sent[0].x, sent[0].y], [1, 0])

  // Orient 4 (+90 deg): landscape display occupies x=[0..1000], y=[250..750]; top-right (1000, 250) -> (0, 0)? Wait:
  // (dx=500, dy=-250) -> rx=dy=-250, ry=-dx=-500 -> ((rx+250)/500, (ry+500)/1000) = (0, 0)
  eng.manualOrient = 4
  eng.sendTouchAt(0, 1000, 250, 0)
  assert.deepEqual([sent[1].x, sent[1].y], [0, 0])

  // Orient 2 (180 deg): (750, 0) -> (0, 1)
  eng.manualOrient = 2
  eng.sendTouchAt(0, 750, 0, 0)
  assert.deepEqual([sent[2].x, sent[2].y], [0, 1])

  // Orient 3 (-90 deg): (0, 250) -> dx=-500, dy=-250 -> rx=-dy=250, ry=dx=-500 -> (1, 0)
  eng.manualOrient = 3
  eng.sendTouchAt(0, 0, 250, 0)
  assert.deepEqual([sent[3].x, sent[3].y], [1, 0])
  eng.stop()
})

test('owner sysPress flushes pending key-up immediately on stop() across both DC and HTTP paths', async (t) => {
  const httpCalls = []
  const { ControlEngine } = await loadEngine(t, {
    fetch: async (url, init) => {
      httpCalls.push({ url: String(url), keepalive: !!init?.keepalive })
      return { ok: true, text: async () => 'ok' }
    },
  })
  const canvas = { style: {}, width: 500, height: 1000, getContext: () => ({ clearRect() {} }) }
  const video = { style: {}, pause() {}, removeAttribute() {}, load() {} }

  // 1. DataChannel path: stop() during the 70ms press window sends d:0 on the open DC before teardown
  const dcSent = []
  const engDC = new ControlEngine({}, canvas, video)
  engDC.control = { readyState: 'open', bufferedAmount: 0, send: (s) => dcSent.push(JSON.parse(s)) }
  engDC.sysPress('lock')
  assert.deepEqual(dcSent, [{ t: 'k', pg: 12, u: 0x30, d: 1 }])
  engDC.stop()
  assert.deepEqual(dcSent, [
    { t: 'k', pg: 12, u: 0x30, d: 1 },
    { t: 'k', pg: 12, u: 0x30, d: 0 },
  ])

  // 2. HTTP path: stop() during the 70ms press window flushes d=0 immediately with keepalive
  const engHTTP = new ControlEngine({}, canvas, video)
  engHTTP.sysPress('home')
  await Promise.resolve()
  engHTTP.stop()
  assert.equal(httpCalls.length, 2)
  assert.equal(httpCalls[0].url, '/key?p=12&u=64&d=1')
  assert.equal(httpCalls[1].url, '/key?p=12&u=64&d=0')
  assert.equal(httpCalls[1].keepalive, true)
})
