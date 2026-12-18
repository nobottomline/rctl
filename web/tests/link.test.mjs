import test from 'node:test'
import assert from 'node:assert/strict'
import { linkHealth } from '../src/lib/link.ts'

const sample = (rttMs, freezes = 0, path = 'host/host') => ({ fps: 60, rttMs, freezes, path })

test('a LAN page on a short round trip is good', () => {
  const health = linkHealth('', sample(12), false, false)
  assert.deepEqual([health.level, health.route, health.latency], ['good', 'LAN', '12 ms'])
})

test('the route says how media travels, not how the page loaded', () => {
  assert.equal(linkHealth('Connected', sample(30, 0, 'srflx/host'), false, true).route, 'Direct')
  assert.equal(linkHealth('Connected', sample(30, 0, 'relay/host'), false, true).route, 'Relay')
  assert.equal(linkHealth('Connected', sample(30, 0, 'relay/host'), false, false).route, 'LAN')
})

test('latency and new freezes degrade the level', () => {
  assert.equal(linkHealth('', sample(120), false, true).level, 'fair')
  assert.equal(linkHealth('', sample(240), false, true).level, 'poor')
  assert.equal(linkHealth('', sample(20, 3), true, true).level, 'fair')
  assert.equal(linkHealth('', sample(120, 3), true, true).level, 'poor')
  // Old freezes alone do not keep the indicator amber.
  assert.equal(linkHealth('', sample(20, 3), false, true).level, 'good')
})

test('a still screen (few frames) is not a degraded link', () => {
  assert.equal(linkHealth('', { ...sample(20), fps: 1 }, false, false).level, 'good')
})

test('transport states win over stale samples', () => {
  assert.equal(linkHealth('reconnecting…', sample(12), false, false).level, 'connecting')
  assert.equal(linkHealth('connecting…', null, false, false).summary, 'Connecting')
  assert.equal(linkHealth('signal err', sample(12), false, false).level, 'down')
  assert.equal(linkHealth('Session disconnected', null, false, true).level, 'down')
  assert.equal(linkHealth('', null, false, false).level, 'connecting')
  // A guest with tools only has no video stats; a connected transport is enough.
  assert.equal(linkHealth('Connected', null, false, true).level, 'good')
})

test('an unknown round trip shows no number', () => {
  assert.equal(linkHealth('', sample('?'), false, false).latency, null)
})
