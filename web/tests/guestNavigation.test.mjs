import test from 'node:test'
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import { stripTypeScriptTypes } from 'node:module'
const source = stripTypeScriptTypes(await readFile(new URL('../src/lib/guestNavigation.ts', import.meta.url), 'utf8'))
const { guestTools, guestTime, guestEndState, guestRemaining, guestShortTime } = await import(`data:text/javascript;base64,${Buffer.from(source).toString('base64')}`)

test('guest navigation shows only the tools supported by the exact granted rights', () => {
  assert.deepEqual(guestTools(['screen.view', 'input.keyboard', 'input.button.home']), [])
  assert.deepEqual(guestTools(['capture.download']), [])
  assert.deepEqual(guestTools(['files.list', 'files.download']).map(t => t.id), ['files'])
  assert.deepEqual(guestTools(['camera.record', 'capture.download']).map(t => t.id), ['camera'])
  assert.deepEqual(guestTools(['talk.virtual_microphone', 'terminal.root']).map(t => t.id), ['sound', 'terminal'])
  assert.deepEqual(guestTools(['clipboard.read', 'screen.snapshot']).map(t => t.id), ['console'])
})

test('guest countdown is bounded and displays hours for long grants', () => {
  assert.equal(guestTime(-1), '0:00'); assert.equal(guestTime(59.2), '1:00')
  assert.equal(guestTime(3600), '1:00:00'); assert.equal(guestTime(86400), '24:00:00')
})

test('closed guests distinguish revoked, revised and temporarily disconnected sessions', () => {
  const previous = { session_id: 'disposable-session', authorization_revision: 1 }
  assert.equal(guestEndState(previous, null), 'Access ended')
  assert.equal(guestEndState(previous, { ...previous, session_id: 'another-session' }), 'Access ended')
  assert.equal(guestEndState(previous, { ...previous, authorization_revision: 2 }), 'Permissions changed')
  assert.equal(guestEndState(previous, previous), 'Session disconnected')
})

test('time left reads in words for the identity card and short on the rail', () => {
  assert.equal(guestRemaining(0), 'Expired')
  assert.equal(guestRemaining(35), '35 s left')
  assert.equal(guestRemaining(42 * 60), '42 min left')
  assert.equal(guestRemaining(41 * 60 + 1), '42 min left')
  assert.equal(guestRemaining(120 * 60), '2 h left')
  assert.equal(guestRemaining(95 * 60), '1 h 35 min left')
  assert.equal(guestShortTime(35), '35s')
  assert.equal(guestShortTime(42 * 60), '42m')
  assert.equal(guestShortTime(5 * 3600), '5h')
})
