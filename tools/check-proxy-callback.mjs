#!/usr/bin/env node
/**
 * check-proxy-callback.mjs — the sign-in callback passthrough gate.
 *
 * WHAT IT GUARDS
 * --------------
 * 0.2.3-alpha.2 validates the account callback against the origin the browser
 * registered (a `webserver/request` listener that compares the received Host),
 * so the profile proxy's universal `Host: 127.0.0.1:<port>` rewrite made a
 * localhost Web sign-in unrecognizable. The fix is narrow on purpose and this
 * gate keeps it narrow:
 *
 *   1. FUNCTIONAL — `tests/proxy-callback.mjs` runs the real proxy against a
 *      local stub and proves Host preservation, untouched 302/204/200 responses
 *      (CSP and headers included), no VM gate cookie, no zero-auth token append,
 *      Basic Auth still enforced, and unchanged behaviour elsewhere.
 *   2. WIRING — the special case must stay scoped to the exact callback GET with
 *      a loopback Host, must run before the response rewriting and the retry,
 *      and must not bypass authentication.
 *
 * Usage: node tools/check-proxy-callback.mjs
 * Exit: 0 all good, 1 a wiring/functional failure, 2 the files are missing.
 */
import { spawnSync } from "node:child_process";
import { existsSync, readFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), "..");
let failures = 0;
let checks = 0;

/** Assert one property, printing the outcome immediately. */
function check(name, fn) {
  checks += 1;
  try {
    fn();
    console.log(`  ok   ${name}`);
  } catch (error) {
    failures += 1;
    console.log(`  FAIL ${name} — ${error.message}`);
  }
}

const REQUIRED = ["docker/proxy.mjs", "tests/proxy-callback.mjs"];
for (const relative of REQUIRED) {
  if (!existsSync(join(ROOT, relative))) {
    console.log(`  FAIL ${relative} is missing — this gate cannot run`);
    process.exit(2);
  }
}

const proxy = readFileSync(join(ROOT, "docker/proxy.mjs"), "utf8");

check("proxy.mjs parses", () => {
  const result = spawnSync(process.execPath, ["--check", join(ROOT, "docker/proxy.mjs")], { encoding: "utf8" });
  if (result.status !== 0) throw new Error((result.stderr || "").split("\n")[0] || `exit ${result.status}`);
});

check("the callback route is identified by method, exact path, and a loopback Host", () => {
  const fn = proxy.slice(proxy.indexOf("function isSignInCallback"), proxy.indexOf("function forwardToUpstream"));
  if (!/req\.method !== "GET"/.test(fn)) throw new Error("the method is not restricted to GET");
  if (!/split\("\?"\)\[0\] !== CALLBACK_PATH/.test(fn)) throw new Error("the path is not an exact match");
  for (const host of ['"localhost"', '"127.0.0.1"', '"[::1]"']) {
    if (!fn.includes(host)) throw new Error(`the loopback host ${host} is not recognised`);
  }
});

check("the browser-facing Host is preserved only for that route", () => {
  if (!/const callback = isSignInCallback\(req\)/.test(proxy)) throw new Error("forwardToUpstream does not classify the request");
  if (!/headers\.host = callback \?/.test(proxy)) throw new Error("the Host rewrite is not conditional");
});

check("the callback response is streamed before any rewriting or zero-auth retry", () => {
  const forward = proxy.slice(proxy.indexOf("function forwardToUpstream"), proxy.indexOf("const server = http.createServer"));
  const body = forward.slice(forward.indexOf("(upRes) => {"));
  const passthrough = body.indexOf("if (callback) {");
  const retry = body.indexOf("upRes.statusCode === 401");
  if (passthrough < 0) throw new Error("the callback branch is gone");
  if (retry < 0) throw new Error("the zero-auth retry is gone");
  if (passthrough > retry) throw new Error("the passthrough runs after the zero-auth retry");
  if (!/upRes\.pipe\(res\)/.test(body.slice(passthrough, retry))) throw new Error("the callback body is not piped untouched");
});

check("the VM gate cookie is not issued for the callback route", () => {
  if (!/if \(!isSignInCallback\(req\)\) issueVmGate\(req, res\)/.test(proxy)) {
    throw new Error("issueVmGate is not skipped for the callback");
  }
});

check("Basic Auth is still checked before the route (no bypass added)", () => {
  const handler = proxy.slice(proxy.indexOf("const server = http.createServer"), proxy.indexOf("server.on(\"upgrade\""));
  if (!/if \(!checkAuth\(req, false\)\) return deny\(res, false\)/.test(handler)) throw new Error("the auth gate moved or vanished");
  if (/isSignInCallback\(req\)[\s\S]{0,80}checkAuth/.test(handler)) throw new Error("the callback is exempted from authentication");
  if (!proxy.includes("AUTH_ENABLED")) throw new Error("Basic Auth itself is gone");
});

check("the proxy's own callback suite passes (Host, 302/204/200, cookies, token, auth)", () => {
  const result = spawnSync(process.execPath, [join(ROOT, "tests/proxy-callback.mjs")], { encoding: "utf8", timeout: 180_000 });
  if (result.status !== 0) {
    const lines = `${result.stdout ?? ""}${result.stderr ?? ""}`.split("\n").filter((line) => /FAIL|Error|error/.test(line));
    throw new Error(lines.slice(0, 6).join(" | ") || `exit ${result.status}`);
  }
});

console.log(`\n${checks - failures}/${checks} checks passed`);
process.exit(failures === 0 ? 0 : 1);
