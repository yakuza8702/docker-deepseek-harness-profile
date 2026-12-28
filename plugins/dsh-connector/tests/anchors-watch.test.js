import test from 'node:test'
import assert from 'node:assert/strict'
import { anchorHints } from '../lib/anchors.js'
import { watchRun } from '../lib/watch.js'

test('anchorHints names the Dockerfile step and the moved patch base', () => {
  const hints = anchorHints('Dockerfile:513\nERROR: auth-fix.patch does not apply (HEAD a27af8b2726e); expect-base 841f76d3')
  assert.ok(hints.some(hint => hint.includes('Dockerfile:513')))
  assert.ok(hints.some(hint => hint.includes('841f76d3')))
})

test('anchorHints recognises the plugin-manager slot anchor', () => {
  const hints = anchorHints('slot declaration seen 1x, render site 0x; expected 1 each')
  assert.equal(hints.length, 1)
  assert.ok(hints[0].includes('patch-plugin-manager-page.mjs'))
})

test('anchorHints stays quiet on unrelated logs', () => {
  assert.deepEqual(anchorHints('npm ERR! code EACCES'), [])
})

test('watchRun records transitions and stops at completion', async () => {
  const states = [
    { run: { id: 7, status: 'in_progress', conclusion: null }, jobs: [] },
    { run: { id: 7, status: 'in_progress', conclusion: null }, jobs: [] },
    { run: { id: 7, status: 'completed', conclusion: 'failure' }, jobs: [{ id: 1, name: 'build', status: 'completed', conclusion: 'failure' }] },
  ]
  let calls = 0
  const watched = await watchRun({
    detail: async () => states[Math.min(calls++, states.length - 1)],
    runId: 7, intervalMs: 1, maxWaitMs: 1000, sleep: async () => {},
  })
  assert.equal(watched.timedOut, false)
  assert.deepEqual(watched.transitions.map(t => `${t.status}/${t.conclusion}`), ['in_progress/null', 'completed/failure'])
  assert.equal(watched.final.run.conclusion, 'failure')
})

test('watchRun bounds itself with timedOut', async () => {
  let now = 0
  const watched = await watchRun({
    detail: async () => ({ run: { id: 8, status: 'in_progress', conclusion: null }, jobs: [] }),
    runId: 8, intervalMs: 10, maxWaitMs: 25, sleep: async (ms) => { now += ms },
  })
  assert.equal(watched.timedOut, true)
  assert.equal(watched.transitions.length, 1)
})
