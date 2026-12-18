import test from 'node:test'
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import { stripTypeScriptTypes } from 'node:module'
import { FileTransfer } from '../src/lib/files.ts'
import {
  GuestOperations,
  guestEncode,
  guestDecode,
  encodeBase64Fallback,
  decodeBase64Fallback,
} from '../src/lib/guestOperations.ts'
import { GameKeyboard } from '../src/lib/gameKeyboard.ts'
import { GamePointer } from '../src/lib/gamePointer.ts'
import { MacroPlayback } from '../src/lib/macroPlayback.ts'

function mockFilesChannel() {
  return {
    binaryType: '',
    readyState: 'open',
    bufferedAmount: 0,
    bufferedAmountLowThreshold: 0,
    onmessage: null,
    onclose: null,
    onbufferedamountlow: null,
    sent: [],
    send(data) {
      this.sent.push(data)
    },
  }
}

test('FileTransfer rejects pending fetch when DataChannel closes or is replaced', async () => {
  const ft = new FileTransfer()
  const ch1 = mockFilesChannel()
  ft.attach(ch1)
  const pending1 = ft.fetch('/tmp/a.jpg')
  ch1.readyState = 'closed'
  ch1.onclose()
  await assert.rejects(pending1, /closed/)

  const ch2 = mockFilesChannel()
  ft.attach(ch2)
  const pending2 = ft.fetch('/tmp/b.jpg')
  const ch3 = mockFilesChannel()
  ft.attach(ch3)
  await assert.rejects(pending2, /replaced/)

  // Late ch2 close must not affect ch3
  ch2.readyState = 'closed'
  ch2.onclose()
  assert.equal(ft.ready(), true)
})

test('FileTransfer upload recovers cleanly from mid-upload channel close and drains via bufferedamountlow', async () => {
  const ft = new FileTransfer()
  const ch1 = mockFilesChannel()
  ft.attach(ch1)
  const bigFile = new File([new Uint8Array(130 * 1024)], 'sample.bin')
  let sendCount = 0
  ch1.send = () => {
    sendCount++
    if (sendCount === 2) {
      ch1.readyState = 'closed'
      ch1.onclose()
    }
  }
  const ok1 = await ft.upload(bigFile, '/tmp/sample.bin')
  assert.equal(ok1, false)

  // A replacement channel must NOT be wedged by the aborted upload
  const ch2 = mockFilesChannel()
  const statuses = []
  ft.onStatus = (s) => statuses.push(s)
  ft.attach(ch2)
  ch2.send = (data) => {
    ch2.sent.push(data)
    if (data instanceof ArrayBuffer) {
      ch2.bufferedAmount = 600 * 1024
      queueMicrotask(() => {
        ch2.bufferedAmount = 0
        ch2.onbufferedamountlow?.()
      })
    }
  }
  const ok2 = await ft.upload(bigFile, '/tmp/sample.bin')
  assert.equal(ok2, true)
  assert.equal(JSON.parse(ch2.sent.at(-1)).op, 'put_eof')
})

test('FileTransfer.upload does not clobber a replacement upload and aborts immediately on server err', async () => {
  const ft = new FileTransfer()
  const statuses = []
  ft.onStatus = (s) => statuses.push(s)

  // Case 1: Upload #1 suspended on slice().arrayBuffer() while ch2 replaces ch1 and Upload #2 starts
  const ch1 = mockFilesChannel()
  ft.attach(ch1)
  let releaseOldSlice
  const slowFile = {
    name: 'old.bin',
    size: 8,
    slice() {
      return { arrayBuffer: () => new Promise((r) => { releaseOldSlice = () => r(new Uint8Array(8).buffer) }) }
    },
  }
  const pOld = ft.upload(slowFile, '/tmp/old.bin')
  const ch2 = mockFilesChannel()
  ft.attach(ch2)
  let releaseNewSlice
  const newFile = {
    name: 'new.bin',
    size: 8,
    slice() {
      return { arrayBuffer: () => new Promise((r) => { releaseNewSlice = () => r(new Uint8Array(8).buffer) }) }
    },
  }
  const pNew = ft.upload(newFile, '/tmp/new.bin')
  // Resume Upload #1 while Upload #2 is in flight -> must NOT clear Upload #2's lock or overwrite status
  releaseOldSlice()
  assert.equal(await pOld, false)
  // A 3rd concurrent upload must still be rejected because Upload #2 still owns this.ul
  assert.equal(await ft.upload(newFile, '/tmp/conflict.bin'), false)
  releaseNewSlice()
  assert.equal(await pNew, true)
  assert.equal(JSON.parse(ch2.sent.at(-1)).op, 'put_eof')
  ch2.onmessage({ data: JSON.stringify({ op: 'put_ok' }) })

  // Case 2: Mid-upload server { op: 'err' } while blocked on backpressure wakes drain,
  // stops sending remaining chunks + put_eof, and preserves the server error status
  const ch3 = mockFilesChannel()
  ft.attach(ch3)
  const twoChunks = new File([new Uint8Array(128 * 1024)], 'big.bin')
  ch3.send = (data) => {
    ch3.sent.push(data)
    if (data instanceof ArrayBuffer) {
      ch3.bufferedAmount = 600 * 1024
      queueMicrotask(() => ch3.onmessage({ data: JSON.stringify({ op: 'err', msg: 'disk full' }) }))
    }
  }
  const okErr = await ft.upload(twoChunks, '/tmp/big.bin')
  assert.equal(okErr, false)
  // Only put header + first chunk should be sent (no 2nd chunk, no put_eof)
  assert.equal(ch3.sent.length, 2)
  assert.equal(statuses.at(-1).text, '⚠ disk full')
})

test('AudioPlayer decodes embedded Opus WASM, closes AudioData on all paths, ignores stale decoders and copyTo errors, and bounds jitter buffer', async (t) => {
  const closedAudio = []
  const scheduled = []
  let ctxInst = null

  class MockAudioData {
    constructor(frames, ch, shouldThrow = false) {
      this.numberOfFrames = frames
      this.numberOfChannels = ch
      this.sampleRate = 48000
      this.shouldThrow = shouldThrow
    }
    copyTo(dst) {
      if (this.shouldThrow) throw new Error('copy failed')
      dst[0] = 0.5
    }
    close() {
      closedAudio.push(true)
    }
  }
  class MockAudioDecoder {
    static instances = []
    constructor(cb) { this.cb = cb; this.closed = false; MockAudioDecoder.instances.push(this) }
    configure() {}
    decode() { this.cb.output(new MockAudioData(960, 2)) }
    close() { this.closed = true }
  }
  class MockAudioContext {
    sampleRate = 48000
    state = 'running'
    currentTime = 1.0
    destination = {}
    constructor() { ctxInst = this }
    createGain() { return { gain: { value: 1 }, connect() {} } }
    createBuffer(ch, len) {
      const data = Array.from({ length: ch }, () => new Float32Array(len))
      return { duration: len / 48000, getChannelData: (c) => data[c] }
    }
    createBufferSource() {
      return {
        buffer: null,
        onended: null,
        connect() {},
        disconnect() {},
        start(when) { scheduled.push(when) },
        stop() {},
      }
    }
    async resume() {}
    async close() {}
  }

  for (const [k, v] of Object.entries({
    window: { AudioContext: MockAudioContext },
    navigator: {},
    AudioDecoder: MockAudioDecoder,
    EncodedAudioChunk: class { constructor(init) { this.data = init.data } },
  })) {
    const prev = Object.getOwnPropertyDescriptor(globalThis, k)
    Object.defineProperty(globalThis, k, { configurable: true, writable: true, value: v })
    t.after(() => (prev ? Object.defineProperty(globalThis, k, prev) : delete globalThis[k]))
  }

  const opusWasmURL = new URL('../src/lib/opus-wasm.b64.ts', import.meta.url).href
  const opusDecoderURL = new URL('../node_modules/opus-decoder/src/OpusDecoder.js', import.meta.url).href
  const audioSrc = stripTypeScriptTypes(
    await readFile(new URL('../src/lib/audio.ts', import.meta.url), 'utf8'),
  )
    .replace("'./opus-wasm.b64'", JSON.stringify(opusWasmURL))
    .replace("'opus-decoder'", JSON.stringify(opusDecoderURL))
    .replace('import { OpusDecoder as OpusDecoderImpl }', 'import OpusDecoderImpl')
  const { AudioPlayer, decodeOpusWasmBytes } = await import(
    `data:text/javascript;base64,${Buffer.from(audioSrc).toString('base64')}`
  )

  // Verify embedded Opus WASM decodes and compiles cleanly without DecompressionStream
  const wasmBytes = decodeOpusWasmBytes()
  assert.deepEqual([...wasmBytes.subarray(0, 4)], [0x00, 0x61, 0x73, 0x6d]) // \0asm magic
  const compiled = await WebAssembly.compile(wasmBytes)
  assert.ok(WebAssembly.Module.exports(compiled).length > 0)

  const player = new AudioPlayer()
  await player.resume()

  const ch1 = { binaryType: '', onmessage: null, onclose: null }
  const ch2 = { binaryType: '', onmessage: null, onclose: null }
  player.attach(ch1)
  // Ignore malformed <2-byte packet
  ch1.onmessage({ data: new Uint8Array([2]).buffer })
  assert.equal(MockAudioDecoder.instances.length, 0)

  // Re-attach ch2; delayed ch1 close must NOT close ch2's decoder
  player.attach(ch2)
  const validPkt = new Uint8Array([2, 0xf8, 0xff, 0xfe]).buffer
  ch2.onmessage({ data: validPkt })
  assert.equal(MockAudioDecoder.instances.length, 1)
  ch1.onclose()
  assert.equal(MockAudioDecoder.instances[0].closed, false)

  // Burst 100 packets with frozen currentTime -> bounded jitter buffer must cap queued sources
  for (let i = 0; i < 100; i++) ch2.onmessage({ data: validPkt })
  assert.ok(scheduled.length <= 32, `expected bounded scheduled count <= 32, got ${scheduled.length}`)
  assert.ok(scheduled.at(-1) <= ctxInst.currentTime + 0.65, 'playout lead must stay bounded')
  // Every single AudioData produced (1 + 100) must be closed
  assert.equal(closedAudio.length, 101)

  // Even when muted, a late output callback must still close AudioData
  const scheduledBefore = scheduled.length
  player.mute()
  MockAudioDecoder.instances[0].cb.output(new MockAudioData(960, 2, true))
  assert.equal(closedAudio.length, 102)
  assert.equal(scheduled.length, scheduledBefore)

  // Resume with a fresh decoder: a copyTo error must close AudioData without enqueuing silence,
  // and a late frame from the old replaced decoder must be closed without scheduling.
  await player.resume()
  const monoPkt = new Uint8Array([1, 0xf8, 0xff, 0xfe]).buffer
  ch2.onmessage({ data: monoPkt })
  assert.equal(MockAudioDecoder.instances.length, 2)
  const afterMono = scheduled.length
  MockAudioDecoder.instances[1].cb.output(new MockAudioData(960, 1, true))
  assert.equal(scheduled.length, afterMono, 'copyTo failure must not enqueue a silent AudioBuffer')
  MockAudioDecoder.instances[0].cb.output(new MockAudioData(960, 2, false))
  assert.equal(scheduled.length, afterMono, 'stale decoder output must not schedule onto new timeline')
  assert.equal(closedAudio.length, 105)
  player.dispose()
})

test('guestEncode/guestDecode and fallback implementations round-trip all byte values and lengths', () => {
  for (const len of [0, 1, 2, 3, 4, 255, 256, 24576, 65537]) {
    const src = new Uint8Array(len)
    for (let i = 0; i < len; i++) src[i] = i & 0xff
    const expected = Buffer.from(src).toString('base64')
    assert.equal(guestEncode(src), expected)
    assert.equal(encodeBase64Fallback(src), expected)
    assert.deepEqual(guestDecode(expected), src)
    assert.deepEqual(decodeBase64Fallback(expected), src)
  }
})

test('GuestOperations read aborts immediately on AbortSignal while transfer.read is in flight', async (t) => {
  const prev = globalThis.window
  globalThis.window = { setTimeout, clearTimeout }
  t.after(() => { globalThis.window = prev })

  const ops = new GuestOperations()
  const calls = []
  const channel = {
    readyState: 'open',
    bufferedAmount: 0,
    send(raw) {
      const m = JSON.parse(raw)
      calls.push(m.op)
      if (m.op === 'transfer.close') {
        queueMicrotask(() => channel.onmessage({ data: JSON.stringify({ id: m.id, result: { ok: true } }) }))
      }
      // Deliberately never respond to transfer.read so abort must interrupt immediately
    },
  }
  ops.attach(channel)
  t.after(() => ops.stop())

  const ac = new AbortController()
  const t0 = performance.now()
  const p = ops.read({ transfer: 't1', size: 100, name: 'a.bin' }, 1024, ac.signal)
  setTimeout(() => ac.abort(), 15)
  await assert.rejects(p)
  const elapsed = performance.now() - t0
  assert.ok(elapsed < 500, `expected immediate abort, took ${elapsed}ms`)
  assert.deepEqual(calls, ['transfer.read', 'transfer.close'])
})

test('GameKeyboard and GamePointer skip redundant no-op status callbacks and MacroPlayback stops immediately', async () => {
  let kbChanges = 0
  const kb = new GameKeyboard(async () => {}, () => { kbChanges++ })
  kb.stop()
  kb.stop()
  assert.equal(kbChanges, 0, 'redundant stop() while already in text mode must not fire changed')

  let ptrChanges = 0
  const ptr = new GamePointer(() => { ptrChanges++ })
  ptr.stop()
  ptr.stop()
  assert.equal(ptrChanges, 0, 'redundant stop() while already idle must not fire changed')

  const player = new MacroPlayback()
  const t0 = performance.now()
  const done = player.play([{ t: 5000, k: 'k', u: 4, d: 2 }], () => {}, () => {})
  player.stop()
  await done
  assert.ok(performance.now() - t0 < 20, 'MacroPlayback.stop() must wake pending timer immediately')
})
