import test from 'node:test'
import assert from 'node:assert/strict'
import { Tap } from '../src/lib/tap.ts'

test('a stationary press is a tap', () => {
  const tap = new Tap()
  tap.down('^C', 1, 100, 20)
  tap.move(1, 103, 22)
  assert.equal(tap.up('^C', 1, 104, 21), '^C')
})

test('a swipe across the row sends nothing, even when it comes back', () => {
  const tap = new Tap()
  tap.down('^C', 1, 100, 20)
  tap.move(1, 140, 20)
  tap.move(1, 101, 20)
  assert.equal(tap.up('^C', 1, 101, 20), null)
})

test('a release past the slop without a move event is not a tap', () => {
  const tap = new Tap()
  tap.down('^D', 1, 100, 20)
  assert.equal(tap.up('^D', 1, 120, 20), null)
})

test('a cancelled press (the browser scrolled) is not a tap', () => {
  const tap = new Tap()
  tap.down('^Z', 1, 100, 20)
  tap.cancel()
  assert.equal(tap.up('^Z', 1, 100, 20), null)
})

test('a press released on another key, or by another pointer, acts on neither', () => {
  const tap = new Tap()
  tap.down('esc', 1, 100, 20)
  assert.equal(tap.up('tab', 1, 104, 20), null)
  tap.down('esc', 1, 100, 20)
  assert.equal(tap.up('esc', 2, 100, 20), null)
})
