#!/usr/bin/env node
/**
 * Give the Plugins page a slot ABOVE its groups.
 *
 * WHY THIS EXISTS
 * ---------------
 * The Plugins page (`@deepseek-ai/dsh-client-ui-plugin-manager`) supports
 * contributing INTO its groups — a `plugins.item` card lands inside "Official",
 * after the shipped cards — but there is no extension point *above* them. DSH
 * Desktop gets its top sections ("Plugin market", "Remote Control", "Computer
 * Use") by patching this very package (patches/dsh-client-ui-plugin-manager@…),
 * which adds slots of its own. This image needs the same shape for its integrated
 * feature, so it does the same thing here, at build time and content-anchored:
 *
 *   1. the page DECLARES a child slot `plugins.page.top` in its own slot contract
 *      (declaring is what authorises rendering the key), and
 *   2. the page RENDERS it immediately before the first group of its main list —
 *      `basic` since 0.2.1-alpha.2, `official` before that (both shapes are
 *      anchored; see ANCHOR_RENDER_VARIANTS).
 *
 * `dsh-plugins-page-extras` then registers the component that fills it.
 *
 * It also keeps this installation's INTEGRATED bundles out of the page's list, so a
 * feature that has moved into the top section stops having a card of its own
 * underneath: a bundle is listed only when it is a profile dependency or a shipped
 * optional bundle, and the page already excludes the names in its own exclusion set.
 * Without this the same feature appears twice — as the top row and again under
 * "Installed" — which is not the layout of the Desktop page this mirrors. Rather than
 * editing that set (its name and its home have both moved upstream), the patch
 * declares `DSH_IMAGE_HIDDEN_BUNDLES` beside the page's exclusion filter and ANDs it
 * into the guard.
 *
 * Every anchor is asserted present and unique; the patch is idempotent and FAILS
 * THE BUILD if upstream moves one — an upstream refactor must never silently drop
 * the section or resurrect the duplicate card (same philosophy as
 * tools/patch-browser-use-exclusivity.mjs).
 *
 * Usage: node tools/patch-plugin-manager-page.mjs <node_modules-root> [...]
 */
import fs from "node:fs";
import path from "node:path";

const PACKAGE = "@deepseek-ai/dsh-client-ui-plugin-manager";
const TARGET_SUBPATH = path.join("lib", "client.js");
/** Kept for the log messages: the path as it looks in a flat (npm) install. */
const TARGET = path.join(PACKAGE, TARGET_SUBPATH);

const MARKER = "plugins.page.top";

// 1. The slot contract: the page declares the child slots it renders. The file is
//    NOT minified — the declaration is a multi-line block — so this anchor is
//    whitespace-tolerant and the replacement CLONES the matched block (keeping the
//    file's own indentation) instead of hardcoding a layout.
// 0.2.2-rc.2 changed the BUILD, not the page: the bundle is now emitted by a
// minifier that uses backticks and one line, so
//     "plugins.item": {
//       kind: "list",
//       scope: "root"
//     },
// became
//     "plugins.item":{kind:`list`,scope:`root`},
// and the old literal (double quotes + newlines) matched 0 times — the CI build
// failed at step #394 with "slot declaration seen 0x". The anchor is now a regex
// over the SHAPE (either quote style, any whitespace) and still requires exactly
// one match: a third shape fails the build instead of silently dropping the slot.
const ANCHOR_DECL = /([ \t]*)(["`])plugins\.item\2\s*:\s*\{[^{}]*?kind\s*:\s*(["`])list\3[^{}]*?scope\s*:\s*(["`])root\4[^{}]*?\}\s*,/u;

// 2. The render site: immediately before the FIRST group of the page's main list —
//    the group the shipped bundles live in. Upstream renamed it in 0.2.1-alpha.2:
//    `renderGroup("official", t("officialTitle"), officialCards)` became
//    `renderGroup("basic", t("basicTitle"), basicCards)`, and the page now renders
//    three groups (basic / extensions / bundles) instead of one official list.
//    Three shapes are listed, newest first: the image may be built against any of
//    channel, the first variant that appears EXACTLY ONCE wins, and a third shape
//    fails the build with every variant's count printed — so the next re-anchor is
//    a one-line change instead of a bisect through a 200 KB bundle.
const ANCHOR_RENDER_VARIANTS = [
  {
    // 0.4.0-rc.1 restructured the page again: the workspace div is a TWO-COLUMN grid
    // (nav shell + detail pane) and renderGroup(...) is gone, so splicing into its
    // children shifts both panes into squeezed columns. The slot goes into the DETAIL
    // PANE's content children instead — first child, i.e. above every entry in the
    // main column; insertAfterGroup splices after capture 1 (`children:[`).
    since: "0.4.0-rc.1+ (detail pane content children)",
    re: /(children:\[)(workspaceDetail,activated!==void 0)/u,
    insertAfterGroup: 1,
  },
  {
    since: "0.2.1-alpha.2+ (either quote style / minifier output)",
    re: /renderGroup\(\s*(["`])basic\1\s*,\s*t\(\s*(["`])basicTitle\2\s*\)\s*,\s*basicCards\s*\)/u,
  },
  {
    since: "<= 0.2.1-alpha.1",
    re: /renderGroup\(\s*(["`])official\1\s*,\s*t\(\s*(["`])officialTitle\2\s*\)\s*,\s*officialCards\s*\)/u,
  },
];

// 3. The page's own exclusion test: `…filter(p => !<SET>.has(p.name))`, the filter
//    that keeps names out of the list even when the profile declares them as
//    dependencies.
//
//    This anchors on the FILTER SHAPE, never on a symbol name. Upstream renamed the
//    set from BUILTIN_PROFILE_BUNDLES to HIDDEN_BUNDLES in 0.2.2-alpha.2 and moved
//    its declaration into @deepseek-ai/dsh-official-bundles, which is exactly what a
//    name anchor cannot survive — it failed the feat/tool-trim build at step #39.
//    The shape has held across every published release (0.2.1-alpha.2 .. 0.2.2-alpha.2).
//
//    Two idioms are anchored because the set may become an array: `.has(name)` for a
//    Set, `.includes(name)` for an array. The first variant that appears EXACTLY ONCE
//    wins; anything else fails the build with every count printed.
//
//    This patch never rewrites upstream's set. It declares its own beside the filter
//    and ANDs one clause in, so a rename, a retype, or the declaration moving out of
//    this file all leave it working — and upstream's own list keeps behaving as they
//    wrote it. Mirrored by tools/probe-anchors.mjs; keep the two in step.
const ANCHOR_LIST_FILTERS = [
  { kind: "has", re: /\.filter\(\s*\(?(\w+)\)?\s*=>\s*!(\w+)\.has\(\1\.name\)/u },
  { kind: "includes", re: /\.filter\(\s*\(?(\w+)\)?\s*=>\s*!(\w+)\.includes\(\1\.name\)/u },
];

/** The exclusion set this patch contributes, declared beside upstream's filter. */
const OWN_HIDDEN = "DSH_IMAGE_HIDDEN_BUNDLES";

/**
 * The bundles this installation surfaces in the top section instead of as cards:
 * the browser tooling (plugins/dsh-browser-mcp), the browser troubleshooting tools
 * (plugins/dsh-brave-devtools-mcp), the visible browser desktop with its
 * browser_open bridge (plugins/dsh-browser-desktop), the Office skills and their
 * Python payload (plugins/dsh-office), the personal VM (plugins/dsh-cua-vm), the
 * Connector (plugins/dsh-connector) and the market the market selector installs.
 * All of them keep their own switch up there, so nothing becomes uncontrollable —
 * they simply stop being listed twice.
 */
const INTEGRATED_BUNDLES = ["dsh-browser-mcp", "dsh-brave-devtools-mcp", "dsh-browser-desktop", "dsh-office", "dsh-cua-vm", "dsh-connector", "dshmarket"];

/** Occurrences of a literal, counted without regex escaping. */
const count = (text, needle) => text.split(needle).length - 1;
/** Occurrences of a pattern. */
const countRe = (text, pattern) => [...text.matchAll(new RegExp(pattern.source, pattern.flags.includes("g") ? pattern.flags : pattern.flags + "g"))].length;

/**
 * Locate PACKAGE's directory under one installation root.
 *
 * A build produces exactly ONE of three layouts, so a root-only lookup is a
 * silent no-op on the other two — which is how this patch went missing from every
 * source-channel image:
 *   npm    <root>/@deepseek-ai/<name>
 *   pnpm   <root>/.pnpm/@deepseek-ai+<name>@<version>/node_modules/@deepseek-ai/<name>
 *   source <tree>/packages/<tier>/<name>, <tree>/apps/<name>, <tree>/native/<name>
 *          — pnpm links workspace packages by SYMLINK, so the workspace copy IS
 *            the file the runtime serves and the one that must be patched.
 */
function resolvePackageDir(root) {
  const flat = path.join(root, PACKAGE);
  if (isDir(flat)) return flat;

  const store = path.join(root, ".pnpm");
  if (isDir(store)) {
    const mangled = PACKAGE.replace("/", "+");
    const hit = fs.readdirSync(store).find((entry) => entry === mangled || entry.startsWith(`${mangled}@`));
    if (hit !== undefined) {
      const dir = path.join(store, hit, "node_modules", PACKAGE);
      if (isDir(dir)) return dir;
    }
  }

  const tree = path.dirname(root);
  for (const group of ["packages", "apps", "vendor", "native"]) {
    const groupDir = path.join(tree, group);
    if (!isDir(groupDir)) continue;
    for (const entry of fs.readdirSync(groupDir)) {
      const entryDir = path.join(groupDir, entry);
      if (!isDir(entryDir)) continue;
      // packages/<tier>/<pkg>; the other groups are one level deep.
      const candidates =
        group === "packages" ? fs.readdirSync(entryDir).map((child) => path.join(entryDir, child)) : [entryDir];
      for (const dir of candidates) {
        if (packageName(dir) === PACKAGE) return dir;
      }
    }
  }
  return undefined;
}

/** A directory's package.json name, or undefined when it has none. */
function packageName(dir) {
  try {
    return JSON.parse(fs.readFileSync(path.join(dir, "package.json"), "utf8")).name;
  } catch {
    return undefined;
  }
}

/** Directory test that tolerates a dangling symlink. */
function isDir(candidate) {
  try {
    return fs.statSync(candidate).isDirectory();
  } catch {
    return false;
  }
}

const roots = process.argv.slice(2);
if (roots.length === 0) {
  console.error("usage: node tools/patch-plugin-manager-page.mjs <node_modules-root> [...]");
  process.exit(2);
}

let patched = 0;
let skipped = 0;

for (const root of roots) {
  const packageDir = resolvePackageDir(root);
  const file = packageDir === undefined ? undefined : path.join(packageDir, TARGET_SUBPATH);
  if (file === undefined || !fs.existsSync(file)) {
    console.log(`[plugins-page] skipped ${path.join(root, TARGET)} (absent in this layout)`);
    continue;
  }
  const before = fs.readFileSync(file, "utf8");

  const slotsDone = before.includes(MARKER);
  const builtinDone = INTEGRATED_BUNDLES.every((name) => before.includes(`"${name}"`));
  if (slotsDone && builtinDone) {
    console.log(`[plugins-page] already patched: ${file}`);
    skipped += 1;
    continue;
  }

  let after = before;

  if (!slotsDone) {
    const declCount = countRe(after, ANCHOR_DECL);
    const variant = ANCHOR_RENDER_VARIANTS.find((candidate) => countRe(after, candidate.re) === 1);
    if (declCount !== 1 || variant === undefined) {
      const seen = ANCHOR_RENDER_VARIANTS
        .map((candidate) => `${candidate.since} ${countRe(after, candidate.re)}x`)
        .join(", ");
      console.error(
        `[plugins-page] ERROR: anchors moved in ${file} (slot declaration seen ${declCount}x, render site: ${seen}; expected 1 each).\n` +
          `  The Plugins page cannot be extended above its groups without them, so the image refuses to build. Re-anchor this script against the new upstream code.`,
      );
      process.exit(1);
    }
    const declaration = ANCHOR_DECL.exec(after)[0];
    // Keep the file's own quote style for the KEY (a backticked key is legal, and
    // cloning the matched block is what keeps the property list valid).
    const keyed = declaration.replace(/(["`])plugins\.item\1/u, `"${MARKER}"`);
    // ORDER MATTERS: splice the render site by index FIRST, then insert the
    // declaration by unique-text replace. Doing it the other way round shifted
    // every index after the declaration and dropped `renderSlot(...)` into the
    // middle of the slot object (the file still parsed, which is why only the
    // NEXT anchor caught it).
    const anchorMatch = new RegExp(variant.re.source, "u").exec(after);
    const at = variant.insertAfterGroup === undefined ? anchorMatch.index : anchorMatch.index + anchorMatch[variant.insertAfterGroup].length;
    const withRender = after.slice(0, at)
      + `renderSlot("${MARKER}", {}), `
      + after.slice(at);
    after = withRender.replace(declaration, `${keyed}\n${declaration}`);
    console.log(`[plugins-page] render site: ${variant.since} shape`);
  }

  if (!builtinDone) {
    const candidates = ANCHOR_LIST_FILTERS.map((variant) => ({
      variant,
      hits: [...after.matchAll(new RegExp(variant.re.source, "gu"))],
    }));
    const chosen = candidates.find((candidate) => candidate.hits.length === 1);
    if (chosen === undefined) {
      const seen = candidates.map((candidate) => `${candidate.variant.kind} ${candidate.hits.length}x`).join(", ");
      console.error(
        `[plugins-page] ERROR: the exclusion-list filter anchor is gone from ${file} (${seen}; expected exactly one match).\n` +
          `  Looked for \`.filter(p => !<SET>.has(p.name))\` and \`.filter(p => !<SET>.includes(p.name))\` —\n` +
          `  ${INTEGRATED_BUNDLES.join(", ")} would come back as duplicate cards, so the image refuses to build.\n` +
          `  Re-anchor ANCHOR_LIST_FILTERS against the new upstream code (tools/probe-anchors.mjs reports the same shape).`,
      );
      process.exit(1);
    }
    const [whole, param, upstreamId] = chosen.hits[0];
    const guard = `!${upstreamId}.${chosen.variant.kind}(${param}.name)`;
    const at = after.indexOf(guard, chosen.hits[0].index);
    const declared = `const ${OWN_HIDDEN} = new Set([${INTEGRATED_BUNDLES.map((name) => `"${name}"`).join(", ")}]);`;
    // 1. Widen the guard in place: upstream's own test keeps running, ours is ANDed
    //    in beside it. Upstream's set is never rewritten, so a rename or a retype of
    //    that set cannot break this, and their exclusion behaviour is preserved.
    after = after.slice(0, at) + `${guard} && !${OWN_HIDDEN}.has(${param}.name)` + after.slice(at + guard.length);
    // 2. Declare our set on its own line above the statement holding the filter,
    //    reusing that statement's indentation so the file stays readable.
    const lineStart = after.lastIndexOf("\n", at) + 1;
    const indent = /^[ \t]*/u.exec(after.slice(lineStart, at))[0];
    after = after.slice(0, lineStart) + `${indent}${declared}\n` + after.slice(lineStart);
    console.log(`[plugins-page] exclusion list: injected ${OWN_HIDDEN} beside upstream's ${upstreamId} (${chosen.variant.kind})`);
  }

  fs.writeFileSync(file, after);
  console.log(`[plugins-page] patched: ${file} (slots ${slotsDone ? "kept" : "added"}, exclusion list ${builtinDone ? "kept" : "extended"})`);
  patched += 1;
}

if (patched === 0 && skipped === 0) {
  console.error("[plugins-page] ERROR: no plugin-manager client bundle among: " + roots.join(", "));
  process.exit(1);
}
console.log(`[plugins-page] ok — ${patched} patched, ${skipped} already patched`);
