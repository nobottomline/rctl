import { useEffect, useRef, useState } from 'react'
import type { DiagStats } from '../lib/engine'
import { FREEZE_WINDOW_MS, linkHealth, markFreezes, type FreezeMark, type LinkHealth } from '../lib/link'

// Samples the WebRTC link for the rail's connection indicator: every 2 s
// while the page is visible, every second while its details are open, never
// in a hidden tab. getStats() is cheap and runs off the input path.
export function useLink(
  sample: () => Promise<DiagStats | null | undefined>,
  status: string,
  relayPage: boolean,
  detailed: boolean,
  relayOnly = false,
): { stats: DiagStats | null; health: LinkHealth } {
  const [stats, setStats] = useState<DiagStats | null>(null)
  const sampleRef = useRef(sample)
  sampleRef.current = sample
  // Freezes are news only after the baseline (lib/link markFreezes).
  const freezes = useRef<FreezeMark | null>(null)
  const sampleNow = useRef<(() => Promise<void>) | null>(null)

  useEffect(() => {
    let alive = true
    let id = 0
    const tick = async () => {
      if (document.hidden) return
      const next = (await sampleRef.current()) ?? null
      if (!alive) return
      if (next) freezes.current = markFreezes(freezes.current, next, performance.now())
      setStats(next)
    }
    sampleNow.current = tick
    const schedule = () => {
      clearInterval(id)
      if (document.hidden) return
      void tick()
      id = window.setInterval(tick, detailed ? 1000 : 2000)
    }
    schedule()
    document.addEventListener('visibilitychange', schedule)
    return () => {
      alive = false
      sampleNow.current = null
      clearInterval(id)
      document.removeEventListener('visibilitychange', schedule)
    }
  }, [detailed])

  // A transport change (the first frame, a reconnect) is measured at once,
  // not at the next interval: the status never says "waiting" over video.
  useEffect(() => {
    void sampleNow.current?.()
  }, [status])

  const at = freezes.current?.at ?? 0
  const recentFreeze = at > 0 && performance.now() - at < FREEZE_WINDOW_MS
  return { stats, health: linkHealth(status, stats, recentFreeze, relayPage, relayOnly) }
}
