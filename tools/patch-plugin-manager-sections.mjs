#!/usr/bin/env node
/**
 * Reorder the Plugins page sidebar so contributed workspace sections (the
 * `pluginSections` registry, e.g. dsh-plugins-page-extras' "DSH-Profile") render
 * BEFORE the Built-in group instead of after it.
 *
 * Upstream builds `mineGroups` as [installed, builtin, ...sections]; the sidebar
 * therefore shows contributed sections below Built-in. This patch moves the
 * `...sections.map(...)` spread ahead of the builtin object literal so the order
 * becomes [installed, ...sections, builtin].
 *
 * Anchored on the exact source text of packages/client/ui-plugin-manager/src/
 * client/PluginManagerPage.tsx (readable TSX in the source channel). Fails loud
 * when an anchor is missing or already applied twice. Idempotent: a second run
 * detects the moved spread and exits 0 without touching the file.
 *
 *   node tools/patch-plugin-manager-sections.mjs [path-to-PluginManagerPage.tsx]
 */
import fs from 'node:fs'

const target = process.argv[2] ?? new URL('../packages/client/ui-plugin-manager/src/client/PluginManagerPage.tsx', import.meta.url).pathname
const src = fs.readFileSync(target, 'utf8')

const BUILTIN_BLOCK_START = `    {\n      id: 'builtin',\n`
const SECTIONS_SPREAD_START = `    ...sections.map((section) => {`

if (!src.includes(BUILTIN_BLOCK_START)) {
  console.error(`patch-plugin-manager-sections: anchor "id: 'builtin'" group not found in ${target}`)
  process.exit(1)
}
const spreadAt = src.indexOf(SECTIONS_SPREAD_START)
if (spreadAt === -1) {
  console.error(`patch-plugin-manager-sections: anchor "...sections.map((section) => {" not found in ${target}`)
  process.exit(1)
}

// Already applied? The spread must sit before the builtin block.
const builtinAt = src.indexOf(BUILTIN_BLOCK_START)
if (spreadAt < builtinAt) {
  console.log('patch-plugin-manager-sections: already applied — sections spread precedes builtin group')
  process.exit(0)
}

// Cut the whole spread expression: from its start to the closing "    })\n" that
// ends the map callback plus the trailing comma line.
const closeMarker = `\n    }),\n`
const closeAt = src.indexOf(closeMarker, spreadAt)
if (closeAt === -1) {
  console.error(`patch-plugin-manager-sections: closing marker of the sections spread not found in ${target}`)
  process.exit(1)
}
const spreadEnd = closeAt + closeMarker.length
const spreadBlock = src.slice(spreadAt, spreadEnd)

let out = src.slice(0, spreadAt) + src.slice(spreadEnd)
// Re-insert the spread immediately before the builtin block in the rewritten text.
const newBuiltinAt = out.indexOf(BUILTIN_BLOCK_START)
out = out.slice(0, newBuiltinAt) + spreadBlock + out.slice(newBuiltinAt)

fs.writeFileSync(target, out)
console.log(`patch-plugin-manager-sections: moved sections spread before builtin group in ${target}`)