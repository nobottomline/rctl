import test from 'node:test'
import assert from 'node:assert/strict'
import { formatLatency, linkHealth } from '../src/lib/link.ts'

const sample = (rttMs, freezes = 0, path = 'host/host') => ({ fps: 60, rttMs, freezes, path })

test('a LAN page on a short round trip is good and says nothing more', () => {
  const health = linkHealth('', sample(12), false, false)
  assert.deepEqual([health.level, health.route, health.latency, health.reason], ['good', 'LAN', '12 ms', null])
})

test('a round trip under a millisecond reads <1 ms, not 0 ms', () => {
  assert.equal(formatLatency(0), '<1 ms')
  assert.equal(formatLatency(0.4), '<1 ms')
  assert.equal(formatLatency(1), '1 ms')
  assert.equal(formatLatency(999), '999 ms')
  assert.equal(formatLatency(1240), '1.2 s')
  assert.equal(linkHealth('', sample(0), false, false).latency, '<1 ms')
})

test('the route says how media travels, not how the page loaded', () => {
  assert.equal(linkHealth('Connected', sample(30, 0, 'srflx/host'), false, true).route, 'Direct')
  assert.equal(linkHealth('Connected', sample(30, 0, 'relay/host'), false, true).route, 'Relay')
  assert.equal(linkHealth('Connected', sample(30, 0, 'relay/host'), false, false).route, 'LAN')
})

test('latency and new freezes degrade the level, with a one-line reason', () => {
  const fair = linkHealth('', sample(120), false, true)
  assert.deepEqual([fair.level, fair.reason], ['fair', 'Long round trip · 120 ms'])
  assert.equal(linkHealth('', sample(240), false, true).level, 'poor')
  const froze = linkHealth('', sample(20, 3), true, true)
  assert.deepEqual([froze.level, froze.reason], ['fair', 'The video froze a moment ago'])
  assert.equal(linkHealth('', sample(120, 3), true, true).level, 'poor')
  // Old freezes alone do not keep the status amber.
  const settled = linkHealth('', sample(20, 3), false, true)
  assert.deepEqual([settled.level, settled.reason], ['good', null])
})

test('a still screen (few frames) is not a degraded link', () => {
  assert.equal(linkHealth('', { ...sample(20), fps: 1 }, false, false).level, 'good')
})

test('transport states win over stale samples', () => {
  const again = linkHealth('reconnecting…', sample(12), false, false)
  assert.deepEqual([again.level, again.latency, again.reason], ['fair', null, 'Reconnecting to the device'])
  assert.deepEqual([linkHealth('connecting', null, false, false).summary, linkHealth('connecting', null, false, false).reason], ['Connecting', null])
  assert.equal(linkHealth('signal err', sample(12), false, false).reason, 'Signaling interrupted')
  assert.equal(linkHealth('negotiate err', null, false, false).reason, 'Session negotiation failed')
  assert.equal(linkHealth('stream ended', null, false, false).reason, 'Video stream interrupted')
  assert.equal(linkHealth('video unavailable here (WebCodecs needs a secure context)', null, false, false).level, 'down')
  assert.equal(linkHealth('Session disconnected', null, false, true).level, 'down')
  assert.equal(linkHealth('', null, false, false).level, 'connecting')
  // A guest with tools only has no video stats; a connected transport is enough.
  assert.equal(linkHealth('Connected', null, false, true).level, 'good')
})

test('input taken away keeps the picture live but says why', () => {
  const taken = linkHealth('Owner took control. Connect again to request input.', sample(12), false, true)
  assert.deepEqual([taken.level, taken.reason], ['fair', 'The owner took control · view only'])
  assert.equal(linkHealth('Input is in use by another session', sample(12), false, true).reason, 'Input is in use by another session')
})

test('an unknown round trip shows no number', () => {
  assert.equal(linkHealth('', sample('?'), false, false).latency, null)
})

test('the HTTP video stream reads live, relayed on a relay page', async () => {
  const stream = { fps: 30, rttMs: '?', freezes: 0, path: 'stream', video: true }
  const local = linkHealth('', stream, false, false)
  assert.deepEqual([local.level, local.route, local.latency], ['good', 'LAN', null])
  const relayed = linkHealth('', stream, false, true)
  assert.deepEqual([relayed.level, relayed.route, relayed.routeDetail], ['good', 'Relay', 'Relay stream'])
})

test('a screenless guest gets the route and round trip of its candidate pair', () => {
  const tools = (path) => ({ fps: 0, rttMs: 42, freezes: 0, path, video: false })
  const direct = linkHealth('Connected', tools('srflx/host'), false, true)
  assert.deepEqual([direct.level, direct.route, direct.latency, direct.summary], ['good', 'Direct', '42 ms', 'Connected · Direct'])
  assert.equal(linkHealth('Connected', tools('relay/host'), false, true).route, 'Relay')
  // No pair measured yet: the route is not claimed.
  const unknown = linkHealth('Connected', null, false, true)
  assert.deepEqual([unknown.route, unknown.routeDetail, unknown.summary], [null, '—', 'Connected'])
  assert.equal(linkHealth('Connected', tools('?/?'), false, true).route, null)
  // Access that forbids direct paths is relayed by policy, measured or not.
  assert.equal(linkHealth('Connected', null, false, true, true).route, 'Relay')
  assert.equal(linkHealth('Connected', tools('?/?'), false, true, true).routeDetail, 'TURN relay')
  // Before the screen's first frame a pair without video is not "good" yet.
  assert.equal(linkHealth('', tools('host/host'), false, true).level, 'connecting')
})

test('a reconnect takes a fresh freeze baseline', async () => {
  const { markFreezes } = await import('../src/lib/link.ts')
  let mark = markFreezes(null, { peer: 1, freezes: 4 }, 100)
  assert.deepEqual(mark, { peer: 1, count: 4, at: 0 })
  mark = markFreezes(mark, { peer: 1, freezes: 4 }, 200)
  assert.equal(mark.at, 0)
  mark = markFreezes(mark, { peer: 1, freezes: 5 }, 300)
  assert.deepEqual(mark, { peer: 1, count: 5, at: 300 })
  // New RTCPeerConnection: counters restart, so 2 freezes are not "below 5".
  mark = markFreezes(mark, { peer: 2, freezes: 0 }, 400)
  assert.deepEqual(mark, { peer: 2, count: 0, at: 300 })
  mark = markFreezes(mark, { peer: 2, freezes: 2 }, 500)
  assert.deepEqual(mark, { peer: 2, count: 2, at: 500 })
  // A count that went down (same peer id) is also a restart.
  mark = markFreezes(mark, { peer: 2, freezes: 1 }, 600)
  assert.deepEqual(mark, { peer: 2, count: 1, at: 500 })
})
