#!/usr/bin/env node
/**
 * tests/proxy-callback.mjs — the sign-in callback passthrough, proved locally.
 *
 * WHY THIS EXISTS
 * ---------------
 * 0.2.3-alpha.2 admits the account callback through a `webserver/request`
 * listener that only accepts a request whose received Host equals the origin the
 * attempt registered (the browser-facing one). The profile proxy rewrote every
 * Host to the loopback authority, so a localhost Web sign-in through this proxy
 * produced a callback DSH could not recognize — the "Sign in does nothing"
 * regression. The proxy now preserves the browser-facing Host for the exact
 * callback GET and streams that response untouched.
 *
 * WHAT IT PROVES (no network, no image, no docker):
 *   1. a loopback `GET /oauth/callback` reaches DSH with the BROWSER's Host;
 *   2. its 302, 204, and 200 responses arrive byte for byte, with their own CSP
 *      and headers, and with no HTML/JS rewriting;
 *   3. the VM gate cookie is not minted and the zero-auth boot token is never
 *      appended to that response (a 401 stays a single 401);
 *   4. Basic Auth still gates the route: an unauthenticated callback never
 *      reaches DSH, an authenticated one does and keeps its Host;
 *   5. every other request keeps the old behaviour — Host rewritten, navigation
 *      401 retried with the boot token, HTML polyfill injected, VM gate issued;
 *   6. a callback carrying a public Host is NOT special-cased.
 *
 * The upstream is a local stub. Nothing here may depend on the real DeepSeek edge.
 */
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import http from "node:http";
import net from "node:net";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const HERE = dirname(fileURLToPath(import.meta.url));
const PROXY = join(HERE, "..", "docker", "proxy.mjs");
const TOKEN = "boot-token-for-callback-test";

let failures = 0;
let checks = 0;
/** Run one named assertion, printing immediately (CI logs stream). */
async function check(name, fn) {
  checks += 1;
  try {
    await fn();
    console.log(`  ok   ${name}`);
  } catch (error) {
    failures += 1;
    console.log(`  FAIL ${name} — ${error.message}`);
  }
}

/** A port the OS just handed out; the tiny race is acceptable for a local stub. */
function freePort() {
  return new Promise((resolve, reject) => {
    const server = net.createServer();
    server.once("error", reject);
    server.listen(0, "127.0.0.1", () => {
      const address = server.address();
      const port = address && typeof address === "object" ? address.port : 0;
      server.close(() => resolve(port));
    });
  });
}

/** Send one request to the proxy; Host is explicit only when a case needs it. */
function call(port, path, { method = "GET", headers = {} } = {}) {
  return new Promise((resolve, reject) => {
    const request = http.request({ host: "127.0.0.1", port, method, path, headers }, (response) => {
      const chunks = [];
      response.on("data", (chunk) => chunks.push(chunk));
      response.on("end", () => resolve({
        status: response.statusCode,
        headers: response.headers,
        body: Buffer.concat(chunks),
      }));
    });
    request.on("error", reject);
    request.end();
  });
}

const home = mkdtempSync(join(tmpdir(), "proxy-callback-"));
const tokenFile = join(home, "token");
writeFileSync(tokenFile, `${TOKEN}\n`);
const seen = [];
const upstream = http.createServer((req, res) => {
  seen.push({ method: req.method, url: req.url, host: req.headers.host, authorization: req.headers.authorization });
  const url = new URL(req.url ?? "/", "http://upstream.invalid");
  if (url.pathname === "/oauth/callback") {
    const kind = url.searchParams.get("case");
    if (kind === "redirect") {
      res.writeHead(302, {
        location: "https://platform.deepseek.com/dsh/authorized?result=test",
        "content-security-policy": "default-src 'none'; frame-ancestors 'none'",
        "cache-control": "no-store",
        "x-upstream-mark": "callback-redirect",
      });
      res.end();
      return;
    }
    if (kind === "page") {
      const body = "<!doctype html><html><body><p>Sign-in failed.</p></body></html>";
      res.writeHead(200, {
        "content-type": "text/html; charset=utf-8",
        "content-security-policy": "default-src 'none'; frame-ancestors 'none'",
        "content-length": Buffer.byteLength(body),
      });
      res.end(body);
      return;
    }
    if (kind === "empty") {
      res.writeHead(204, { "cache-control": "no-store" });
      res.end();
      return;
    }
    res.writeHead(401, { "content-type": "text/html; charset=utf-8" });
    res.end("<html><body>sign in</body></html>");
    return;
  }
  if (url.pathname === "/page") {
    res.writeHead(200, { "content-type": "text/html; charset=utf-8" });
    res.end("<!doctype html><html><head></head><body><p>page</p></body></html>");
    return;
  }
  if (url.pathname === "/app") {
    if (String(req.url).includes(`token=${TOKEN}`)) {
      res.writeHead(200, { "content-type": "text/html; charset=utf-8" });
      res.end("<!doctype html><html><head></head><body><p>app</p></body></html>");
      return;
    }
    res.writeHead(401, { "content-type": "text/html; charset=utf-8" });
    res.end("<html><body>sign in</body></html>");
    return;
  }
  res.writeHead(404, { "content-type": "text/plain" });
  res.end("not found");
});
await new Promise((resolve) => upstream.listen(0, "127.0.0.1", resolve));
const upstreamPort = upstream.address().port;
const dshAuthority = `127.0.0.1:${upstreamPort}`;

/** Start one proxy instance pointed at the stub; resolves after it listens. */
async function startProxy(env) {
  const port = await freePort();
  const child = spawn(process.execPath, [PROXY], {
    env: {
      ...process.env,
      PROXY_HOST: "127.0.0.1",
      PROXY_PORT: String(port),
      DSH_HOST: "127.0.0.1",
      DSH_PORT: String(upstreamPort),
      DSH_HOME: join(home, "dsh"),
      DSH_TOKEN_FILE: tokenFile,
      DSH_DESKTOP_ENABLED: "0",
      PROXY_UNLOCK_REMOTE_SETTINGS: "1",
      ...env,
    },
    stdio: ["ignore", "pipe", "pipe"],
  });
  let output = "";
  await new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error(`proxy did not listen: ${output}`)), 20_000);
    const done = () => { clearTimeout(timer); resolve(); };
    child.stdout.on("data", (chunk) => {
      output += chunk;
      if (output.includes("[proxy] listening")) done();
    });
    child.stderr.on("data", (chunk) => { output += chunk; });
    child.once("exit", (code) => { clearTimeout(timer); reject(new Error(`proxy exited ${code}: ${output}`)); });
  });
  return {
    port,
    authority: `127.0.0.1:${port}`,
    async stop() {
      if (child.exitCode !== null) return;
      const exited = new Promise((resolve) => child.once("exit", resolve));
      child.kill("SIGTERM");
      await exited;
    },
  };
}

const browserHeaders = { "sec-fetch-mode": "navigate", accept: "text/html" };
const proxy = await startProxy({});

/** Requests the upstream received for one callback case. */
const callbackRequests = (kind) => seen.filter((entry) => String(entry.url).startsWith(`/oauth/callback?case=${kind}`));

await check("a callback reaches DSH with the browser-facing Host, not the loopback authority", async () => {
  const response = await call(proxy.port, "/oauth/callback?case=redirect&code=one&state=two", { headers: browserHeaders });
  assert.equal(response.status, 302);
  const received = callbackRequests("redirect");
  assert.equal(received.length, 1);
  assert.equal(received[0].host, proxy.authority);
  assert.notEqual(received[0].host, dshAuthority);
  assert.equal(received[0].url, "/oauth/callback?case=redirect&code=one&state=two");
});

await check("the 302 keeps its Location, CSP, cache policy and body", async () => {
  const response = await call(proxy.port, "/oauth/callback?case=redirect&code=one&state=two", { headers: browserHeaders });
  assert.equal(response.status, 302);
  assert.equal(response.headers.location, "https://platform.deepseek.com/dsh/authorized?result=test");
  assert.equal(response.headers["content-security-policy"], "default-src 'none'; frame-ancestors 'none'");
  assert.equal(response.headers["cache-control"], "no-store");
  assert.equal(response.headers["x-upstream-mark"], "callback-redirect");
  assert.equal(response.body.length, 0);
  assert.equal(response.headers["set-cookie"], undefined);
});

await check("the 200 failure page is byte-identical with no HTML or script rewriting", async () => {
  const response = await call(proxy.port, "/oauth/callback?case=page&code=one&state=two", { headers: browserHeaders });
  assert.equal(response.status, 200);
  assert.equal(response.body.toString("utf8"),
    "<!doctype html><html><body><p>Sign-in failed.</p></body></html>");
  assert.ok(!response.body.toString("utf8").includes("randomUUID"));
  assert.equal(response.headers["content-security-policy"], "default-src 'none'; frame-ancestors 'none'");
  assert.equal(response.headers["content-length"], String(response.body.length));
});

await check("the 204 arrives empty and untouched", async () => {
  const response = await call(proxy.port, "/oauth/callback?case=empty", { headers: browserHeaders });
  assert.equal(response.status, 204);
  assert.equal(response.body.length, 0);
  assert.equal(response.headers["cache-control"], "no-store");
});

await check("the callback response mints no VM gate cookie", async () => {
  for (const kind of ["redirect", "page", "empty"]) {
    const response = await call(proxy.port, `/oauth/callback?case=${kind}`, { headers: browserHeaders });
    const cookies = [].concat(response.headers["set-cookie"] ?? []).join(";");
    assert.ok(!cookies.includes("dsh_vm_gate"), `${kind} response set a VM gate cookie`);
  }
});

await check("a 401 callback is never retried with the zero-auth boot token", async () => {
  const before = seen.length;
  const response = await call(proxy.port, "/oauth/callback?case=unauthorized", { headers: browserHeaders });
  assert.equal(response.status, 401);
  const after = seen.slice(before);
  assert.equal(after.length, 1);
  assert.ok(!after[0].url.includes("token="));
  assert.ok(!after[0].url.includes(TOKEN));
});

await check("an ordinary page still gets the HTML polyfill, the VM cookie, and a loopback Host", async () => {
  const before = seen.length;
  const response = await call(proxy.port, "/page", { headers: browserHeaders });
  assert.equal(response.status, 200);
  const received = seen.slice(before);
  assert.equal(received.length, 1);
  assert.equal(received[0].host, dshAuthority);
  assert.ok(response.body.toString("utf8").includes("randomUUID"));
  const cookies = [].concat(response.headers["set-cookie"] ?? []).join(";");
  assert.ok(cookies.includes("dsh_vm_gate"), "the ordinary page should still receive the VM gate cookie");
});

await check("an ordinary navigation still retries a 401 with the zero-auth boot token", async () => {
  const before = seen.length;
  const response = await call(proxy.port, "/app", { headers: browserHeaders });
  assert.equal(response.status, 200);
  const after = seen.slice(before);
  assert.equal(after.length, 2);
  assert.equal(after[0].host, dshAuthority);
  assert.ok(after[1].url.includes(`token=${TOKEN}`));
});

await check("a callback with a public Host keeps the normal handling", async () => {
  const before = seen.length;
  const response = await call(proxy.port, "/oauth/callback?case=page", {
    headers: { ...browserHeaders, host: "harness.example.com" },
  });
  assert.equal(response.status, 200);
  const received = seen.slice(before);
  assert.equal(received.length, 1);
  assert.equal(received[0].host, dshAuthority);
  // Ordinary HTML handling re-injects the polyfill, which proves the route was not
  // treated as the passthrough (the body differs from the stub's exact bytes).
  assert.ok(response.body.toString("utf8").includes("randomUUID"));
});

await check("a non-GET callback keeps the normal handling", async () => {
  const before = seen.length;
  const response = await call(proxy.port, "/oauth/callback?case=page", {
    method: "POST",
    headers: { "content-type": "application/x-www-form-urlencoded", "sec-fetch-mode": "navigate" },
  });
  assert.equal(response.status, 200);
  const received = seen.slice(before);
  assert.equal(received.length, 1);
  assert.equal(received[0].method, "POST");
  assert.equal(received[0].host, dshAuthority);
});

await check("a lookalike callback path keeps the normal handling", async () => {
  const before = seen.length;
  await call(proxy.port, "/oauth/callback-extra?case=page", { headers: browserHeaders });
  const received = seen.slice(before);
  assert.equal(received.length, 1);
  assert.equal(received[0].host, dshAuthority);
});

const guarded = await startProxy({ PROXY_USERNAME: "test-user", PROXY_PASSWORD: "test-pass" });

await check("Basic Auth still refuses an unauthenticated callback before it reaches DSH", async () => {
  const before = seen.length;
  const response = await call(guarded.port, "/oauth/callback?case=redirect", { headers: browserHeaders });
  assert.equal(response.status, 401);
  assert.ok(response.headers["www-authenticate"]?.includes("Basic"));
  assert.equal(seen.length, before);
});

await check("an authenticated callback is forwarded with its Host preserved", async () => {
  const credentials = Buffer.from("test-user:test-pass").toString("base64");
  const response = await call(guarded.port, "/oauth/callback?case=redirect", {
    headers: { ...browserHeaders, authorization: `Basic ${credentials}` },
  });
  assert.equal(response.status, 302);
  const received = callbackRequests("redirect").at(-1);
  assert.equal(received.host, guarded.authority);
});

await guarded.stop();
await proxy.stop();
upstream.close();
upstream.closeAllConnections?.();
rmSync(home, { recursive: true, force: true });

console.log(`\n${checks - failures}/${checks} checks passed`);
process.exit(failures === 0 ? 0 : 1);
