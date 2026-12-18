// P2P file transfer over the WebRTC "files" DataChannel. In-memory fetches are
// reserved for bounded previews and browser-side processing; normal downloads
// use the streaming HTTP tunnel in rctl.ts. Wire protocol (device/daemon mirror):
//   fetch:    send {op:get,path} -> recv {op:get_meta,name,size}, binary chunks,
//             {op:get_eof}
//   upload:   send {op:put,path,size}, 64KB binary chunks, {op:put_eof}
//             -> recv {op:put_ok}
//   errors:   {op:err,msg}
// Faithful port of the vanilla setupFilesChannel/fileCtrl/fDownloadDC/fUploadDC.

export type TransferStatus = { text: string; kind: 'idle' | 'down' | 'up' | 'err' }

export function fmtSize(n: number): string {
  return n < 1024 ? n + ' B' : n < 1048576 ? (n / 1024).toFixed(0) + ' KB' : (n / 1048576).toFixed(1) + ' MB'
}

// Trigger a browser download of a Blob. Caller should invoke this synchronously
// within (or in the gesture's async continuation of) a user click -- Safari only
// permits programmatic downloads while the user activation is live, which is why
// downloads must be driven from the click handler, not the channel's onmessage.
// The anchor is also appended to the document: Safari/Firefox ignore click() on a
// detached element (Chrome allows it).
export function saveBlobToFile(blob: Blob, name: string) {
  const u = URL.createObjectURL(blob)
  const a = document.createElement('a')
  a.href = u
  a.download = name
  document.body.appendChild(a)
  a.click()
  a.remove()
  setTimeout(() => URL.revokeObjectURL(u), 1500)
}

const CHUNK = 64 * 1024
const BACKPRESSURE = 512 << 10 // keep <=512KB in flight (SCTP bufferbloat guard)
const BACKPRESSURE_LOW = 128 << 10
const STATUS_THROTTLE_MS = 60
const NOOP = () => {}

export class FileTransfer {
  private ch: RTCDataChannel | null = null
  private dl: { name: string; size: number; got: number; parts: ArrayBuffer[]; lastPct: number; lastEmit: number } | null = null
  private ul: { name: string; size: number } | null = null
  private dlResolve: ((b: Blob) => void) | null = null // set when fetch()ing to memory instead of downloading
  private dlReject: ((e: Error) => void) | null = null
  private drainWake: (() => void) | null = null
  onStatus: (s: TransferStatus) => void = () => {}
  onDone: () => void = () => {} // refresh the listing after an upload completes

  attach(ch: RTCDataChannel) {
    if (this.ch === ch) return
    const prev = this.ch
    if (prev) {
      prev.onmessage = NOOP
      prev.onclose = NOOP
      prev.onbufferedamountlow = NOOP
    }
    this.failPending('files channel replaced')
    this.ch = ch
    ch.binaryType = 'arraybuffer'
    try {
      ch.bufferedAmountLowThreshold = BACKPRESSURE_LOW
    } catch {
      /* optional in older implementations / test doubles */
    }
    ch.onmessage = (ev) => {
      if (this.ch === ch) this.onMessage(ev)
    }
    ch.onclose = () => {
      if (this.ch !== ch) return
      ch.onmessage = NOOP
      ch.onclose = NOOP
      ch.onbufferedamountlow = NOOP
      this.ch = null
      this.failPending('files channel closed')
      this.status('', 'idle')
    }
  }

  private failPending(reason: string) {
    this.dl = null
    this.ul = null
    const reject = this.dlReject
    this.dlResolve = null
    this.dlReject = null
    if (reject) reject(new Error(reason))
    const wake = this.drainWake
    this.drainWake = null
    if (wake) wake()
  }

  ready() {
    return !!this.ch && this.ch.readyState === 'open'
  }

  dispose() {
    const ch = this.ch
    this.ch = null
    if (ch) {
      ch.onmessage = NOOP
      ch.onclose = NOOP
      ch.onbufferedamountlow = NOOP
    }
    this.failPending('files channel closed')
  }

  private status(text: string, kind: TransferStatus['kind']) {
    this.onStatus({ text, kind })
  }

  private onMessage(ev: MessageEvent) {
    if (typeof ev.data === 'string') {
      try {
        this.ctrl(JSON.parse(ev.data))
      } catch {
        /* ignore */
      }
      return
    }
    if (this.dl) {
      const buf = ev.data as ArrayBuffer
      this.dl.parts.push(buf)
      this.dl.got += buf.byteLength
      const now = performance.now()
      if (this.dl.size) {
        const pct = Math.floor((this.dl.got / this.dl.size) * 100)
        if (pct !== this.dl.lastPct && (pct === 100 || now - this.dl.lastEmit >= STATUS_THROTTLE_MS)) {
          this.dl.lastPct = pct
          this.dl.lastEmit = now
          this.status(`↓ ${this.dl.name} ${pct}%`, 'down')
        }
      } else if (now - this.dl.lastEmit >= STATUS_THROTTLE_MS) {
        this.dl.lastEmit = now
        this.status(`↓ ${this.dl.name} ${fmtSize(this.dl.got)}`, 'down')
      }
    }
  }

  private ctrl(m: { op?: string; name?: string; size?: number; msg?: string }) {
    if (m.op === 'get_meta') {
      this.dl = { name: m.name || 'file', size: m.size || 0, got: 0, parts: [], lastPct: 0, lastEmit: performance.now() }
      this.status(`↓ ${this.dl.name} 0%`, 'down')
    } else if (m.op === 'get_eof') {
      if (this.dl) {
        const { parts } = this.dl
        const resolve = this.dlResolve
        this.dl = null
        this.dlResolve = null
        this.dlReject = null
        this.status('', 'idle')
        if (resolve) resolve(new Blob(parts))
      }
    } else if (m.op === 'put_ok') {
      this.ul = null
      this.status('', 'idle')
      this.onDone()
    } else if (m.op === 'err') {
      this.dl = null
      this.ul = null
      const reject = this.dlReject
      this.dlResolve = null
      this.dlReject = null
      if (reject) reject(new Error(m.msg || 'error'))
      const wake = this.drainWake
      this.drainWake = null
      if (wake) wake()
      this.status(`⚠ ${m.msg || 'error'}`, 'err')
    }
  }

  // Fetch a file into memory over the P2P channel (preview, not download). Used for
  // camera/screenshot images the relay WebSocket can't carry. Rejects if the channel
  // is busy/closed or the device errors; resolves with the Blob on completion.
  fetch(path: string): Promise<Blob> {
    return new Promise((resolve, reject) => {
      const ch = this.ch
      if (!ch || ch.readyState !== 'open' || this.dl) {
        reject(new Error('files channel busy'))
        return
      }
      this.dl = { name: '', size: 0, got: 0, parts: [], lastPct: -1, lastEmit: 0 }
      this.dlResolve = resolve
      this.dlReject = reject
      try {
        ch.send(JSON.stringify({ op: 'get', path }))
      } catch (error) {
        this.dl = null
        this.dlResolve = null
        this.dlReject = null
        reject(error instanceof Error ? error : new Error('files channel send failed'))
      }
    })
  }

  private waitForDrain(ch: RTCDataChannel): Promise<void> {
    return new Promise((resolve) => {
      let settled = false
      const done = () => {
        if (settled) return
        settled = true
        clearTimeout(fallback)
        if (this.drainWake === done) this.drainWake = null
        if (ch.onbufferedamountlow === done) ch.onbufferedamountlow = null
        resolve()
      }
      this.drainWake = done
      ch.onbufferedamountlow = done
      // Safety fallback in case a browser/test double doesn't fire bufferedamountlow.
      const fallback = setTimeout(done, 16)
    })
  }

  async upload(file: File, destPath: string): Promise<boolean> {
    const ch = this.ch
    if (!ch || ch.readyState !== 'open' || this.ul) return false
    const ul = { name: file.name, size: file.size }
    this.ul = ul
    const abortIfStale = () => {
      if (this.ch === ch && this.ul === ul && ch.readyState === 'open') return false
      if (this.ul === ul) {
        this.ul = null
        this.status('⚠ upload interrupted', 'err')
      }
      return true
    }
    try {
      ch.send(JSON.stringify({ op: 'put', path: destPath, size: file.size }))
      let off = 0
      let lastPct = -1
      let lastEmit = 0
      while (off < file.size) {
        while (this.ch === ch && this.ul === ul && ch.readyState === 'open' && ch.bufferedAmount > BACKPRESSURE) {
          await this.waitForDrain(ch)
        }
        if (abortIfStale()) return false
        const buf = await file.slice(off, off + CHUNK).arrayBuffer()
        if (abortIfStale()) return false
        ch.send(buf)
        off += buf.byteLength
        const pct = file.size ? Math.floor((off / file.size) * 100) : 100
        const now = performance.now()
        if (pct !== lastPct && (pct === 100 || now - lastEmit >= STATUS_THROTTLE_MS)) {
          lastPct = pct
          lastEmit = now
          this.status(`↑ ${file.name} ${pct}%`, 'up')
        }
      }
      if (abortIfStale()) return false
      ch.send(JSON.stringify({ op: 'put_eof' }))
      return true
    } catch {
      if (this.ul === ul) {
        this.ul = null
        this.status('⚠ upload failed', 'err')
      }
      return false
    }
  }
}
