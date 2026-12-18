// The connection indicator at the end of the control rail: one glance answers
// "is it live, how far away is it, and which way does it travel". Pure so the
// thresholds can be tested; the rail renders whatever this returns.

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
  /** "24 ms", or null when the round trip is not known yet. */
  latency: string | null
  /** One short sentence for the accessible name and the details header. */
  summary: string
}

// Round-trip thresholds for touch control: under 80 ms a drag feels attached
// to the finger; past 200 ms it visibly trails it.
const FAIR_RTT = 80
const POOR_RTT = 200

const CONNECTING = /^(connecting|reconnecting)/i
const DOWN = /(err|failed|ended|no stream|disconnected|unavailable)/i

/**
 * `recentFreeze` is true while a video freeze happened in the last few
 * seconds (the caller keeps that window; see useLinkHealth). `relayPage` is true when the page itself came through the relay (owner via
 * relay, or a guest). The media path can still be direct peer-to-peer then;
 * only a TURN ("relay") candidate on either side means it is relayed.
 */
export function linkHealth(status: string, sample: LinkSample | null, recentFreeze: boolean, relayPage: boolean): LinkHealth {
  const relayed = !!sample && sample.path.split('/').includes('relay')
  const route: LinkRoute = !relayPage ? 'LAN' : relayed ? 'Relay' : 'Direct'
  const rtt = sample && typeof sample.rttMs === 'number' ? sample.rttMs : null
  const latency = rtt === null ? null : `${rtt} ms`
  const where = route === 'LAN' ? 'Local network' : route === 'Relay' ? 'Through the relay' : 'Direct'

  if (CONNECTING.test(status)) {
    return { level: 'connecting', route, latency: null, summary: status.startsWith('re') ? 'Reconnecting' : 'Connecting' }
  }
  if (DOWN.test(status)) return { level: 'down', route, latency: null, summary: 'Not connected' }
  // No video to measure (a guest with tools only): the transport's word stands.
  if (!sample) return /^connected$/i.test(status)
    ? { level: 'good', route, latency: null, summary: `Connected · ${where}` }
    : { level: 'connecting', route, latency: null, summary: 'Waiting for video' }

  // Frame rate is not a health signal: a still screen sends almost no frames.
  // A fresh freeze (the decoder starved) is.
  const froze = recentFreeze
  let level: LinkLevel = 'good'
  if ((rtt !== null && rtt > FAIR_RTT) || froze) level = 'fair'
  if ((rtt !== null && rtt > POOR_RTT) || (froze && rtt !== null && rtt > FAIR_RTT)) level = 'poor'
  const quality = level === 'good' ? 'Connected' : level === 'fair' ? 'Slow connection' : 'Poor connection'
  return { level, route, latency, summary: `${quality} · ${where}` }
}

/** How long a freeze keeps the indicator amber. */
export const FREEZE_WINDOW_MS = 10_000
