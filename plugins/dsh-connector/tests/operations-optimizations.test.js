import test from 'node:test'
import assert from 'node:assert/strict'
import { mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { createOperations } from '../lib/operations.js'

function testContext() {
  return { credentials: { resolve: async () => ({ value: 'test-token', source: 'test' }) } }
}

test('run_dispatch cancelSiblings cancels only pre-existing active runs', async () => {
  const operations = createOperations({
    ctx: testContext(),
    config: { github: { apiBase: 'https://api.github.com', defaultAlias: 'default', credentialRef: 'GITHUB_TOKEN' } },
    workspaceRoot: tmpdir(),
  })
  const originalFetch = globalThis.fetch
  const calls = []
  const cancelled = []
  let dispatched = false
  globalThis.fetch = async (url, init = {}) => {
    const method = init.method ?? 'GET'
    const target = String(url)
    if (target === 'https://api.github.com/user') {
      return new Response(JSON.stringify({ login: 'test-user' }), { status: 200, headers: { 'content-type': 'application/json' } })
    }
    if (method === 'GET' && target.startsWith('https://api.github.com/repos/acme/widgets/actions/runs?')) {
      calls.push('list')
      const runs = [
        { id: 1, name: 'ci.yml', status: 'in_progress' },
        { id: 2, name: 'ci.yml', status: 'completed' },
      ]
      if (dispatched) runs.push({ id: 99, name: 'ci.yml', status: 'queued' })
      return new Response(JSON.stringify({ workflow_runs: runs }), { status: 200, headers: { 'content-type': 'application/json' } })
    }
    if (method === 'POST' && target === 'https://api.github.com/repos/acme/widgets/actions/workflows/ci.yml/dispatches') {
      calls.push('dispatch')
      dispatched = true
      return new Response(null, { status: 204 })
    }
    if (method === 'POST' && /\/actions\/runs\/[0-9]+\/cancel$/u.test(target)) {
      const id = /\/actions\/runs\/([0-9]+)\/cancel$/u.exec(target)[1]
      calls.push(`cancel:${id}`)
      cancelled.push(id)
      return new Response(null, { status: 202 })
    }
    throw new Error(`unexpected fetch ${method} ${target}`)
  }
  try {
    const result = await operations.repoAction({
      provider: 'github', action: 'run_dispatch', owner: 'acme', repo: 'widgets',
      workflow: 'ci.yml', ref: 'main', cancelSiblings: true,
    })
    assert.equal(result.dispatched, true)
    assert.deepEqual(cancelled, ['1'])
    assert.deepEqual(result.cancelledSiblings, ['1'])
    assert.deepEqual(calls, ['list', 'dispatch', 'cancel:1'])
  } finally {
    globalThis.fetch = originalFetch
  }
})

test('Cloudflare push works without a git working tree', async () => {
  const root = await mkdtemp(join(tmpdir(), 'connector-cloudflare-push-'))
  const project = join(root, 'pages-project')
  const bin = join(root, 'bin')
  const log = join(root, 'wrangler.log')
  await mkdir(project)
  await mkdir(bin)
  await writeFile(join(bin, 'npx'), `#!/bin/sh\nprintf '%s\\n' "$@" >> ${JSON.stringify(log)}\nexit 0\n`, { mode: 0o755 })
  const operations = createOperations({
    ctx: testContext(),
    config: { cloudflare: { apiBase: 'https://api.cloudflare.com', defaultAlias: 'default', credentialRef: 'CLOUDFLARE_API_TOKEN' } },
    workspaceRoot: root,
  })
  const previousPath = process.env.PATH
  process.env.PATH = `${bin}:${previousPath ?? ''}`
  try {
    const dry = await operations.push({ provider: 'cloudflare', path: 'pages-project', dryRun: true })
    assert.equal(dry.ok, true)
    assert.equal(dry.dryRun, true)
    assert.match(dry.summary, /wrangler deploy/)

    const deployed = await operations.push({ provider: 'cloudflare', path: 'pages-project', dryRun: false, owner: 'account', repo: 'project' })
    assert.equal(deployed.ok, true)
    assert.equal(deployed.dryRun, false)
    const args = await readFile(log, 'utf8')
    assert.match(args, /deploy/)
    assert.doesNotMatch(args, /--dry-run/)
  } finally {
    if (previousPath === undefined) delete process.env.PATH
    else process.env.PATH = previousPath
    await rm(root, { recursive: true, force: true })
  }
})
