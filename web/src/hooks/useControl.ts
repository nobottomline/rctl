import { useCallback, useEffect, useMemo, useRef, useState, type RefObject } from 'react'
import { ControlEngine, codeToUsage, type MacroEvent } from '../lib/engine'
import { KeyboardState } from '../lib/keyboardState'
import { GameKeyboard, validateKeyboardResponse, type GameKeyboardStatus } from '../lib/gameKeyboard'
import { GamePointer, pointerCaptureUnavailable, pointerWheelDelta, type PointerStatus } from '../lib/gamePointer'
import { AudioPlayer } from '../lib/audio'
import { FileTransfer, saveBlobToFile } from '../lib/files'
import { MicTalk, micSupported } from '../lib/mic'
import { api, apiJSON } from '../lib/rctl'
import { macroScript } from '../lib/macroPlayback'
import { closeOverlays } from '../lib/overlays'

const REC_PATH = '/var/mobile/rctl/mic-recording.m4a'
const MIC_SUPPORTED = micSupported()
const POINTER_LOCK_SUPPORTED = typeof document !== 'undefined' && typeof document.body?.requestPointerLock === 'function'

// Wires the imperative ControlEngine to React: creates it against the stage +
// canvas elements, attaches pointer/keyboard input + window resize, and surfaces
// status/orientation + action callbacks. All the delicate behavior lives in the
// engine; this hook is just the React lifecycle + DOM event plumbing.
export function useControl(
  stageRef: RefObject<HTMLDivElement | null>,
  canvasRef: RefObject<HTMLCanvasElement | null>,
) {
  const [status, setStatus] = useState('connecting…')
  const [orient, setOrient] = useState<{ o: number; manual: boolean }>({ o: 1, manual: false })
  const engineRef = useRef<ControlEngine | null>(null)
  const gameKeyboardRef = useRef<GameKeyboard | null>(null)
  const textKeyboardRef = useRef<KeyboardState | null>(null)
  const [keyboardStatus, setKeyboardStatus] = useState<GameKeyboardStatus>({ mode: 'text' })
  const gamePointerRef = useRef<GamePointer | null>(null)
  const [pointerStatus, setPointerStatus] = useState<PointerStatus>({ mode: 'idle', available: false })
  // Lazy-init once per mount (useRef(new ...) would allocate discarded instances on every render).
  const [audio] = useState(() => new AudioPlayer())
  const [filesTransfer] = useState(() => new FileTransfer())
  const [mic] = useState(() => new MicTalk())
  const [roomMic] = useState(() => new AudioPlayer(3)) // the iPad's own mic, run a bit louder (raw input is quiet)
  const mountedRef = useRef(true)
  const disposeTimerRef = useRef(0)
  const speakerBusyRef = useRef(false)
  const [talking, setTalking] = useState(false)
  const [talkPending, setTalkPending] = useState(false)
  const [talkError, setTalkError] = useState('')
  const [talkMode, setTalkMode] = useState<'speaker' | 'mic' | 'both'>('speaker')
  const talkModeSeq = useRef(0)
  const [listeningMic, setListeningMic] = useState(false)
  const listenMicBusy = useRef(false)
  const [micRec, setMicRec] = useState({ recording: false, seconds: 0, bytes: 0 })
  const recBlob = useRef<{ bytes: number; blob: Blob } | null>(null) // the fetched .m4a, cached for instant re-save
  const [savingRec, setSavingRec] = useState(false)
  const savingRecRef = useRef(false)
  const [micRecordError, setMicRecordError] = useState('')
  const [micRecordBusy, setMicRecordBusy] = useState(false)
  const micMutation = useRef(false)
  const [listening, setListening] = useState(false)
  const [audioBusy, setAudioBusy] = useState(false)
  const audioBusyRef = useRef(false)
  const [deviceSpeaker, setDeviceSpeaker] = useState(true)
  const [brightness, setBrightness] = useState(0.5)
  const brBusy = useRef(false)
  const brPend = useRef<number | null>(null)
  const [recMode, setRecMode] = useState<'idle' | 'recording' | 'paused' | 'playing' | 'pausing' | 'play-paused'>('idle')
  const [macroLen, setMacroLen] = useState(0)
  const macroRef = useRef<MacroEvent[]>([])

  useEffect(() => {
    mountedRef.current = true
    const ac = new AbortController()
    apiJSON<{ mode?: 'speaker' | 'mic' | 'both' }>('/v1/talk_route', { signal: ac.signal }).then((response) => {
      if (!ac.signal.aborted && response?.mode) setTalkMode(response.mode)
    })
    return () => {
      mountedRef.current = false
      ac.abort()
    }
  }, [])

  const changeTalkMode = useCallback(async (mode: 'speaker' | 'mic' | 'both') => {
    const seq = ++talkModeSeq.current
    const response = await apiJSON<{ mode?: 'speaker' | 'mic' | 'both' }>(`/v1/talk_route?mode=${mode}`)
    if (mountedRef.current && seq === talkModeSeq.current && response?.mode) setTalkMode(response.mode)
  }, [])

  useEffect(() => {
    if (disposeTimerRef.current) {
      clearTimeout(disposeTimerRef.current)
      disposeTimerRef.current = 0
    }
    const stage = stageRef.current
    const canvas = canvasRef.current
    if (!stage || !canvas) return

    const pointer = new GamePointer(next => {
      setPointerStatus((prev) =>
        prev.mode === next.mode && prev.available === next.available && prev.error === next.error ? prev : next,
      )
      if ((next.mode === 'idle' || next.mode === 'error') && document.pointerLockElement === stage) document.exitPointerLock()
    })
    gamePointerRef.current = pointer

    const video = document.createElement('video')
    const engine = new ControlEngine(stage, canvas, video, {
      onStatus: setStatus,
      onOrient: (o, manual) => setOrient((prev) => (prev.o === o && prev.manual === manual ? prev : { o, manual })),
      onAudioChannel: (ch) => audio.attach(ch),
      onFilesChannel: (ch) => filesTransfer.attach(ch),
      onMicChannel: (ch) => mic.attach(ch),
      onRoomMicChannel: (ch) => roomMic.attach(ch),
      onPointerChannel: (ch) => pointer.attach(ch),
    })
    mic.onState = setTalking
    mic.onPending = setTalkPending
    mic.onError = setTalkError
    engineRef.current = engine
    engine.start()

    // ---- multitouch: each active pointer (finger) gets its own index 0..10 ----
    const ptrs = new Map<number, { finger: number; lastMove: number; lastX: number; lastY: number }>()
    const allocFinger = () => {
      let used = 0
      for (const p of ptrs.values()) used |= 1 << p.finger
      for (let i = 0; i < 11; i++) if ((used & (1 << i)) === 0) return i
      return 0
    }
    const releaseTouches = () => {
      for (const [id, p] of ptrs) {
        engine.sendTouchAt(2, p.lastX, p.lastY, p.finger)
        try { stage.releasePointerCapture(id) } catch { /* pointer already ended */ }
      }
      ptrs.clear()
    }
    const onDown = (e: PointerEvent) => {
      stage.focus({ preventScroll: true })
      if (document.pointerLockElement === stage) return
      const f = allocFinger()
      ptrs.set(e.pointerId, { finger: f, lastMove: 0, lastX: e.clientX, lastY: e.clientY })
      try {
        stage.setPointerCapture(e.pointerId)
      } catch {
        /* ignore */
      }
      engine.sendTouchAt(0, e.clientX, e.clientY, f)
      e.preventDefault()
    }
    const onMove = (e: PointerEvent) => {
      if (document.pointerLockElement === stage) return
      const p = ptrs.get(e.pointerId)
      if (!p) return
      p.lastX = e.clientX
      p.lastY = e.clientY
      const now = performance.now()
      if (now - p.lastMove < 16) return // ~60fps cap, mirrors the vanilla page
      p.lastMove = now
      engine.sendTouchAt(1, e.clientX, e.clientY, p.finger)
      e.preventDefault()
    }
    const onUp = (e: PointerEvent) => {
      if (document.pointerLockElement === stage) return
      const p = ptrs.get(e.pointerId)
      if (!p) return
      ptrs.delete(e.pointerId)
      engine.sendTouchAt(2, e.clientX, e.clientY, p.finger)
      e.preventDefault()
    }
    stage.addEventListener('pointerdown', onDown)
    stage.addEventListener('pointermove', onMove)
    stage.addEventListener('pointerup', onUp)
    stage.addEventListener('pointercancel', onUp)

    const onMouseMove = (e: MouseEvent) => {
      if (document.pointerLockElement === stage) pointer.move(e.movementX, e.movementY)
    }
    // Pointer Events only emit down/up for the first/last held mouse button.
    // Mouse Events preserve each transition in left+right button combinations.
    const onMouseDown = (e: MouseEvent) => {
      if (document.pointerLockElement === stage) { pointer.button(e.button, true); e.preventDefault() }
    }
    const onMouseUp = (e: MouseEvent) => {
      if (document.pointerLockElement === stage) { pointer.button(e.button, false); e.preventDefault() }
    }
    const onWheel = (e: WheelEvent) => {
      if (document.pointerLockElement !== stage) return
      e.preventDefault()
      pointer.move(0, 0, pointerWheelDelta(e.deltaY, e.deltaMode))
    }
    const onContextMenu = (e: Event) => { if (document.pointerLockElement === stage) e.preventDefault() }
    const onPointerLock = () => {
      if (document.pointerLockElement === stage) {
        releaseTouches()
        closeOverlays()
        stage.focus({ preventScroll: true })
        void pointer.start()
      } else {
        if (pointer.status.mode === 'active' || pointer.status.mode === 'connecting') pointer.stop()
        gameKeyboardRef.current?.releaseKeys()
      }
    }
    const onPointerError = () => pointer.stop('Mouse capture was denied by the browser')
    document.addEventListener('pointerlockchange', onPointerLock)
    document.addEventListener('pointerlockerror', onPointerError)
    document.addEventListener('mousemove', onMouseMove)
    document.addEventListener('mousedown', onMouseDown)
    document.addEventListener('mouseup', onMouseUp)
    stage.addEventListener('wheel', onWheel, { passive: false })
    stage.addEventListener('contextmenu', onContextMenu)

    // ---- keyboard: preserve local form/menu navigation and release on blur ----
    const keyboard = new KeyboardState((usage, down) => engine.key(usage, down))
    textKeyboardRef.current = keyboard
    const gameKeyboard = new GameKeyboard(async (body) => {
      const abort = new AbortController()
      const timeout = setTimeout(() => abort.abort(), 1000)
      try {
        const response = await api('/v1/keyboard', {
          method: 'POST', headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify(body), signal: abort.signal, keepalive: body.action === 'release',
        })
        const result: unknown = await response.json()
        validateKeyboardResponse(result, body.action)
        if (!response.ok) throw new Error('keyboard_unavailable')
      } finally { clearTimeout(timeout) }
    }, setKeyboardStatus)
    gameKeyboardRef.current = gameKeyboard
    const inField = (t: EventTarget | null) => {
      return t instanceof HTMLElement && (
        t.isContentEditable || !!t.closest('input, textarea, select, button, a, [role="dialog"], [role="menu"], [data-local-ui]')
      )
    }
    const onKeyDown = (e: KeyboardEvent) => {
      if (document.pointerLockElement === stage && e.code === 'Escape') return
      if (e.defaultPrevented || e.isComposing || inField(e.target)) return
      const u = codeToUsage(e.code)
      if (!u) return
      e.preventDefault()
      if (gameKeyboard.enabled) gameKeyboard.down(u, e.repeat)
      else keyboard.down(u, e.repeat)
    }
    const onKeyUp = (e: KeyboardEvent) => {
      const u = codeToUsage(e.code)
      if (!u) return
      // A forwarded modifier must be released even when focus has moved to UI.
      const released = gameKeyboard.enabled ? gameKeyboard.up(u) : keyboard.up(u)
      if (released && !inField(e.target)) e.preventDefault()
    }
    const releaseKeys = () => { releaseTouches(); keyboard.release(); gameKeyboard.releaseKeys(); pointer.stop() }
    const stopKeyboard = () => { releaseTouches(); keyboard.release(); gameKeyboard.stop(); pointer.stop() }
    const onVisibility = () => { if (document.hidden) stopKeyboard() }
    const onFocus = (e: FocusEvent) => { if (inField(e.target)) releaseKeys() }
    addEventListener('keydown', onKeyDown)
    addEventListener('keyup', onKeyUp)
    addEventListener('blur', releaseKeys)
    addEventListener('pagehide', stopKeyboard)
    addEventListener('focusin', onFocus)
    document.addEventListener('visibilitychange', onVisibility)

    // The stage is not the window: the rail, the split panel and the soft
    // keyboard all resize it, so the picture refits (and input remaps) on the
    // stage's own size changes.
    const onResize = () => engine.applyOrient()
    addEventListener('resize', onResize)
    const stageSize = new ResizeObserver(onResize)
    stageSize.observe(stage)

    return () => {
      audio.mute()
      roomMic.mute()
      mic.stop()
      stopKeyboard()
      pointer.detach()
      gamePointerRef.current = null
      engine.stop()
      stage.removeEventListener('pointerdown', onDown)
      stage.removeEventListener('pointermove', onMove)
      stage.removeEventListener('pointerup', onUp)
      stage.removeEventListener('pointercancel', onUp)
      document.removeEventListener('pointerlockchange', onPointerLock)
      document.removeEventListener('pointerlockerror', onPointerError)
      document.removeEventListener('mousemove', onMouseMove)
      document.removeEventListener('mousedown', onMouseDown)
      document.removeEventListener('mouseup', onMouseUp)
      stage.removeEventListener('wheel', onWheel)
      stage.removeEventListener('contextmenu', onContextMenu)
      removeEventListener('keydown', onKeyDown)
      removeEventListener('keyup', onKeyUp)
      removeEventListener('blur', releaseKeys)
      removeEventListener('pagehide', stopKeyboard)
      removeEventListener('focusin', onFocus)
      document.removeEventListener('visibilitychange', onVisibility)
      removeEventListener('resize', onResize)
      stageSize.disconnect()
      try {
        video.remove()
      } catch {
        /* ignore */
      }
      if (engineRef.current === engine) engineRef.current = null
      gameKeyboardRef.current = null
      textKeyboardRef.current = null
      // Defer AudioContext/channel disposal past StrictMode's immediate dev remount.
      disposeTimerRef.current = window.setTimeout(() => {
        disposeTimerRef.current = 0
        if (!engineRef.current) {
          audio.dispose()
          roomMic.dispose()
          mic.dispose()
          filesTransfer.dispose()
        }
      }, 0)
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [])

  // Brightness: read the device's current backlight once, then set it (coalescing
  // while a request is in flight so dragging the slider can't flood rctld).
  useEffect(() => {
    const ac = new AbortController()
    apiJSON<{ brightness?: number }>('/v1/deviceinfo', { signal: ac.signal }).then((j) => {
      if (!ac.signal.aborted && j && typeof j.brightness === 'number') setBrightness(j.brightness)
    })
    return () => {
      ac.abort()
      brPend.current = null
    }
  }, [])
  const sendBr = useCallback((v: number) => {
    if (brBusy.current) {
      brPend.current = v
      return
    }
    brBusy.current = true
    api(`/v1/brightness?v=${v.toFixed(3)}`)
      .catch(() => {})
      .finally(() => {
        brBusy.current = false
        if (mountedRef.current && brPend.current != null) {
          const p = brPend.current
          brPend.current = null
          sendBr(p)
        }
      })
  }, [])
  const changeBrightness = useCallback((v: number) => {
    setBrightness(v)
    sendBr(v)
  }, [sendBr])

  // Record / replay a touch+key macro (captured in the engine's input layer) as a
  // small state machine: idle · recording · paused · playing.
  const startRecord = useCallback(() => {
    const eng = engineRef.current
    if (!eng) return
    gameKeyboardRef.current?.stop()
    gamePointerRef.current?.stop()
    eng.recordStart() // cancels any in-flight playback internally
    setMacroLen(0)
    setRecMode('recording')
  }, [])
  const pauseRecord = useCallback(() => {
    engineRef.current?.recordPause()
    setRecMode('paused')
  }, [])
  const resumeRecord = useCallback(() => {
    gameKeyboardRef.current?.stop()
    gamePointerRef.current?.stop()
    engineRef.current?.recordResume()
    setRecMode('recording')
  }, [])
  const stopRecord = useCallback(() => {
    const eng = engineRef.current
    if (!eng) return
    const m = eng.recordStop()
    macroRef.current = m
    setMacroLen(m.length)
    setRecMode('idle')
  }, [])
  const playMacro = useCallback(async () => {
    const eng = engineRef.current
    if (!eng || !macroRef.current.length) return
    gameKeyboardRef.current?.stop()
    gamePointerRef.current?.stop()
    setRecMode('playing')
    await eng.play(macroRef.current, (state) => setRecMode((current) =>
      current === 'playing' || current === 'pausing' || current === 'play-paused' ? state : current))
    // only fall back to idle if we're still the active playback (a fresh record
    // may have taken over and switched the mode)
    setRecMode((m) => (m === 'playing' ? 'idle' : m))
  }, [])
  const stopPlay = useCallback(() => engineRef.current?.stopPlay(), [])
  const pausePlay = useCallback(() => engineRef.current?.pausePlay(), [])
  const resumePlay = useCallback(() => engineRef.current?.resumePlay(), [])
  const exportScript = useCallback(
    () => saveBlobToFile(new Blob([JSON.stringify(macroScript(macroRef.current), null, 2)], { type: 'application/json' }), 'rctl-macro.json'),
    [],
  )

  // Best-quality screenshot: a full-res lossless PNG straight from the device's
  // capture surface (/v1/screenshot). Falls back to the local <video> frame
  // (downscaled + H.264, the stream's quality) only if the device can't oblige.
  const captureScreenshot = useCallback(async () => {
    const eng = engineRef.current
    if (!eng) throw new Error('Device is not connected.')
    try {
      const r = await api('/v1/screenshot')
      if (r.ok) {
        return await eng.orientedBlob(await r.blob())
      }
    } catch {
      /* fall through to the local capture */
    }
    return eng.screenshot()
  }, [])

  // Listen toggle: start browser playback (needs this user gesture to unblock
  // autoplay) AND tell the device to begin capturing + sending Opus. Either part
  // failing reverts the whole toggle so the UI never lies about being live.
  const toggleListen = useCallback(async () => {
    if (audioBusyRef.current) return
    audioBusyRef.current = true
    setAudioBusy(true)
    const next = !listening
    try {
      if (next && !(await audio.resume())) throw new Error('audioctx')
      const r = await api(`/v1/audio_capture?on=${next ? 1 : 0}`)
      if (!r.ok) throw new Error('capture')
      if (!next) audio.mute()
      if (mountedRef.current) setListening(next)
    } catch {
      audio.mute()
      if (mountedRef.current) setListening(false)
    } finally {
      audioBusyRef.current = false
      if (mountedRef.current) setAudioBusy(false)
    }
  }, [audio, listening])

  // Mute/unmute the iPad's own speaker (capture happens before output, so browser
  // playback keeps working with the device silent).
  const toggleSpeaker = useCallback(async () => {
    if (speakerBusyRef.current) return
    speakerBusyRef.current = true
    try {
      const next = !deviceSpeaker
      const r = await api(`/v1/audio_output?device=${next ? 1 : 0}`)
      if (!r.ok) return
      const j = (await r.json()) as { device?: boolean }
      if (mountedRef.current) setDeviceSpeaker(!!j.device)
    } catch {
      /* ignore */
    } finally {
      speakerBusyRef.current = false
    }
  }, [deviceSpeaker])

  // Mic recording lives on the device (it keeps recording after the browser leaves),
  // so the truth is the daemon's status. Poll it: fast while recording (live timer),
  // slow otherwise. Pause while tab is hidden and skip state updates when unchanged.
  useEffect(() => {
    let alive = true
    let inFlight = false
    let ac: AbortController | null = null
    const tick = async () => {
      if (!alive || inFlight || document.hidden) return
      inFlight = true
      ac = new AbortController()
      try {
        const j = await apiJSON<{ recording?: boolean; seconds?: number; bytes?: number }>('/v1/mic_record', { signal: ac.signal })
        if (alive && !micMutation.current && j) {
          const recording = !!j.recording
          const seconds = j.seconds || 0
          const bytes = j.bytes || 0
          setMicRec((prev) =>
            prev.recording === recording && prev.seconds === seconds && prev.bytes === bytes
              ? prev
              : { recording, seconds, bytes },
          )
        }
      } catch {
        /* ignore */
      } finally {
        inFlight = false
      }
    }
    const onVisibility = () => {
      if (!document.hidden) void tick()
    }
    void tick()
    document.addEventListener('visibilitychange', onVisibility)
    const id = window.setInterval(tick, micRec.recording ? 1000 : 5000)
    return () => {
      alive = false
      ac?.abort()
      document.removeEventListener('visibilitychange', onVisibility)
      clearInterval(id)
    }
  }, [micRec.recording])

  // Listen to the iPad's own microphone (the room), captured by the daemon itself
  // so it works regardless of what app is foreground. resume() needs this click as
  // the audio-unlock gesture.
  const toggleListenMic = useCallback(async () => {
    if (listenMicBusy.current) return
    listenMicBusy.current = true
    const next = !listeningMic
    try {
      if (!next) {
        roomMic.mute()
        setListeningMic(false)
        await api('/v1/mic_capture?on=0')
      } else {
        if (!(await roomMic.resume())) return
        const r = await api('/v1/mic_capture?on=1')
        if (!r.ok) {
          roomMic.mute()
          if (mountedRef.current) setListeningMic(false)
          return
        }
        if (mountedRef.current) setListeningMic(true)
      }
    } catch {
      if (next) {
        roomMic.mute()
        if (mountedRef.current) setListeningMic(false)
      }
    } finally {
      listenMicBusy.current = false
    }
  }, [listeningMic, roomMic])

  const mutateMicRecording = useCallback(async (query: string) => {
    if (micMutation.current) return
    micMutation.current = true
    setMicRecordBusy(true)
    setMicRecordError('')
    try {
      const response = await api(`/v1/mic_record?${query}`)
      if (!response.ok) throw new Error('Microphone recording failed. Check the device audio session and available storage.')
      const st = await apiJSON<{ recording: boolean; seconds: number; bytes: number }>('/v1/mic_record')
      if (!st) throw new Error('Could not confirm recording status.')
      recBlob.current = null
      if (mountedRef.current) setMicRec(st)
    } catch (error) {
      if (mountedRef.current) setMicRecordError(error instanceof Error ? error.message : 'Recording request failed.')
    } finally {
      micMutation.current = false
      if (mountedRef.current) setMicRecordBusy(false)
    }
  }, [])

  const saveMicRecording = useCallback(async () => {
    if (savingRecRef.current) return
    if (recBlob.current && recBlob.current.bytes === micRec.bytes) {
      saveBlobToFile(recBlob.current.blob, 'rctl-mic-recording.m4a')
      return
    }
    savingRecRef.current = true
    setSavingRec(true)
    setMicRecordError('')
    try {
      const blob = await filesTransfer.fetch(REC_PATH)
      if (!mountedRef.current) return
      recBlob.current = { bytes: micRec.bytes, blob }
      saveBlobToFile(blob, 'rctl-mic-recording.m4a')
    } catch (error) {
      if (mountedRef.current) setMicRecordError(error instanceof Error ? error.message : 'Recording download failed.')
    } finally {
      savingRecRef.current = false
      if (mountedRef.current) setSavingRec(false)
    }
  }, [filesTransfer, micRec.bytes])

  const sampleStats = useCallback(() => engineRef.current?.sampleStats() ?? Promise.resolve(null), [])
  const setQuality = useCallback((scale: number, fps: number, bitrate: number) => engineRef.current?.setQuality(scale, fps, bitrate), [])
  const sysPress = useCallback((n: string) => engineRef.current?.sysPress(n), [])
  const springboard = useCallback((u: number) => engineRef.current?.springboard(u), [])
  const rotate = useCallback(() => engineRef.current?.rotate(), [])
  const setAuto = useCallback(() => engineRef.current?.setAutoOrient(), [])

  const pointerUnavailable = pointerCaptureUnavailable(
    recMode !== 'idle',
    keyboardStatus.mode,
    pointerStatus.available,
    POINTER_LOCK_SUPPORTED,
  )

  const record = useMemo(() => ({
    exportScript,
    pausePlay,
    resumePlay,
    mode: recMode,
    count: macroLen,
    start: startRecord,
    pause: pauseRecord,
    resume: resumeRecord,
    stop: stopRecord,
    play: playMacro,
    stopPlay,
  }), [exportScript, pausePlay, resumePlay, recMode, macroLen, startRecord, pauseRecord, resumeRecord, stopRecord, playMacro, stopPlay])

  return {
    status,
    orient,
    /** One WebRTC stats sample for the connection indicator (hooks/useLink). */
    sampleStats,
    keyboard: {
      ...keyboardStatus,
      canStartGame: recMode === 'idle',
      setGame: (enabled: boolean) => {
        if (enabled && recMode !== 'idle') return
        textKeyboardRef.current?.release()
        if (enabled) void gameKeyboardRef.current?.start()
        else { gameKeyboardRef.current?.stop(); gamePointerRef.current?.stop() }
      },
    },
    pointer: {
      ...pointerStatus,
      canCapture: !pointerUnavailable,
      unavailableReason: pointerUnavailable,
      capture: () => {
        const stage = stageRef.current
        if (!stage || pointerUnavailable) return
        try {
          // Must run directly in the user's click, before any asynchronous work.
          Promise.resolve(stage.requestPointerLock()).catch(() => gamePointerRef.current?.stop('Mouse capture was denied by the browser'))
        } catch { gamePointerRef.current?.stop('Mouse capture is unavailable in this browser') }
        // The captured mouse owns the screen: the flyout that offered capture
        // (and any other) closes, so no guard is left over the stage.
        closeOverlays()
      },
    },
    audio: { listening, busy: audioBusy, deviceSpeaker, toggleListen, toggleSpeaker },
    brightness,
    setBrightness: changeBrightness,
    filesTransfer,
    talk: {
      supported: MIC_SUPPORTED,
      talking,
      pending: talkPending,
      error: talkError,
      mode: talkMode,
      setMode: changeTalkMode,
      start: () => mic.start(),
      stop: () => mic.stop(),
    },
    listenMic: { active: listeningMic, toggle: toggleListenMic },
    micRecord: {
      busy: micRecordBusy,
      error: micRecordError,
      recording: micRec.recording,
      seconds: micRec.seconds,
      bytes: micRec.bytes,
      saving: savingRec,
      start: () => mutateMicRecording('on=1'),
      stop: () => mutateMicRecording('on=0'),
      save: saveMicRecording,
      discard: () => mutateMicRecording('discard=1'),
    },
    setQuality,
    screenshot: captureScreenshot,
    record,
    sysPress,
    springboard,
    rotate,
    setAuto,
  }
}
