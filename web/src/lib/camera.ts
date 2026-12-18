import { GUEST_ACCESS, RELAY_MODE, signalWS } from './rctl'

type CameraTransportCallbacks = {
  onState?: (state: string) => void
}

const NOOP = () => {}

export class CameraTransport {
  private video: HTMLVideoElement
  private callbacks: CameraTransportCallbacks
  private pc: RTCPeerConnection | null = null
  private ws: WebSocket | null = null
  private stopped = true
  private retry = 0
  private disconnectGrace = 0
  private frameWatchdog = 0
  private generation = 0
  private expectedLive = false
  private lastVideoTime = 0
  private lastFrameAt = 0

  constructor(video: HTMLVideoElement, callbacks: CameraTransportCallbacks = {}) {
    this.video = video
    this.callbacks = callbacks
  }

  start() {
    this.stopped = false
    this.retry = 0
    this.expectedLive = false
    this.lastVideoTime = this.video.currentTime
    this.lastFrameAt = performance.now()
    if (this.frameWatchdog) window.clearInterval(this.frameWatchdog)
    this.frameWatchdog = window.setInterval(() => this.checkFrames(), 2000)
    this.connect()
  }

  setExpectedLive(expected: boolean) {
    if (expected === this.expectedLive) return
    this.expectedLive = expected
    this.lastVideoTime = this.video.currentTime
    this.lastFrameAt = performance.now()
  }

  private teardownLinks() {
    const ws = this.ws
    this.ws = null
    if (ws) {
      ws.onmessage = NOOP
      ws.onerror = NOOP
      ws.onclose = NOOP
      try { ws.close() } catch { /* ignore */ }
    }
    const pc = this.pc
    this.pc = null
    if (pc) {
      pc.ontrack = NOOP
      pc.onicecandidate = NOOP
      pc.onconnectionstatechange = NOOP
      try { pc.close() } catch { /* ignore */ }
    }
  }

  stop() {
    this.stopped = true
    this.generation++
    if (this.retry) window.clearTimeout(this.retry)
    if (this.disconnectGrace) window.clearTimeout(this.disconnectGrace)
    if (this.frameWatchdog) window.clearInterval(this.frameWatchdog)
    this.retry = 0
    this.disconnectGrace = 0
    this.frameWatchdog = 0
    this.expectedLive = false
    this.teardownLinks()
    try { this.video.pause?.() } catch { /* ignore */ }
    this.video.srcObject = null
  }

  private scheduleReconnect() {
    if (GUEST_ACCESS) { this.stop(); this.callbacks.onState?.('Camera disconnected'); return }
    if (this.stopped || this.retry) return
    this.callbacks.onState?.('reconnecting')
    this.retry = window.setTimeout(() => {
      this.retry = 0
      this.connect()
    }, 1200)
  }

  private checkFrames() {
    if (this.stopped || !this.expectedLive) return
    const now = performance.now()
    const current = this.video.currentTime
    if (current > this.lastVideoTime + 0.001) {
      this.lastVideoTime = current
      this.lastFrameAt = now
      return
    }
    const state = this.pc?.connectionState
    if (state === 'connected' && now - this.lastFrameAt > 8000)
      this.scheduleReconnect()
    else if ((!state || state === 'new' || state === 'connecting') && now - this.lastFrameAt > 30000)
      this.scheduleReconnect()
  }

  private connect() {
    if (this.stopped) return
    const generation = ++this.generation
    if (this.disconnectGrace) window.clearTimeout(this.disconnectGrace)
    this.disconnectGrace = 0
    this.teardownLinks()
    this.lastVideoTime = this.video.currentTime
    this.lastFrameAt = performance.now()
    this.callbacks.onState?.('connecting')

    let remoteReady = false
    const pending: RTCIceCandidateInit[] = []
    const proto = location.protocol === 'https:' ? 'wss' : 'ws'
    const url = RELAY_MODE ? signalWS('camera') : `${proto}://${location.host}/ws/signal?media=camera`
    const ws = new WebSocket(url)
    this.ws = ws

    const createPeer = (iceServers: RTCIceServer[] = []) => {
      const pc = new RTCPeerConnection({ iceServers, ...(GUEST_ACCESS ? { iceTransportPolicy: GUEST_ACCESS.allow_direct ? 'all' as const : 'relay' as const } : {}) })
      this.pc = pc
      pc.ontrack = (event) => {
        if (generation !== this.generation) return
        this.video.srcObject = event.streams[0] || new MediaStream([event.track])
        this.lastVideoTime = this.video.currentTime
        this.lastFrameAt = performance.now()
        this.video.play().catch(() => {})
        this.callbacks.onState?.('live')
      }
      pc.onicecandidate = (event) => {
        if (event.candidate?.candidate && generation === this.generation && this.pc === pc && ws.readyState === WebSocket.OPEN)
          ws.send(JSON.stringify({
            kind: 'candidate',
            payload: { candidate: event.candidate.candidate, mid: event.candidate.sdpMid || '0' },
          }))
      }
      pc.onconnectionstatechange = () => {
        if (generation !== this.generation) return
        if (pc.connectionState === 'failed' || pc.connectionState === 'closed') {
          if (this.disconnectGrace) window.clearTimeout(this.disconnectGrace)
          this.disconnectGrace = 0
          this.scheduleReconnect()
        } else if (pc.connectionState === 'disconnected') {
          if (!this.disconnectGrace) {
            this.callbacks.onState?.('reconnecting')
            this.disconnectGrace = window.setTimeout(() => {
              this.disconnectGrace = 0
              if (generation === this.generation && pc.connectionState === 'disconnected')
                this.scheduleReconnect()
            }, 4000)
          }
        } else if (pc.connectionState === 'connected') {
          this.lastFrameAt = performance.now()
          if (this.disconnectGrace) window.clearTimeout(this.disconnectGrace)
          this.disconnectGrace = 0
          this.callbacks.onState?.('connected')
        }
      }

      return pc
    }

    ws.onmessage = async (event) => {
      if (generation !== this.generation) return
      let message: { kind?: string; payload?: unknown }
      try {
        message = JSON.parse(event.data)
      } catch {
        return
      }
      if (message.kind === 'ready') {
        if (this.pc) return
        try {
          createPeer(Array.isArray(message.payload) ? message.payload as RTCIceServer[] : [])
        } catch {
          this.scheduleReconnect()
        }
      } else if (message.kind === 'offer') {
        try {
          if (GUEST_ACCESS && !this.pc) { this.scheduleReconnect(); return }
          const pc = this.pc || createPeer()
          const payload = message.payload as { sdp: string }
          await pc.setRemoteDescription({ type: 'offer', sdp: payload.sdp })
          if (this.stopped || generation !== this.generation) return
          remoteReady = true
          for (const candidate of pending.splice(0)) {
            if (this.stopped || generation !== this.generation) return
            await pc.addIceCandidate(candidate).catch(() => {})
          }
          if (this.stopped || generation !== this.generation) return
          const answer = await pc.createAnswer()
          await pc.setLocalDescription(answer)
          if (this.stopped || generation !== this.generation || ws.readyState !== WebSocket.OPEN) return
          ws.send(JSON.stringify({ kind: 'answer', payload: { sdp: pc.localDescription?.sdp || '' } }))
        } catch {
          this.scheduleReconnect()
        }
      } else if (message.kind === 'candidate') {
        const payload = message.payload as { candidate?: string; mid?: string }
        const candidate = {
          candidate: (payload.candidate || '').replace(/^a=/, ''),
          sdpMid: payload.mid || '0',
        }
        if (remoteReady) await this.pc?.addIceCandidate(candidate).catch(() => {})
        else if (pending.length < 128) pending.push(candidate)
      }
    }
    ws.onerror = () => { if (generation === this.generation) this.scheduleReconnect() }
    ws.onclose = () => {
      if (generation === this.generation) this.scheduleReconnect()
    }
  }
}
