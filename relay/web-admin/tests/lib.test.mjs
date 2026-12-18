import test from 'node:test'
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import { stripTypeScriptTypes } from 'node:module'
import {
  fmtAbs,
  fmtRel,
  shortId,
  describeUserAgent,
  describeClient,
  fmtUntil,
  fmtUptime,
  fmtBytes,
  rfc3339ToSec,
  fmtDurationLong,
  humanizeEvent,
} from '../src/lib/format.ts'
import { scopeLabel, scopeElevated } from '../src/lib/scopes.ts'

async function loadActors() {
  const fmtURL = new URL('../src/lib/format.ts', import.meta.url).href
  const src = stripTypeScriptTypes(await readFile(new URL('../src/lib/actors.ts', import.meta.url), 'utf8'))
    .replace("'./format'", JSON.stringify(fmtURL))
  return import(`data:text/javascript;base64,${Buffer.from(src).toString('base64')}`)
}

async function loadApi(t, fetchImpl) {
  const prevFetch = Object.getOwnPropertyDescriptor(globalThis, 'fetch')
  Object.defineProperty(globalThis, 'fetch', { configurable: true, writable: true, value: fetchImpl })
  t.after(() => (prevFetch ? Object.defineProperty(globalThis, 'fetch', prevFetch) : delete globalThis.fetch))
  const src = stripTypeScriptTypes(await readFile(new URL('../src/lib/api.ts', import.meta.url), 'utf8'))
  return import(`data:text/javascript;base64,${Buffer.from(src + `\n// ${Math.random()}`).toString('base64')}`)
}

test('api.request deduplicates concurrent GETs and fences across mutations', async (t) => {
  let fetches = 0
  let releaseFirst
  const { request } = await loadApi(t, (path, init) => {
    const n = ++fetches
    if (init.method === 'POST') {
      assert.equal(init.headers['Content-Type'], 'application/json')
      return Promise.resolve({ ok: true, status: 200, headers: new Headers(), json: async () => ({ ok: true }) })
    }
    assert.equal(init.headers['Content-Type'], undefined, 'GET requests should not force Content-Type')
    if (n === 1) {
      return new Promise((resolve) => {
        releaseFirst = () => resolve({ ok: true, status: 200, headers: new Headers(), json: async () => ({ gen: 1 }) })
      })
    }
    return Promise.resolve({ ok: true, status: 200, headers: new Headers(), json: async () => ({ gen: n }) })
  })

  // Two concurrent identical GETs coalesce into 1 network fetch
  const p1 = request('/api/admin/devices')
  const p2 = request('/api/admin/devices')
  assert.equal(fetches, 1)

  // A POST mutation invalidates the pre-mutation in-flight GET for subsequent callers
  const postRes = await request('/api/admin/devices/d1/approve', { method: 'POST', body: '{}' })
  assert.deepEqual(postRes, { ok: true })
  assert.equal(fetches, 2)

  // Post-mutation GET must NOT join the stale pre-mutation GET
  const p3 = request('/api/admin/devices')
  assert.equal(fetches, 3)
  assert.deepEqual(await p3, { gen: 3 })

  releaseFirst()
  assert.deepEqual(await Promise.all([p1, p2]), [{ gen: 1 }, { gen: 1 }])
})

test('api.request respects per-caller AbortSignal on deduplicated GETs and aborts fetch when last caller aborts', async (t) => {
  let fetchAborted = 0
  let resolveFetch
  const { request } = await loadApi(t, (_path, init) => new Promise((resolve, reject) => {
    init.signal.addEventListener('abort', () => {
      fetchAborted++
      reject(new DOMException('aborted', 'AbortError'))
    })
    resolveFetch = () => resolve({ ok: true, status: 200, headers: new Headers(), json: async () => ({ ok: true }) })
  }))

  // Two subscribers: aborting #1 rejects #1 without aborting the shared fetch for #2
  const ac1 = new AbortController()
  const p1 = request('/api/admin/status', { signal: ac1.signal })
  const p2 = request('/api/admin/status')
  ac1.abort()
  await assert.rejects(p1)
  assert.equal(fetchAborted, 0)
  resolveFetch()
  assert.deepEqual(await p2, { ok: true })

  // Sole subscriber aborting immediately aborts the underlying fetch and evicts
  // the aborted entry synchronously so a same-tick caller gets a fresh fetch.
  const ac2 = new AbortController()
  const p3 = request('/api/admin/status', { signal: ac2.signal })
  ac2.abort()
  const p4 = request('/api/admin/status')
  resolveFetch()
  await assert.rejects(p3)
  assert.deepEqual(await p4, { ok: true })
  assert.equal(fetchAborted, 1)
})

test('api.request merges Headers case-insensitively, sends JSON Content-Type on body-less POST, handles 204, and throws ApiError', async (t) => {
  const seen = []
  const { request, api, ApiError } = await loadApi(t, (path, init) => {
    seen.push({ path, method: init.method || 'GET', headers: init.headers })
    if (path === '/empty') return Promise.resolve({ ok: true, status: 204, headers: new Headers(), json: async () => { throw new Error('no body') } })
    if (path === '/fail') return Promise.resolve({ ok: false, status: 401, statusText: 'Unauthorized', headers: new Headers(), json: async () => ({ error: 'session_expired' }) })
    return Promise.resolve({ ok: true, status: 200, headers: new Headers(), json: async () => ({ ok: true }) })
  })

  assert.deepEqual(await request('/empty'), {})
  // Body-less POST (e.g. /api/admin/updates/check) MUST still send Content-Type: application/json
  await api.hostUpdateAction('check')
  assert.equal(seen.at(-1).path, '/api/admin/updates/check')
  assert.equal(seen.at(-1).method, 'POST')
  assert.equal(seen.at(-1).headers['Content-Type'], 'application/json')

  // Case-insensitive override via Headers must not duplicate X-RCTL-Touch
  await request('/custom', { method: 'POST', headers: new Headers({ 'X-Test': '1', 'X-RCTL-Touch': '5' }), body: '{}' })
  const customHeaders = seen.at(-1).headers
  assert.equal(customHeaders['x-test'], '1')
  assert.equal(customHeaders['Content-Type'], 'application/json')
  const touchKeys = Object.keys(customHeaders).filter((k) => k.toLowerCase() === 'x-rctl-touch')
  assert.deepEqual(touchKeys, ['x-rctl-touch'])
  assert.equal(customHeaders['x-rctl-touch'], '5')

  await request('/tuple', { headers: [['X-Pair', 'yes']] })
  assert.equal(seen.at(-1).headers['X-Pair'], 'yes')

  await assert.rejects(request('/fail'), (err) => err instanceof ApiError && err.status === 401 && err.message === 'session_expired')
})

test('format helpers match baseline output and handle client hints + iPad touch detection', () => {
  const sec = 1765000000
  const expected = new Date(sec * 1000).toLocaleString(undefined, { month: 'short', day: 'numeric', hour: '2-digit', minute: '2-digit' })
  assert.equal(fmtAbs(sec), expected)
  assert.equal(fmtAbs(0), '—')
  assert.equal(fmtRel(undefined), '—')
  assert.equal(shortId('abcdef1234567890', 6, 4), 'abcdef…7890')
  assert.equal(shortId('abcdef1234567890', 6, 0), 'abcdef…')

  const macSafari = 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 Safari/605.1.15'
  assert.equal(describeUserAgent(macSafari, 0), 'Safari · macOS')
  assert.equal(describeUserAgent(macSafari, 5), 'Safari · iPad')

  const chromeMac = 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) Chrome/131.0 Safari/537.36'
  assert.equal(describeClient(chromeMac, '"Google Chrome";v="131", "Brave";v="131"', 0), 'Brave · macOS')
  assert.equal(describeClient(chromeMac, '"Chromium";v="131", "Microsoft Edge";v="131"', 0), 'Edge · macOS')
  assert.equal(describeClient(chromeMac, '"Opera";v="114", "Google Chrome";v="131"', 0), 'Opera · macOS')

  assert.equal(humanizeEvent('controller_renamed'), 'Controller renamed')
  assert.equal(humanizeEvent(''), '')
  assert.equal(fmtBytes(0), '0 B')
  assert.equal(fmtBytes(null), '—')
  assert.equal(fmtBytes(-1), '—')
  assert.equal(fmtBytes(1536), '1.5 KB')
  assert.equal(fmtUptime(90061), '1d 1h')
  assert.equal(fmtDurationLong(7200), '2 hours')
  assert.equal(rfc3339ToSec('2026-01-01T00:00:00Z'), 1767225600)
  assert.equal(fmtUntil(1), 'expired')
})

test('actors helpers resolve live/deleted actors and concernsController handles unicode escapes and detail updates', async () => {
  const { actorContext, describeActor, actorPhrase, detailField, concernsController } = await loadActors()
  const ctx = actorContext(
    [{ id: 's1', ip: '10.0.0.1', user_agent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X) Firefox/132.0', client_hints: '', touch_points: 0 }],
    [{ id: 'c1', name: 'My iPhone', platform: 'ios' }],
    [{ id: 'd1', name: 'Studio iPad', status: 'approved' }],
    [{ id: 'g1', label: 'Support call', device_name: 'Studio iPad' }],
  )
  const admin = describeActor({ actor_kind: 'admin', actor_id: 's1' }, ctx)
  assert.deepEqual(admin, { key: 's1', kind: 'admin', label: 'Firefox · macOS', sub: '10.0.0.1', live: true })
  const ctrl = describeActor({ actor_kind: 'controller', actor_id: 'c1' }, ctx)
  assert.deepEqual(ctrl, { key: 'c1', kind: 'controller', label: 'My iPhone', sub: 'IOS', live: true })
  assert.equal(actorPhrase(ctrl), 'by My iPhone')
  const guest = describeActor({ actor_kind: 'guest', actor_id: 'gs1', detail: '{"grant_id":"g1"}' }, ctx)
  assert.deepEqual(guest, { key: 'g1', kind: 'guest', label: 'Support call', sub: 'Studio iPad', live: true })
  assert.equal(actorPhrase(guest), 'Guest · Support call')
  const dev = describeActor({ actor_kind: 'device', actor_id: 'd1' }, ctx)
  assert.deepEqual(dev, { key: 'd1', kind: 'device', label: 'Studio iPad', sub: '', live: true })
  assert.equal(detailField({ detail: '{"grant_id":"g1"}' }, 'grant_id'), 'g1')
  assert.equal(detailField({ detail: '{"\\u0067rant_id":"g1"}' }, 'grant_id'), 'g1')

  const direct = { actor_kind: 'controller', actor_id: 'c1', detail: '' }
  assert.equal(concernsController(direct, 'c1'), true)

  const inDetail = { actor_kind: 'admin', actor_id: 's1', detail: '{"controller_id":"c1"}' }
  assert.equal(concernsController(inDetail, 'c1'), true)
  assert.equal(concernsController(inDetail, 'c2'), false)

  // Escaped unicode key must still parse accurately
  const escaped = { actor_kind: 'admin', actor_id: 's1', detail: '{"\\u0063ontroller_id":"c1"}' }
  assert.equal(concernsController(escaped, 'c1'), true)

  // Unrelated JSON skips JSON.parse safely
  const unrelated = { actor_kind: 'admin', actor_id: 's1', detail: '{"device_id":"d1"}' }
  assert.equal(concernsController(unrelated, 'c1'), false)

  // Malformed JSON never throws
  const broken = { actor_kind: 'admin', actor_id: 's1', detail: '{controller_id: broken' }
  assert.equal(concernsController(broken, 'c1'), false)
})

test('scopes helpers preserve labels and elevated flags', () => {
  assert.equal(scopeLabel('terminal'), 'Open terminal')
  assert.equal(scopeElevated('terminal'), true)
  assert.equal(scopeElevated('screen.view'), false)
  assert.equal(scopeLabel('unknown.scope'), 'unknown.scope')
})
