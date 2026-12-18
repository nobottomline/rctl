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
  /** "<local candidate type>/<remote candidate type>" ("?" when unknown), or "stream" for the HTTP video stream. */
  path: string
  /** False when the link carries no video to measure (a guest with tools only). */
  video?: boolean
}

export type LinkHealth = {
  level: LinkLevel
  /** Null while the route is not known yet. */
  route: LinkRoute | null
  /** The route in words, for the details card. */
  routeDetail: string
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
 * How the media travels. On a LAN page it is the local network. Through the
 * relay page it can still be direct peer-to-peer; only a TURN ("relay")
 * candidate on either side, or the relay's HTTP stream, means it is relayed.
 * A guest whose access forbids direct paths is relayed by policy. Without a
 * measured candidate pair the route is not known yet.
 */
function route(sample: LinkSample | null, relayPage: boolean, relayOnly: boolean): LinkRoute | null {
  if (!relayPage) return 'LAN'
  if (relayOnly) return 'Relay'
  if (!sample) return null
  const ends = sample.path.split('/')
  if (sample.path === 'stream' || ends.includes('relay')) return 'Relay'
  return ends.every((end) => end === '?' || end === '') ? null : 'Direct'
}

const ROUTE_DETAIL: Record<LinkRoute, string> = { LAN: 'Local network', Direct: 'Peer to peer', Relay: 'TURN relay' }

/**
 * `recentFreeze` is true while a video freeze happened in the last few
 * seconds (the caller keeps that window; see useLink). `relayPage` is true
 * when the page itself came through the relay (owner via relay, or a guest);
 * `relayOnly` when the guest's access allows only relayed media.
 */
export function linkHealth(status: string, sample: LinkSample | null, recentFreeze: boolean, relayPage: boolean, relayOnly = false): LinkHealth {
  const way = route(sample, relayPage, relayOnly)
  const routeDetail = !way ? '—' : way === 'Relay' && sample?.path === 'stream' ? 'Relay stream' : ROUTE_DETAIL[way]
  const rtt = sample && typeof sample.rttMs === 'number' ? sample.rttMs : null
  const latency = rtt === null ? null : formatLatency(rtt)
  const where = way === 'LAN' ? ' · Local network' : way === 'Relay' ? ' · Through the relay' : way === 'Direct' ? ' · Direct' : ''
  const base = { route: way, routeDetail }

  if (RECONNECTING.test(status)) return { ...base, level: 'fair', latency: null, summary: 'Reconnecting', reason: 'Reconnecting to the device' }
  if (CONNECTING.test(status)) return { ...base, level: 'connecting', latency: null, summary: 'Connecting', reason: null }
  const down = DOWN.find(([pattern]) => pattern.test(status))
  if (down) return { ...base, level: 'down', latency: null, summary: 'Not connected', reason: down[1] }
  const input = INPUT.find(([pattern]) => pattern.test(status))?.[1] ?? null

  // No video to measure (a guest with tools only): the transport's word
  // stands, with the round trip when the candidate pair reports one.
  if (!sample || sample.video === false) return /^connected$/i.test(status) || input
    ? { ...base, level: input ? 'fair' : 'good', latency, summary: `Connected${where}`, reason: input }
    : { ...base, level: 'connecting', latency: null, summary: 'Waiting for video', reason: null }

  // Frame rate is not a health signal: a still screen sends almost no frames.
  // A fresh freeze (the decoder starved) is.
  const froze = recentFreeze
  let level: LinkLevel = 'good'
  if ((rtt !== null && rtt > FAIR_RTT) || froze || input) level = 'fair'
  if ((rtt !== null && rtt > POOR_RTT) || (froze && rtt !== null && rtt > FAIR_RTT)) level = 'poor'
  const quality = level === 'good' ? 'Connected' : level === 'fair' ? 'Slow connection' : 'Poor connection'
  const slow = rtt !== null && rtt > FAIR_RTT ? `Long round trip · ${latency}` : null
  const reason = input ?? (froze ? (slow ? `Video froze · ${latency} round trip` : 'The video froze a moment ago') : slow)
  return { ...base, level, latency, summary: input ? `Connected${where}` : `${quality}${where}`, reason }
}

/** How long a freeze keeps the status amber. */
export const FREEZE_WINDOW_MS = 10_000

/**
 * The freeze count a link is measured against, and when it last grew. The
 * first sample sets the baseline (freezes from before this page looked are
 * not news). A new peer connection counts from zero again, so a reconnect
 * (another `peer`, or a count that went down) takes a fresh baseline, keeping
 * the time of a freeze seen before it.
 */
export type FreezeMark = { peer: number; count: number; at: number }

export function markFreezes(mark: FreezeMark | null, sample: { peer: number; freezes: number }, now: number): FreezeMark {
  if (!mark || mark.peer !== sample.peer || sample.freezes < mark.count) return { peer: sample.peer, count: sample.freezes, at: mark?.at ?? 0 }
  return sample.freezes > mark.count ? { peer: sample.peer, count: sample.freezes, at: now } : mark
}
