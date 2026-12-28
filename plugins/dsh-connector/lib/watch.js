/**
 * Run watching — poll a workflow run until it reaches a terminal state.
 *
 * Pure logic over an injected `detail` fetcher so the polling loop is testable
 * without a provider: `detail(runId)` resolves to `{run, jobs}` shaped like
 * `providers/github.js#runDetail`. Transitions are recorded whenever the run's
 * status or conclusion changes, which is what a follower reports back.
 *
 * @module dsh-connector/lib/watch
 */

const TERMINAL = new Set(['completed', 'queued']) // completed terminal; queued never terminal but kept for clarity
const DONE = new Set(['completed'])

/**
 * Poll `detail` until the run is terminal or `maxWaitMs` elapses.
 *
 * @param options.detail - async (runId) => {run, jobs}.
 * @param options.runId - run to watch.
 * @param options.intervalMs - poll gap; default 15000.
 * @param options.maxWaitMs - hard bound; default 600000 (10 min).
 * @param options.sleep - injectable delay, default setTimeout promise.
 * @returns {{runId: string, transitions: Array<{at: string, status: string, conclusion: null|string}>, final: object, timedOut: boolean}}
 */
export async function watchRun({ detail, runId, intervalMs = 15000, maxWaitMs = 600000, sleep = (ms) => new Promise(resolve => setTimeout(resolve, ms)) }) {
  const startedAt = Date.now()
  const transitions = []
  let last = ''
  let final = null
  for (;;) {
    const snapshot = await detail(runId)
    const run = snapshot?.run ?? {}
    const status = String(run.status ?? 'unknown')
    const conclusion = run.conclusion ?? null
    const key = `${status}/${conclusion ?? ''}`
    if (key !== last) {
      transitions.push({ at: new Date().toISOString(), status, conclusion })
      last = key
    }
    final = snapshot
    if (DONE.has(status)) return { runId: String(runId), transitions, final, timedOut: false }
    if (Date.now() - startedAt >= maxWaitMs) return { runId: String(runId), transitions, final, timedOut: true }
    await sleep(intervalMs)
  }
}

export { TERMINAL, DONE }
