import { useEffect, useRef, useState } from 'react'
import type { DiagStats } from '../lib/engine'
import { FREEZE_WINDOW_MS, linkHealth, type LinkHealth } from '../lib/link'

// Samples the WebRTC link for the rail's connection indicator: every 2 s
// while the page is visible, every second while its details are open, never
// in a hidden tab. getStats() is cheap and runs off the input path.
export function useLink(
  sample: () => Promise<DiagStats | null | undefined>,
  status: string,
  relayPage: boolean,
  detailed: boolean,
): { stats: DiagStats | null; health: LinkHealth } {
  const [stats, setStats] = useState<DiagStats | null>(null)
  const sampleRef = useRef(sample)
  sampleRef.current = sample
  // The first sample sets the baseline: freezes from before this page looked
  // (or while the decoder warmed up) are not news.
  const freezes = useRef<{ count: number; at: number } | null>(null)

  useEffect(() => {
    let alive = true
    let id = 0
    const tick = async () => {
      if (document.hidden) return
      const next = (await sampleRef.current()) ?? null
      if (!alive) return
      if (next) {
        if (!freezes.current) freezes.current = { count: next.freezes, at: 0 }
        else if (next.freezes > freezes.current.count) freezes.current = { count: next.freezes, at: performance.now() }
      }
      setStats(next)
    }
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
      clearInterval(id)
      document.removeEventListener('visibilitychange', schedule)
    }
  }, [detailed])

  const at = freezes.current?.at ?? 0
  const recentFreeze = at > 0 && performance.now() - at < FREEZE_WINDOW_MS
  return { stats, health: linkHealth(status, stats, recentFreeze, relayPage) }
}
