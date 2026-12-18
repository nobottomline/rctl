import test from 'node:test'
import assert from 'node:assert/strict'
import { closeOverlays, closedFromStage, holdOverlay, openOverlays, subscribeOverlays } from '../src/lib/overlays.ts'

test('the guard follows what is open: an overlay that goes away releases it', () => {
  const releaseA = holdOverlay(() => {})
  const releaseB = holdOverlay(() => {})
  assert.equal(openOverlays(), 2)
  // A flyout whose action left the rail unmounts: only it lets go.
  releaseA()
  releaseA()
  assert.equal(openOverlays(), 1)
  releaseB()
  assert.equal(openOverlays(), 0)
})

test('a press on the stage closes every overlay, wherever it lives', () => {
  const closed = []
  const releases = ['flyout', 'menu', 'panel menu'].map((name) => holdOverlay(() => closed.push(name)))
  let notified = 0
  const unsubscribe = subscribeOverlays(() => notified++)
  closeOverlays(true)
  assert.deepEqual(closed, ['flyout', 'menu', 'panel menu'])
  assert.equal(openOverlays(), 0)
  assert.ok(notified > 0)
  assert.equal(closedFromStage(), true)
  // The overlays' own cleanup after closing is harmless.
  releases.forEach((release) => release())
  assert.equal(openOverlays(), 0)
  unsubscribe()
})

test('a guard left with nothing to close still clears', () => {
  // Self-healing: even if an overlay's close does nothing, the press clears the guard.
  holdOverlay(() => {})
  closeOverlays()
  assert.equal(openOverlays(), 0)
})
