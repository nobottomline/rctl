// The connection status at the foot of the control rail: one glance answers
// "is it live, which way does it travel, how far away is it", and when it is
// not well, one line says why. Pure so the thresholds can be tested; the rail
// renders whatever this returns.

export type LinkLevel = 'connecting' | 'good' | 'fair' | 'poor' | 'down'
export type LinkRoute = 'LAN' | 'Direct' | 'Relay'

export type LinkSample = {
  fps: number
  rttMs: number | string
  freezes: number
  path: string // "<local candidate type>/<remote candidate type>"
}

export type LinkHealth = {
  level: LinkLevel
  route: LinkRoute
  /** "24 ms", "<1 ms", or null when the round trip is not known yet. */
  latency: string | null
  /** One short sentence for the accessible name and the details header. */
  summary: string
  /** Why the link is not well, in one line; null while it is (or still connecting). */
  reason: string | null
}

// Round-trip thresholds for touch control: under 80 ms a drag feels attached
// to the finger; past 200 ms it visibly trails it.
const FAIR_RTT = 80
const POOR_RTT = 200

const RECONNECTING = /^reconnecting/i
const CONNECTING = /^connecting/i
// Transport failures, each with the line the details card and the notice show.
const DOWN: [RegExp, string][] = [
  [/video unavailable/i, 'Video needs a secure (HTTPS) page in this browser'],
  [/signal/i, 'Signaling interrupted'],
  [/negotiate/i, 'Session negotiation failed'],
  [/stream|no stream/i, 'Video stream interrupted'],
  [/disconnected|ended|failed|err/i, 'Not connected'],
]
// Connected, but input is not ours: the picture still flows.
const INPUT: [RegExp, string][] = [
  [/owner took control/i, 'The owner took control · view only'],
  [/in use/i, 'Input is in use by another session'],
]

/** "<1 ms" below a millisecond (a LAN round trip often reads 0); seconds past 999 ms, so it fits the rail. */
export function formatLatency(rtt: number): string {
  if (rtt < 1) return '<1 ms'
  return rtt < 999.5 ? `${Math.round(rtt)} ms` : `${(rtt / 1000).toFixed(1)} s`
}

/**
 * `recentFreeze` is true while a video freeze happened in the last few
 * seconds (the caller keeps that window; see useLink). `relayPage` is true
 * when the page itself came through the relay (owner via relay, or a guest).
 * The media path can still be direct peer-to-peer then; only a TURN ("relay")
 * candidate on either side means it is relayed.
 */
export function linkHealth(status: string, sample: LinkSample | null, recentFreeze: boolean, relayPage: boolean): LinkHealth {
  const relayed = !!sample && sample.path.split('/').includes('relay')
  const route: LinkRoute = !relayPage ? 'LAN' : relayed ? 'Relay' : 'Direct'
  const rtt = sample && typeof sample.rttMs === 'number' ? sample.rttMs : null
  const latency = rtt === null ? null : formatLatency(rtt)
  const where = route === 'LAN' ? 'Local network' : route === 'Relay' ? 'Through the relay' : 'Direct'

  if (RECONNECTING.test(status)) return { level: 'fair', route, latency: null, summary: 'Reconnecting', reason: 'Reconnecting to the device' }
  if (CONNECTING.test(status)) return { level: 'connecting', route, latency: null, summary: 'Connecting', reason: null }
  const down = DOWN.find(([pattern]) => pattern.test(status))
  if (down) return { level: 'down', route, latency: null, summary: 'Not connected', reason: down[1] }
  const input = INPUT.find(([pattern]) => pattern.test(status))?.[1] ?? null

  // No video to measure (a guest with tools only): the transport's word stands.
  if (!sample) return /^connected$/i.test(status) || input
    ? { level: input ? 'fair' : 'good', route, latency: null, summary: `Connected · ${where}`, reason: input }
    : { level: 'connecting', route, latency: null, summary: 'Waiting for video', reason: null }

  // Frame rate is not a health signal: a still screen sends almost no frames.
  // A fresh freeze (the decoder starved) is.
  const froze = recentFreeze
  let level: LinkLevel = 'good'
  if ((rtt !== null && rtt > FAIR_RTT) || froze || input) level = 'fair'
  if ((rtt !== null && rtt > POOR_RTT) || (froze && rtt !== null && rtt > FAIR_RTT)) level = 'poor'
  const quality = level === 'good' ? 'Connected' : level === 'fair' ? 'Slow connection' : 'Poor connection'
  const slow = rtt !== null && rtt > FAIR_RTT ? `Long round trip · ${latency}` : null
  const reason = input ?? (froze ? (slow ? `Video froze · ${latency} round trip` : 'The video froze a moment ago') : slow)
  return { level, route, latency, summary: input ? `Connected · ${where}` : `${quality} · ${where}`, reason }
}

/** How long a freeze keeps the status amber. */
export const FREEZE_WINDOW_MS = 10_000
