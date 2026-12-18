// Relative + absolute time helpers. Relay timestamps are unix seconds.

const ABS_DATE_FMT = new Intl.DateTimeFormat(undefined, {
  month: 'short',
  day: 'numeric',
  hour: '2-digit',
  minute: '2-digit',
})

const MAX_MEMO = 256
const uaCacheNoTouch = new Map<string, string>()
const uaCacheTouch = new Map<string, string>()
const clientCacheNoTouch = new Map<string, Map<string, string>>()
const clientCacheTouch = new Map<string, Map<string, string>>()
let clientCacheSize = 0
const eventCache = new Map<string, string>()

function memoSet(cache: Map<string, string>, key: string, value: string): string {
  if (cache.size >= MAX_MEMO) cache.clear()
  cache.set(key, value)
  return value
}

export function fmtAbs(sec?: number): string {
  if (!sec) return '—'
  return ABS_DATE_FMT.format(sec * 1000)
}

export function fmtRel(sec?: number): string {
  if (!sec) return '—'
  const diff = Date.now() / 1000 - sec
  if (diff < 45) return 'just now'
  const mins = Math.round(diff / 60)
  if (mins < 60) return `${mins}m ago`
  const hrs = Math.round(mins / 60)
  if (hrs < 24) return `${hrs}h ago`
  const days = Math.round(hrs / 24)
  if (days < 30) return `${days}d ago`
  return fmtAbs(sec)
}

export function shortId(id: string, head = 8, tail = 4): string {
  if (!id || id.length <= head + tail + 1) return id
  // slice(-0) returns the whole string, so guard the tail explicitly.
  const end = tail > 0 ? id.slice(-tail) : ''
  return `${id.slice(0, head)}…${end}`
}

function osFromUserAgent(ua: string, isMultiTouch: boolean): string {
  if (ua.includes('iPhone')) return 'iPhone'
  if (ua.includes('iPad')) return 'iPad'
  if (ua.includes('Android')) return 'Android'
  if (ua.includes('Mac OS X') || ua.includes('Macintosh')) {
    // iPadOS Safari sends a macOS UA in desktop mode; touch tells it from a Mac
    return isMultiTouch ? 'iPad' : 'macOS'
  }
  if (ua.includes('Windows')) return 'Windows'
  if (ua.includes('Linux')) return 'Linux'
  return ''
}

function browserFromUserAgent(ua: string): string {
  if (ua.includes('Edg/')) return 'Edge'
  if (ua.includes('OPR/') || ua.includes('Opera')) return 'Opera'
  if (ua.includes('Firefox/')) return 'Firefox'
  if (ua.includes('Chrome/')) return 'Chrome'
  if (ua.includes('Safari/')) return 'Safari'
  if (ua.includes('curl/')) return 'curl'
  return ''
}

// Best-effort "Browser · OS" label from a User-Agent string. `touch` is the
// client's navigator.maxTouchPoints: iPadOS Safari sends a macOS User-Agent in its
// default desktop mode, so touch capability is the only way to tell an iPad apart.
export function describeUserAgent(ua?: string, touch?: number): string {
  if (!ua) return 'Unknown client'
  const isMultiTouch = (touch ?? 0) > 1
  const cache = isMultiTouch ? uaCacheTouch : uaCacheNoTouch
  const cached = cache.get(ua)
  if (cached !== undefined) return cached
  const browser = browserFromUserAgent(ua)
  const os = osFromUserAgent(ua, isMultiTouch)
  const result = browser && os
    ? `${browser} · ${os}`
    : browser || os || (ua.length > 28 ? ua.slice(0, 28) + '…' : ua)
  return memoSet(cache, ua, result)
}

// Browser brand from Sec-CH-UA client hints. Brave/Edge/Opera all ship Chrome's
// User-Agent string, so the UA alone can't tell them apart -- but their client
// hints carry the real brand. Empty for non-Chromium browsers (Firefox/Safari).
function brandFromHints(hints?: string): string {
  if (!hints) return ''
  let rank = 0 // 4=Brave, 3=Edge, 2=Opera, 1=Chrome (preserves exact priority)
  let pos = 0
  while (pos < hints.length) {
    const start = hints.indexOf('"', pos)
    if (start < 0) break
    const end = hints.indexOf('"', start + 1)
    if (end < 0) break
    const brand = hints.slice(start + 1, end).toLowerCase()
    if (brand.includes('brave')) return 'Brave'
    if (rank < 3 && brand.includes('edge')) rank = 3
    else if (rank < 2 && (brand.includes('opr') || brand.includes('opera'))) rank = 2
    else if (rank < 1 && brand.includes('google chrome')) rank = 1
    pos = end + 1
  }
  return rank === 3 ? 'Edge' : rank === 2 ? 'Opera' : rank === 1 ? 'Chrome' : ''
}

// "Browser · OS", preferring the client-hint brand so e.g. Brave isn't mislabeled
// as Chrome. Falls back to the User-Agent for the browser and always for the OS.
export function describeClient(ua?: string, hints?: string, touch?: number): string {
  if (!hints) return describeUserAgent(ua, touch)
  const isMultiTouch = (touch ?? 0) > 1
  const outer = isMultiTouch ? clientCacheTouch : clientCacheNoTouch
  const uaKey = ua || ''
  let inner = outer.get(uaKey)
  if (inner) {
    const cached = inner.get(hints)
    if (cached !== undefined) return cached
  }
  const brand = brandFromHints(hints)
  const result = !brand
    ? describeUserAgent(ua, touch)
    : (() => {
        const os = ua ? osFromUserAgent(ua, isMultiTouch) : ''
        return os ? `${brand} · ${os}` : brand
      })()
  if (clientCacheSize >= MAX_MEMO) {
    clientCacheNoTouch.clear()
    clientCacheTouch.clear()
    clientCacheSize = 0
    inner = undefined
  }
  if (!inner) {
    inner = new Map<string, string>()
    outer.set(uaKey, inner)
  }
  inner.set(hints, result)
  clientCacheSize++
  return result
}

// "in 29d" / "in 5h" — for a future timestamp (e.g. when a session auto-expires).
export function fmtUntil(sec?: number): string {
  if (!sec) return '—'
  const diff = sec - Date.now() / 1000
  if (diff <= 0) return 'expired'
  const mins = Math.round(diff / 60)
  if (mins < 60) return `in ${mins}m`
  const hrs = Math.round(mins / 60)
  if (hrs < 48) return `in ${hrs}h`
  return `in ${Math.round(hrs / 24)}d`
}

export function fmtUptime(sec?: number): string {
  if (!sec || sec < 0) return '—'
  const d = Math.floor(sec / 86400)
  const h = Math.floor((sec % 86400) / 3600)
  const m = Math.floor((sec % 3600) / 60)
  if (d > 0) return `${d}d ${h}h`
  if (h > 0) return `${h}h ${m}m`
  if (m > 0) return `${m}m`
  return `${Math.floor(sec)}s`
}

/** "1.5 GB"; zero is "0 B" (a full disk), nothing or nonsense is "—". */
export function fmtBytes(n?: number | null): string {
  if (n == null || !Number.isFinite(n) || n < 0) return '—'
  const u = ['B', 'KB', 'MB', 'GB', 'TB']
  let v = n
  let i = 0
  while (v >= 1024 && i < u.length - 1) {
    v /= 1024
    i++
  }
  return `${v.toFixed(v >= 100 || i === 0 ? 0 : 1)} ${u[i]}`
}

// expires_at comes back as an RFC3339 string from the relay.
export function rfc3339ToSec(value?: string): number {
  if (!value) return 0
  const ms = Date.parse(value)
  return Number.isNaN(ms) ? 0 : Math.floor(ms / 1000)
}

// "30 days" / "12 hours" for a retention window expressed in seconds.
export function fmtDurationLong(sec?: number): string {
  if (!sec || sec <= 0) return '—'
  const days = Math.round(sec / 86400)
  if (days >= 1) return `${days} day${days === 1 ? '' : 's'}`
  const hrs = Math.round(sec / 3600)
  if (hrs >= 1) return `${hrs} hour${hrs === 1 ? '' : 's'}`
  const mins = Math.max(1, Math.round(sec / 60))
  return `${mins} minute${mins === 1 ? '' : 's'}`
}

// Turns a snake_case audit event into a readable sentence: "controller_renamed"
// -> "Controller renamed". Only a fallback for events without a curated label.
export function humanizeEvent(event: string): string {
  const cached = eventCache.get(event)
  if (cached !== undefined) return cached
  const words = event.split('_').filter(Boolean)
  if (words.length === 0) return memoSet(eventCache, event, event)
  const text = words.join(' ')
  return memoSet(eventCache, event, text.charAt(0).toUpperCase() + text.slice(1))
}
