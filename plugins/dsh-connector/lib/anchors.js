/**
 * Anchor-aware failure hints.
 *
 * A failing CI step in this ecosystem is almost always a pinned anchor that the
 * upstream moved: an `--expect-base` sha, a slot declaration a patch script greps
 * for, or a Dockerfile line number. Turning the log text into "re-anchor X" saves
 * the manual grep-and-clone round trip every time.
 *
 * @module dsh-connector/lib/anchors
 */

/**
 * Extract re-anchor suggestions from failing step log text.
 * @param text - log text of the failed job/step.
 * @returns string[] — empty when nothing recognizable is present.
 */
export function anchorHints(text) {
  const body = String(text ?? '')
  const hints = []
  const dockerfile = body.match(/Dockerfile:(\d+)/g)
  if (dockerfile !== null) hints.push(`re-anchor the failing Dockerfile step(s): ${[...new Set(dockerfile)].join(', ')}`)
  const base = body.match(/expect-base ([0-9a-f]{7,40})/i)
  if (base !== null) hints.push(`patch base anchor moved: expected ${base[1]}; re-run the applier's dry-run against the new upstream tag and rebase`)
  if (/slot declaration seen/i.test(body)) hints.push('plugin-manager slot declaration moved upstream; re-anchor tools/patch-plugin-manager-page.mjs against the new bundle')
  if (/does not apply/i.test(body) && !/expect-base/.test(body)) hints.push('a patch no longer applies to this tree; dry-run it against the current upstream tag before rebuilding')
  return hints
}
