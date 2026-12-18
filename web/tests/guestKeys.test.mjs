import test from 'node:test'
import assert from 'node:assert/strict'
import { GuestKeys } from '../src/lib/guestKeys.ts'

const usage = (code) => ({ KeyA: 4, ShiftLeft: 0xe1, Escape: 0x29 })[code]
const stage = { id: 'stage' }
const field = { id: 'field' }
const key = (code, target = stage, extra = {}) => ({ code, target, prevented: false, preventDefault() { this.prevented = true }, ...extra })
const setup = () => {
  const sent = [], escaped = []
  const keys = new GuestKeys((u, down) => sent.push([u, down]), usage, () => escaped.push(true), (target) => target === field)
  return { keys, sent, escaped }
}

test('a held key is released when focus moves into local UI', () => {
  const { keys, sent } = setup()
  keys.keydown(key('ShiftLeft'))
  keys.focusin({ target: stage })
  assert.deepEqual(sent, [[0xe1, 1]])
  keys.focusin({ target: field })
  assert.deepEqual(sent, [[0xe1, 1], [0xe1, 0]])
  // The stale keyup that follows in the field sends nothing more.
  keys.keyup(key('ShiftLeft', field))
  assert.deepEqual(sent, [[0xe1, 1], [0xe1, 0]])
})

test('a held key is released even when its keyup lands in local UI', () => {
  const { keys, sent } = setup()
  keys.keydown(key('KeyA'))
  const up = key('KeyA', field)
  keys.keyup(up)
  assert.deepEqual(sent, [[4, 1], [4, 0]])
  // The field keeps its own default behaviour.
  assert.equal(up.prevented, false)
})

test('keys typed into local UI stay there; unheld keyups are ignored', () => {
  const { keys, sent } = setup()
  keys.keydown(key('KeyA', field))
  keys.keyup(key('KeyA', field))
  keys.keyup(key('KeyA'))
  assert.deepEqual(sent, [])
})

test('repeats and compositions are not forwarded; Escape hands the keyboard back', () => {
  const { keys, sent, escaped } = setup()
  keys.keydown(key('KeyA', stage, { repeat: true }))
  keys.keydown(key('KeyA', stage, { isComposing: true }))
  const escape = key('Escape')
  keys.keydown(escape)
  assert.deepEqual(sent, [])
  assert.deepEqual([escaped.length, escape.prevented], [1, true])
  keys.keydown(key('Escape', field))
  assert.equal(escaped.length, 1)
})

test('release lets go of everything held, once', () => {
  const { keys, sent } = setup()
  keys.keydown(key('KeyA'))
  keys.keydown(key('ShiftLeft'))
  keys.release()
  keys.release()
  assert.deepEqual(sent, [[4, 1], [0xe1, 1], [4, 0], [0xe1, 0]])
})
