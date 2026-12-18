export type GuestResult = Record<string, unknown>
export interface GuestTransfer { transfer: string; size: number; name: string }
export interface GuestWriter { write: (data: Uint8Array<ArrayBuffer>) => Promise<void>; close: () => Promise<void>; abort: () => Promise<void> }

const textEncoder = new TextEncoder()
const asciiDecoder = new TextDecoder()
const B64_ENC = new Uint8Array(64)
{
  const alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
  for (let i = 0; i < 64; i++) B64_ENC[i] = alphabet.charCodeAt(i)
}

type NativeBase64Uint8Array = Uint8Array & { toBase64?: () => string }
type NativeBase64Ctor = typeof Uint8Array & { fromBase64?: (value: string) => Uint8Array<ArrayBuffer> }

const hasNativeToBase64 = typeof (Uint8Array.prototype as NativeBase64Uint8Array).toBase64 === 'function'
const hasNativeFromBase64 = typeof (Uint8Array as NativeBase64Ctor).fromBase64 === 'function'

export function encodeBase64Fallback(bytes: Uint8Array): string {
  const len = bytes.length
  if (len === 0) return ''
  const out = new Uint8Array((((len + 2) / 3) | 0) * 4)
  let i = 0
  let o = 0
  const limit = len - 2
  while (i < limit) {
    const n = (bytes[i] << 16) | (bytes[i + 1] << 8) | bytes[i + 2]
    out[o] = B64_ENC[(n >>> 18) & 63]
    out[o + 1] = B64_ENC[(n >>> 12) & 63]
    out[o + 2] = B64_ENC[(n >>> 6) & 63]
    out[o + 3] = B64_ENC[n & 63]
    i += 3
    o += 4
  }
  if (i < len) {
    const a = bytes[i]
    const hasB = i + 1 < len
    const b = hasB ? bytes[i + 1] : 0
    out[o] = B64_ENC[a >>> 2]
    out[o + 1] = B64_ENC[((a & 3) << 4) | (b >>> 4)]
    out[o + 2] = hasB ? B64_ENC[(b & 15) << 2] : 61
    out[o + 3] = 61
  }
  return asciiDecoder.decode(out)
}

export function decodeBase64Fallback(value: string): Uint8Array<ArrayBuffer> {
  const bin = atob(value)
  const len = bin.length
  const out = new Uint8Array(len)
  for (let i = 0; i < len; i++) out[i] = bin.charCodeAt(i)
  return out
}

export const guestEncode = (bytes: Uint8Array): string =>
  hasNativeToBase64 ? (bytes as NativeBase64Uint8Array).toBase64!() : encodeBase64Fallback(bytes)

export const guestDecode = (value: string): Uint8Array<ArrayBuffer> =>
  hasNativeFromBase64 ? (Uint8Array as NativeBase64Ctor).fromBase64!(value) : decodeBase64Fallback(value)

function abortError(signal: AbortSignal): unknown {
  return signal.reason ?? new DOMException('The operation was aborted.', 'AbortError')
}

function raceAbort<T>(promise: Promise<T>, signal?: AbortSignal): Promise<T> {
  if (!signal) return promise
  if (signal.aborted) return Promise.reject(abortError(signal))
  return new Promise<T>((resolve, reject) => {
    const onAbort = () => reject(abortError(signal))
    signal.addEventListener('abort', onAbort, { once: true })
    promise.then(
      (value) => { signal.removeEventListener('abort', onAbort); resolve(value) },
      (error) => { signal.removeEventListener('abort', onAbort); reject(error) },
    )
  })
}

const NOOP = () => {}

// Correlated, bounded requests over the session's own channel. Closing rejects
// every waiter and drops late replies; a replacement never inherits work.
export class GuestOperations {
  private channel: RTCDataChannel | null = null
  private sequence = 0
  private closed = false
  private queued = 0
  private queue: Promise<unknown> = Promise.resolve()
  private pending = new Map<number, { resolve: (value: never) => void; reject: (error: unknown) => void; timer: number }>()
  onReady: (ready: boolean) => void = () => {}
  attach(channel: RTCDataChannel) {
    this.stop()
    this.closed = false
    this.channel = channel
    channel.onopen = () => { if (this.channel === channel) this.onReady(true) }
    channel.onmessage = (event) => {
      if (this.channel !== channel || this.closed || typeof event.data !== 'string' || event.data.length > 65536) return
      try {
        const message = JSON.parse(event.data) as { id: number; result?: never; error?: string }
        const pending = this.pending.get(message.id)
        if (!pending) return
        if (message.error) pending.reject(new Error(message.error.replaceAll('_', ' ')))
        else pending.resolve(message.result!)
      } catch { this.stop() }
    }
    channel.onclose = () => { if (this.channel === channel) this.stop() }
    if (channel.readyState === 'open') this.onReady(true)
  }
  // Optional AbortSignal cancels the local waiter and frees the client queue
  // immediately (allowing transfer.close / upload.cancel to run without waiting
  // for the 12s RPC timeout). The wire protocol has no cancel frame, so an
  // aborted RPC continues settling on the device (2 concurrent slots max).
  call<T = GuestResult>(op: string, args: Record<string, unknown> = {}, signal?: AbortSignal): Promise<T> {
    if (signal?.aborted) return Promise.reject(abortError(signal))
    if (this.queued >= 16) return Promise.reject(new Error('Connection is busy'))
    this.queued++
    const generation = this.channel
    const run = () => new Promise<T>((resolve, reject) => {
      if (signal?.aborted) { reject(abortError(signal)); return }
      if (this.closed || !generation || generation !== this.channel || generation.readyState !== 'open') { reject(new Error('Device connection is closed')); return }
      if (generation.bufferedAmount > 65536) { reject(new Error('Connection is busy')); return }
      const id = ++this.sequence
      const value = JSON.stringify({ id, op, args })
      // Max UTF-8 expansion is 3 bytes per UTF-16 code unit, so strings <= 16384
      // units cannot exceed the 49152-byte RPC limit.
      if (value.length > 16384 && textEncoder.encode(value).length > 49152) { reject(new Error('Request is too large')); return }
      let settled = false
      let timer = 0
      const cleanup = () => {
        this.pending.delete(id)
        clearTimeout(timer)
        signal?.removeEventListener('abort', onAbort)
      }
      const onAbort = () => {
        if (settled) return
        settled = true
        cleanup()
        reject(abortError(signal!))
      }
      const settleResolve = (result: T) => {
        if (settled) return
        settled = true
        cleanup()
        resolve(result)
      }
      const settleReject = (error: unknown) => {
        if (settled) return
        settled = true
        cleanup()
        reject(error)
      }
      timer = window.setTimeout(() => settleReject(new Error('Device did not respond')), 12000)
      this.pending.set(id, { resolve: settleResolve as (value: never) => void, reject: settleReject, timer })
      signal?.addEventListener('abort', onAbort, { once: true })
      try { generation.send(value) } catch { settleReject(new Error('Device connection is closed')) }
    })
    const result = this.queue.then(run, run).finally(() => { this.queued-- })
    this.queue = result.catch(() => {})
    return signal ? raceAbort(result, signal) : result
  }
  async confirmed<T = GuestResult>(operation: string, args: Record<string, unknown> = {}): Promise<T> {
    const result = await this.call<{ token: string }>('confirmation.issue', { operation, args })
    return this.call<T>(operation, { ...args, token: result.token })
  }
  stop() {
    this.closed = true
    const ch = this.channel
    this.channel = null
    if (ch) {
      ch.onopen = NOOP
      ch.onmessage = NOOP
      ch.onclose = NOOP
    }
    for (const pending of Array.from(this.pending.values())) pending.reject(new Error('Access ended'))
    this.pending.clear(); this.onReady(false)
  }
  async read(transfer: GuestTransfer, maxBytes = 64 * 1024 * 1024, signal?: AbortSignal): Promise<Blob> {
    if (transfer.size > maxBytes) { await this.call('transfer.close', { transfer: transfer.transfer }); throw new Error('This preview exceeds the browser memory limit') }
    const chunks: Uint8Array<ArrayBuffer>[] = []
    let offset = 0
    try {
      while (offset < transfer.size) {
        signal?.throwIfAborted()
        const result = await this.call<{ data: string; offset: number; eof: boolean }>('transfer.read', { transfer: transfer.transfer, offset }, signal)
        signal?.throwIfAborted()
        const bytes = guestDecode(result.data)
        if (!bytes.length || result.offset !== offset || offset + bytes.length > transfer.size) throw new Error('Incomplete transfer')
        chunks.push(bytes); offset += bytes.length
      }
      return new Blob(chunks)
    } finally { await this.call('transfer.close', { transfer: transfer.transfer }).catch(() => {}) }
  }
  async save(transfer: GuestTransfer, destination: GuestWriter | (() => Promise<GuestWriter>), signal?: AbortSignal, progress?: (fraction: number) => void) {
    let offset = 0
    let writer: GuestWriter | undefined
    try {
      signal?.throwIfAborted()
      // Opening the destination is part of transfer ownership: a rejected
      // picker writer must still release the admitted device descriptor.
      writer = typeof destination === 'function' ? await destination() : destination
      while (offset < transfer.size) {
        signal?.throwIfAborted()
        const result = await this.call<{ data: string; offset: number }>('transfer.read', { transfer: transfer.transfer, offset }, signal)
        signal?.throwIfAborted()
        const bytes = guestDecode(result.data)
        if (!bytes.length || result.offset !== offset || offset + bytes.length > transfer.size) throw new Error('Incomplete transfer')
        await writer.write(bytes); offset += bytes.length; progress?.(transfer.size ? offset / transfer.size : 1)
      }
      signal?.throwIfAborted(); await writer.close()
    } catch (error) { await writer?.abort().catch(() => {}); throw error }
    finally { await this.call('transfer.close', { transfer: transfer.transfer }).catch(() => {}) }
  }
  async upload(file: File, path: string, overwrite: boolean, signal?: AbortSignal, progress?: (fraction: number) => void) {
    await this.call('files.upload.begin', { path, size: file.size, overwrite })
    try {
      for (let offset = 0; offset < file.size; offset += 24576) {
        signal?.throwIfAborted()
        const bytes = new Uint8Array(await file.slice(offset, offset + 24576).arrayBuffer())
        await this.call('files.upload.chunk', { offset, data: guestEncode(bytes) }, signal)
        progress?.(Math.min(1, (offset + bytes.length) / file.size))
      }
      signal?.throwIfAborted(); await this.call('files.upload.commit')
    } catch (error) { await this.call('files.upload.cancel').catch(() => {}); throw error }
  }
}
