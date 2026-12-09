#!/usr/bin/env node
/**
 * seek-harness reverse proxy — the "0.0.0.0 fix" (smanx pattern).
 *
 * DeepSeek Harness' CLI intentionally refuses `--host 0.0.0.0`, so DSH is
 * bound to 127.0.0.1:$DSH_PORT inside the container and this proxy exposes
 * it on $PROXY_HOST:$PROXY_PORT with:
 *   - HTTP + WebSocket forwarding (/api/events.mux, /api/events.host, ...)
 *   - optional HTTP Basic Auth (HTTP *and* WS) when PROXY_USERNAME and
 *     PROXY_PASSWORD are both set
 *   - zero-auth LAN auto-login: the entrypoint captures the token `dsh web`
 *     prints at boot (DSH_TOKEN) and the proxy relays the 303 + session
 *     cookie it returns, so browsers just open the bare URL — no login
 *   - a crypto.randomUUID polyfill injected into served HTML — pages loaded
 *     over a LAN IP are a browser "non-secure context" where randomUUID is
 *     unavailable, which would leave the realtime WS channel pending forever
 *   - Host header rewritten to the loopback authority so DSH's browser-trust
 *     fence treats proxied requests as local (extra authorities can be
 *     whitelisted with DSH_TRUSTED_HOSTS in the entrypoint)
 *
 * Zero npm dependencies. Node >= 18.
 */
import http from "node:http";
import net from "node:net";
import fs from "node:fs";
import { createHash, randomBytes, timingSafeEqual } from "node:crypto";
// Recovery surface: when the harness cannot boot, no plugin inside it can render
// anything — this proxy is the process that survives, so it serves the failure,
// the profile list and the two fixes (switch profile / Safe Mode).
import { handleRecovery, recoveryPage, recoverySnapshot, wantsRecoveryPage } from "./recovery.mjs";

const PROXY_HOST = process.env.PROXY_HOST || "0.0.0.0";
const PROXY_PORT = parseInt(process.env.PROXY_PORT || "3080", 10);
const DSH_HOST = process.env.DSH_HOST || "127.0.0.1";
const DSH_PORT = parseInt(process.env.DSH_PORT || "3079", 10);
// ---------------------------------------------------------------------
// Browser desktop (this fork): noVNC is served on the SAME public port as the
// harness by path-routing, so the browser stack needs no second port forward —
// and, more importantly, an https page can actually embed it. A separately
// published http://host:6080 panel is blocked as mixed content on an https UI,
// which is exactly the case behind Pangolin/Cloudflare.
//   /<prefix>/...      noVNC static assets (prefix stripped for the upstream)
//   /websockify        noVNC's default websocket endpoint, kept at the root
//                      because that is what the shipped vnc.html asks for
//   /<prefix>/websockify  same thing behind the prefix, for completeness
// ---------------------------------------------------------------------
const DESKTOP_ENABLED = (process.env.DSH_DESKTOP_ENABLED ?? "1") !== "0";
const DESKTOP_PREFIX = `/${(process.env.DSH_DESKTOP_PREFIX || "desktop").replace(/^\/+|\/+$/g, "")}`;
const DESKTOP_PORT = parseInt(process.env.DSH_NOVNC_PORT || "6080", 10);
const DESKTOP_WS_PATH = "/websockify";
// ---------------------------------------------------------------------
// Personal VM port previews: /vm/port/<name>/... -> 127.0.0.1:<localPort>
// The supervisor opens a real `cua sb port-forward` and records it in
// ports.json (outside the image), so a preview survives a harness restart
// for as long as the VM does. The route inherits the proxy's auth and is
// same-origin with the harness page, which is what a build previewing an
// app on :3000 actually needs.
// ---------------------------------------------------------------------
const VM_PORT_PREFIX = "/vm/port";
const VM_PORTS_FILE = process.env.CUA_PORTS_FILE || `${process.env.CUA_VM_STORE || "/cua-vm"}/ports.json`;
// The shared desktop viewer (human takeover). `cua sb view --no-open --json`
// mints a loopback URL with a ticket in the FRAGMENT; the supervisor records
// host port + path, the browser keeps the ticket, and this proxy only moves
// bytes. Same auth as the harness because it is the same origin.
const VM_VIEW_PREFIX = "/vm/view";
const VM_VIEWS_FILE = process.env.CUA_VIEWS_FILE || `${process.env.CUA_VM_STORE || "/cua-vm"}/views.json`;
// ---------------------------------------------------------------------
// VM gate: the shared desktop and the port previews get their own layer even
// when the resource itself is protected by an SSO proxy that cannot carry an
// auth redirect through a WebSocket upgrade. The proxy sets this cookie on any
// page it serves (so the visitor has already passed whatever guards the app),
// and refuses the VM surfaces without it. Set VM_GATE_SECRET to keep it stable
// across restarts; otherwise it is minted per boot and a reload re-issues it.
// ---------------------------------------------------------------------
const VM_GATE_SECRET = process.env.VM_GATE_SECRET || randomBytes(24).toString("hex");
const VM_GATE_COOKIE = "dsh_vm_gate";

const AUTH_USER = process.env.PROXY_USERNAME || "";
const AUTH_PASS = process.env.PROXY_PASSWORD || "";
const AUTH_ENABLED = AUTH_USER !== "" && AUTH_PASS !== "";
const INJECT_POLYFILL = (process.env.PROXY_INJECT_POLYFILL ?? "1") !== "0";
const MAX_HTML_BUFFER = 8 * 1024 * 1024;
// DSH gates settings editing to loopback pages client-side (settings-scope:
// connection.isLoopback ? "host" : "memory"). For LAN use, rewrite served JS
// so every page gets host persistence. Set PROXY_UNLOCK_REMOTE_SETTINGS=0 to
// keep stock behaviour.
const UNLOCK_SETTINGS = process.env.PROXY_UNLOCK_REMOTE_SETTINGS !== "0";
const MAX_JS_BUFFER = 32 * 1024 * 1024;
// Boot token of `dsh web` (captured from its stdout by the entrypoint).
// Empty = passthrough (plain 401 from DSH reaches the client).
// The entrypoint starts this proxy BEFORE the token is printed, so the token
// is read lazily from a file too (env DSH_TOKEN wins for tests/tools).
const DSH_TOKEN = process.env.DSH_TOKEN || "";
const DSH_TOKEN_FILE = process.env.DSH_TOKEN_FILE || "/tmp/dsh-token";
let _tokenLogged = false;
function getDshToken() {
  if (DSH_TOKEN) return DSH_TOKEN;
  try {
    const t = fs.readFileSync(DSH_TOKEN_FILE, "utf8").trim();
    if (t && !_tokenLogged) {
      _tokenLogged = true;
      console.log("[proxy] zero-auth auto-login enabled (dsh web token loaded)");
    }
    return t;
  } catch {
    return "";
  }
}

// Static, non-sensitive assets are served without auth (smanx behaviour);
// forcing auth here makes browsers spam 401s for <link rel="manifest">.
const AUTH_BYPASS = new Set([
  "/manifest.webmanifest",
  "/favicon.svg",
  "/favicon.ico",
]);

const POLYFILL = `<script>(function(){try{var c=window.crypto||window.msCrypto;if(!c){window.crypto=c={}}if(typeof c.randomUUID!=="function"){c.randomUUID=function(){var b=new Uint8Array(16);if(typeof c.getRandomValues==="function"){c.getRandomValues(b)}else{for(var i=0;i<16;i++){b[i]=Math.floor(Math.random()*256)}}b[6]=b[6]&15|64;b[8]=b[8]&63|128;var h="";for(var j=0;j<16;j++){h+=(b[j]|256).toString(16).slice(1)}return h.slice(0,8)+"-"+h.slice(8,12)+"-"+h.slice(12,16)+"-"+h.slice(16,20)+"-"+h.slice(20)}}}catch(e){}})();</script>`;

function safeEqual(a, b) {
  const ab = Buffer.from(String(a));
  const bb = Buffer.from(String(b));
  if (ab.length !== bb.length) return false;
  return timingSafeEqual(ab, bb);
}

function checkAuth(req) {
  if (!AUTH_ENABLED) return true;
  if (AUTH_BYPASS.has(new URL(req.url, "http://x").pathname)) return true;
  const header = req.headers.authorization || "";
  const m = /^Basic (.+)$/i.exec(header);
  if (!m) return false;
  let decoded;
  try {
    decoded = Buffer.from(m[1], "base64").toString("utf8");
  } catch {
    return false;
  }
  const idx = decoded.indexOf(":");
  if (idx < 0) return false;
  return (
    safeEqual(decoded.slice(0, idx), AUTH_USER) &&
    safeEqual(decoded.slice(idx + 1), AUTH_PASS)
  );
}

function vmGateCookie(req) {
  const raw = String(req.headers.cookie || "");
  const match = /(?:^|;\s*)dsh_vm_gate=([^;]+)/u.exec(raw);
  return match === null ? null : decodeURIComponent(match[1]);
}

/** True when a request is part of the VM desktop or a port preview. */
function isVmSurface(req) {
  const url = String(req.url || "/");
  if (url.startsWith("/vm/view/") || url.startsWith("/vm/port/")) return true;
  return vmViewReferer(req.headers.referer) !== null;
}

/**
 * The viewer's gRPC client does NOT send cookies (connect-es omits credentials
 * for these calls), so it authenticates with the ticket instead. That ticket
 * was minted by /cua/view, which sits behind the app's own auth, and the
 * supervisor recorded its hash when the link was issued — comparing the hash is
 * what makes this proof, not merely a header that looks right.
 */
function vmGateTicketProof(req) {
  const auth = String(req.headers["x-cua-env-authorization"] || "");
  const bearer = /^Bearer\s+(.+)$/iu.exec(auth.trim());
  const url = String(req.url || "/");
  const query = url.includes("?") ? new URLSearchParams(url.slice(url.indexOf("?") + 1)).get("ticket") : null;
  const ticket = (bearer === null ? null : bearer[1]) || query;
  if (ticket === null || ticket === "") return false;
  const hash = createHash("sha256").update(ticket).digest("hex");
  try {
    const table = JSON.parse(fs.readFileSync(VM_VIEWS_FILE, "utf8"));
    return Object.values(table).some((entry) => entry && entry.ticketHash === hash
      && (Number(entry.expiresAt) === 0 || Number(entry.expiresAt) > Date.now()));
  } catch {
    return false;
  }
}

/** The ways in: cookie (pages), gate header/query (scripts), or a viewer ticket. */
function vmGateAllows(req) {
  if (vmGateTicketProof(req)) return true;
  const cookie = vmGateCookie(req);
  if (cookie !== null && safeEqual(cookie, VM_GATE_SECRET)) return true;
  const header = String(req.headers["x-dsh-vm-gate"] || "");
  if (header !== "" && safeEqual(header, VM_GATE_SECRET)) return true;
  const url = String(req.url || "/");
  const query = url.includes("?") ? new URLSearchParams(url.slice(url.indexOf("?") + 1)).get("gate") : null;
  return query !== null && safeEqual(query, VM_GATE_SECRET);
}

function issueVmGate(req, res, force = false) {
  if (!force && vmGateCookie(req) !== null) return;
  const secure = String(req.headers["x-forwarded-proto"] || "").split(",")[0].trim() === "https";
  res.setHeader("set-cookie", [
    `${VM_GATE_COOKIE}=${encodeURIComponent(VM_GATE_SECRET)}; Path=/; HttpOnly; SameSite=Lax; Max-Age=43200${secure ? "; Secure" : ""}`
  ]);
}

function denyVmGate(res, upgrade) {
  const body = [
    "403 — the personal VM needs the harness session first.",
    "",
    "Open the harness page in this browser, then press Show VM again. If you are",
    "a script, send `x-dsh-vm-gate: <VM_GATE_SECRET>` or append `?gate=<secret>`.",
  ].join("\n");
  if (upgrade) {
    res.write("HTTP/1.1 403 Forbidden\r\nConnection: close\r\nContent-Length: 0\r\n\r\n");
    res.destroy();
    return;
  }
  res.writeHead(403, {
    "Content-Type": "text/plain; charset=utf-8",
    "Cache-Control": "no-store",
    "Content-Length": Buffer.byteLength(body),
  });
  res.end(body);
}

function deny(res, upgrade) {
  const body = "401 Unauthorized";
  if (upgrade) {
    res.write(
      "HTTP/1.1 401 Unauthorized\r\n" +
        'WWW-Authenticate: Basic realm="seek-harness"\r\n' +
        "Content-Length: " + body.length + "\r\n" +
        "Connection: close\r\n\r\n" + body
    );
    res.destroy();
  } else {
    res.writeHead(401, {
      "WWW-Authenticate": 'Basic realm="seek-harness"',
      "Content-Type": "text/plain; charset=utf-8",
      "Content-Length": Buffer.byteLength(body),
    });
    res.end(body);
  }
}

// ---------------------------------------------------------------------
// Browser desktop routing (constants at the top of this file).
// ---------------------------------------------------------------------
const DESKTOP_INDEX = `${DESKTOP_PREFIX}/vnc.html?autoconnect=1&resize=scale&view_only=0&reconnect=1`;

/**
 * Map a public request path onto the desktop upstream.
 *   null                 -> not a desktop request (fall through to DSH)
 *   { redirect }         -> send the browser to the canonical panel URL
 *   { path }             -> proxy/tunnel this upstream path
 */
function desktopRoute(rawUrl) {
  if (!DESKTOP_ENABLED) return null;
  const path = String(rawUrl || "/").split("?")[0];
  if (path === DESKTOP_PREFIX) return { redirect: DESKTOP_INDEX };
  if (path === DESKTOP_WS_PATH) return { path: DESKTOP_WS_PATH };
  if (path.startsWith(`${DESKTOP_PREFIX}/`)) {
    const rest = path.slice(DESKTOP_PREFIX.length);
    return { path: rest === DESKTOP_WS_PATH ? DESKTOP_WS_PATH : rest };
  }
  return null;
}

function desktopUnavailable(res, upgrade) {
  const body = [
    `browser desktop is not answering on 127.0.0.1:${DESKTOP_PORT}`,
    "",
    "It is started by the container entrypoint:",
    "  Xvfb -> openbox -> x11vnc -> websockify(noVNC) -> the browser",
    "",
    "Check:  docker logs <container> | grep -i desktop",
    "        docker exec <container> cat /tmp/dsh-desktop-state.json",
    "",
    "If DSH_DESKTOP_ENABLED=0 is set, this path is intentionally unserved.",
  ].join("\n");
  if (upgrade) {
    res.write("HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\n\r\n");
    res.destroy();
    return;
  }
  res.writeHead(502, {
    "Content-Type": "text/plain; charset=utf-8",
    "Cache-Control": "no-store",
    "Content-Length": Buffer.byteLength(body),
  });
  res.end(body);
}

// noVNC is a plain static app: nothing is rewritten, only the authority is
// translated so websockify's own Origin check sees a match (same reason the
// harness path rewrites Origin for DSH's /api fence).
function desktopOriginOverride(originHeader, publicHost) {
  if (typeof originHeader !== "string" || originHeader === "null") return null;
  try {
    if (new URL(originHeader).host !== publicHost) return null;
  } catch {
    return null;
  }
  return `http://${DSH_HOST}:${DESKTOP_PORT}`;
}

function forwardToDesktop(req, res, upstreamPath) {
  const headers = { ...req.headers };
  headers.host = `${DSH_HOST}:${DESKTOP_PORT}`;
  const override = desktopOriginOverride(req.headers.origin, req.headers.host || "");
  if (override) headers.origin = override;
  const upstream = http.request(
    { host: DSH_HOST, port: DESKTOP_PORT, method: req.method, path: upstreamPath, headers },
    (upRes) => {
      res.writeHead(upRes.statusCode, upRes.headers);
      upRes.pipe(res);
    }
  );
  upstream.on("error", () => desktopUnavailable(res, false));
  req.pipe(upstream);
}

function tunnelToDesktop(req, socket, head, upstreamPath) {
  const upstream = net.connect(DESKTOP_PORT, DSH_HOST, () => {
    const lines = [`${req.method} ${upstreamPath} HTTP/1.1`];
    for (let i = 0; i < req.rawHeaders.length; i += 2) {
      const name = req.rawHeaders[i];
      const lower = name.toLowerCase();
      let value = req.rawHeaders[i + 1];
      if (lower === "host") value = `${DSH_HOST}:${DESKTOP_PORT}`;
      else if (lower === "origin") {
        value = desktopOriginOverride(value, req.headers.host || "") || value;
      }
      lines.push(`${name}: ${value}`);
    }
    upstream.write(lines.join("\r\n") + "\r\n\r\n");
    pipeSockets(socket, upstream, head);
  });
  upstream.on("error", () => desktopUnavailable(socket, true));
}

/** Map /vm/port/<name>/<rest>?<query> onto { name, path }. */
function vmPortRoute(rawUrl) {
  const raw = String(rawUrl || "/");
  const path = raw.split("?")[0];
  if (!path.startsWith(`${VM_PORT_PREFIX}/`)) return null;
  const rest = path.slice(VM_PORT_PREFIX.length + 1);
  if (rest === "") return null;
  const slash = rest.indexOf("/");
  const name = slash === -1 ? rest : rest.slice(0, slash);
  const suffix = slash === -1 ? "/" : rest.slice(slash);
  const query = raw.includes("?") ? raw.slice(raw.indexOf("?")) : "";
  return { name, path: `${suffix}${query}` };
}

/**
 * The WHOLE row, because the port table now carries a backend.
 *
 * A `backend: "relay"` row is a container console (the Windows backend's 8006):
 * it is not served by a guest that knows it lives behind a prefix, so its
 * root-absolute URLs have to be rewritten (see prefixRootPaths below). The proxy
 * still dials only `localPort` — `target` is informational and never used to
 * build an upstream address, so a forged row cannot point the proxy at another
 * host.
 */
function vmPortEntry(name) {
  try {
    const table = JSON.parse(fs.readFileSync(VM_PORTS_FILE, "utf8"));
    return table[name] ?? null;
  } catch {
    return null;
  }
}

/**
 * Prefix root-absolute URLs so a console served at / can live under
 * /vm/port/<name>/.
 *
 * WHAT IT TOUCHES: attribute values (href/src/action/poster/data-src/content), CSS
 * `url(...)`, and JavaScript string literals that start with `/` and look like a
 * path. WHAT IT NEVER TOUCHES: protocol-relative `//host`, already-prefixed
 * paths, fragments, and anything with whitespace in it (so a sentence that
 * happens to contain " /usr/bin" in a comment stays a sentence).
 *
 * It is a heuristic, and it is deliberately only applied to `backend: "relay"`
 * rows — a guest port a Linux VM serves is a real app that must not be rewritten
 * under it.
 */
export function prefixRootPaths(text, prefix) {
  const keep = `(?!\\/|${prefix.replace(/[.*+?^${}()|[\]\\]/gu, "\\$&")}/)`;
  return String(text)
    .replace(new RegExp(`(\\b(?:href|src|action|poster|data-src|content)=)(["'])/${keep}`, "gu"), `$1$2${prefix}/`)
    .replace(new RegExp(`(url\\(\\s*)(["']?)/${keep}`, "gu"), `$1$2${prefix}/`)
    .replace(new RegExp(`(["'\`])/${keep}([A-Za-z0-9_@~][^"'\`\\s]*)`, "gu"), `$1${prefix}/$2`);
}

/** Content types whose bodies can carry a URL. JSON and binaries are copied. */
const REWRITABLE_TYPES = /text\/html|text\/css|javascript|ecmascript|image\/svg/u;

/** The loopback port the supervisor recorded for this VM, or null. */
function vmPortTarget(name) {
  try {
    const table = JSON.parse(fs.readFileSync(VM_PORTS_FILE, "utf8"));
    const entry = table[name];
    return entry && Number(entry.localPort) > 0 ? Number(entry.localPort) : null;
  } catch {
    return null;
  }
}

/** Map /vm/view/<name>/<rest> onto { name, rest } (query preserved separately). */
function vmViewRoute(rawUrl) {
  const raw = String(rawUrl || "/");
  const path = raw.split("?")[0];
  if (!path.startsWith(`${VM_VIEW_PREFIX}/`)) return null;
  const rest = path.slice(VM_VIEW_PREFIX.length + 1);
  if (rest === "") return null;
  const slash = rest.indexOf("/");
  const name = slash === -1 ? rest : rest.slice(0, slash);
  const suffix = slash === -1 ? "" : rest.slice(slash + 1);
  const query = raw.includes("?") ? raw.slice(raw.indexOf("?")) : "";
  return { name, suffix, query };
}

function vmViewTarget(name) {
  try {
    const table = JSON.parse(fs.readFileSync(VM_VIEWS_FILE, "utf8"));
    const entry = table[name];
    if (!entry || !(Number(entry.port) > 0)) return null;
    if (Number(entry.expiresAt) > 0 && Number(entry.expiresAt) < Date.now()) return null;
    return entry;
  } catch {
    return null;
  }
}

function vmViewUnavailable(res, upgrade, name) {
  const body = [
    `no desktop viewer is open for VM "${name}"`,
    "",
    "Press Show VM on the Personal VM page first: it mints a viewer link and",
    "records it in " + VM_VIEWS_FILE + ".",
  ].join("\n");
  if (upgrade) {
    res.write("HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\n\r\n");
    res.destroy();
    return;
  }
  res.writeHead(502, {
    "Content-Type": "text/plain; charset=utf-8",
    "Cache-Control": "no-store",
    "Content-Length": Buffer.byteLength(body),
  });
  res.end(body);
}

function forwardToVmView(req, res, entry, upstreamPath, name) {
  const headers = { ...req.headers };
  headers.host = `127.0.0.1:${entry.port}`;
  const upstream = http.request(
    { host: "127.0.0.1", port: entry.port, method: req.method, path: upstreamPath, headers },
    (upRes) => {
      // The viewer ships `frame-ancestors 'none'` because it expects to be
      // opened as a top-level page. It is served from the harness origin here,
      // so allowing only that origin is the correct, narrower rewrite.
      const headers = { ...upRes.headers };
      if (typeof headers["content-security-policy"] === "string") {
        headers["content-security-policy"] = headers["content-security-policy"].replace(/frame-ancestors[^;]*/i, "frame-ancestors 'self'");
      }
      if (headers["x-frame-options"] !== undefined) headers["x-frame-options"] = "SAMEORIGIN";
      res.writeHead(upRes.statusCode, headers);
      upRes.pipe(res);
    }
  );
  upstream.on("error", () => vmViewUnavailable(res, false, name));
  req.pipe(upstream);
}

function tunnelToVmView(req, socket, head, entry, upstreamPath, name) {
  const upstream = net.connect(entry.port, "127.0.0.1", () => {
    const lines = [`${req.method} ${upstreamPath} HTTP/1.1`];
    for (let i = 0; i < req.rawHeaders.length; i += 2) {
      const lower = req.rawHeaders[i].toLowerCase();
      let value = req.rawHeaders[i + 1];
      if (lower === "host") value = `127.0.0.1:${entry.port}`;
      lines.push(`${req.rawHeaders[i]}: ${value}`);
    }
    upstream.write(lines.join("\r\n") + "\r\n\r\n");
    pipeSockets(socket, upstream, head);
  });
  upstream.on("error", () => vmViewUnavailable(socket, true, name));
}

/**
 * The viewer talks gRPC-web to ROOT paths (`/cua.env.v1.SystemService/...`),
 * not to paths under its own prefix. A request whose Referer is the viewer is
 * therefore the viewer's, and goes to the same upstream with its path intact.
 * Nothing else in this proxy is reachable from that Referer, so DSH's own
 * `/api/*` cannot be captured by it.
 */
function vmViewReferer(referer) {
  if (typeof referer !== "string" || referer === "") return null;
  try {
    const url = new URL(referer);
    const match = url.pathname.match(/^\/vm\/view\/([^/]+)\//u);
    return match === null ? null : { name: decodeURIComponent(match[1]) };
  } catch {
    return null;
  }
}

/** The most recently opened viewer, for requests that carry no referer. */
function newestViewEntry() {
  try {
    const table = JSON.parse(fs.readFileSync(VM_VIEWS_FILE, "utf8"));
    const entries = Object.values(table)
      .filter((entry) => entry && Number(entry.port) > 0)
      .sort((a, b) => String(b.openedAt || "").localeCompare(String(a.openedAt || "")));
    return entries[0] ?? null;
  } catch {
    return null;
  }
}

/**
 * Segments the viewer asks for at the top level of its own origin. spacesd
 * serves `/media` (the media socket) and friends next to `/viewer/`, while the
 * browser resolves them against `/vm/view/`, so they arrive as
 * `/vm/view/media?ticket=…` — a path that must NOT be mistaken for a VM name.
 */
const VM_VIEW_SERVICE_SEGMENTS = new Set(["media", "ws", "api", "session"]);

function isViewerService(segment) {
  return segment.includes(".") || VM_VIEW_SERVICE_SEGMENTS.has(segment);
}

/** `/vm/view/<service>/<rest>` -> `/<service>/<rest>` on the viewer upstream. */
function vmServiceUpstream(segment, suffix, query) {
  return suffix === "" ? `/${segment}${query}` : `/${segment}/${suffix}${query}`;
}

function vmViewUpstream(entry, suffix, query) {
  const base = entry.path.endsWith("/") ? entry.path : `${entry.path}/`;
  return suffix === "" ? `${base}${query}` : `${base}${suffix}${query}`;
}

function vmPortUnavailable(res, upgrade, name) {
  const body = [
    `no preview is open for VM "${name}"`,
    "",
    "Open one from the model (cua_vm_port) — it starts a port forward and",
    "records it in " + VM_PORTS_FILE + ".",
    "",
    "Check:  docker exec <container> cat " + VM_PORTS_FILE,
  ].join("\n");
  if (upgrade) {
    res.write("HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\n\r\n");
    res.destroy();
    return;
  }
  res.writeHead(502, {
    "Content-Type": "text/plain; charset=utf-8",
    "Cache-Control": "no-store",
    "Content-Length": Buffer.byteLength(body),
  });
  res.end(body);
}

function forwardToVmPort(req, res, port, upstreamPath, name) {
  const entry = vmPortEntry(name);
  const relay = entry?.backend === "relay";
  const headers = { ...req.headers };
  headers.host = `127.0.0.1:${port}`;
  if (relay && req.method === "GET") {
    // A compressed body cannot be rewritten, and a 304 cannot be either: ask
    // for identity and for a full body, and answer no-store.
    delete headers["accept-encoding"];
    delete headers["if-none-match"];
    delete headers["if-modified-since"];
  }
  const upstream = http.request(
    { host: "127.0.0.1", port, method: req.method, path: upstreamPath, headers },
    (upRes) => {
      const type = String(upRes.headers["content-type"] || "");
      if (!relay || req.method !== "GET" || !REWRITABLE_TYPES.test(type)) {
        res.writeHead(upRes.statusCode, upRes.headers);
        upRes.pipe(res);
        return;
      }
      // Buffered on purpose: the length changes, so it cannot be streamed.
      const chunks = [];
      upRes.on("data", (chunk) => chunks.push(chunk));
      upRes.on("end", () => {
        const body = Buffer.concat(chunks);
        const out = Buffer.from(prefixRootPaths(body.toString("utf8"), `/vm/port/${name}`), "utf8");
        const outHeaders = { ...upRes.headers };
        delete outHeaders["transfer-encoding"];
        outHeaders["content-length"] = String(out.length);
        outHeaders["cache-control"] = "no-store";
        res.writeHead(upRes.statusCode, outHeaders);
        res.end(out);
      });
    }
  );
  upstream.on("error", () => vmPortUnavailable(res, false, name));
  req.pipe(upstream);
}

function tunnelToVmPort(req, socket, head, port, upstreamPath, name) {
  const upstream = net.connect(port, "127.0.0.1", () => {
    const lines = [`${req.method} ${upstreamPath} HTTP/1.1`];
    for (let i = 0; i < req.rawHeaders.length; i += 2) {
      const lower = req.rawHeaders[i].toLowerCase();
      let value = req.rawHeaders[i + 1];
      if (lower === "host") value = `127.0.0.1:${port}`;
      lines.push(`${req.rawHeaders[i]}: ${value}`);
    }
    upstream.write(lines.join("\r\n") + "\r\n\r\n");
    pipeSockets(socket, upstream, head);
  });
  upstream.on("error", () => vmPortUnavailable(socket, true, name));
}

function upstreamUnavailable(res, upgrade, req) {
  // A browser asking for a page while the harness is down gets the recovery
  // screen (boot failure + profile switch + Safe Mode) instead of a bare 502 —
  // this is the one moment where nothing inside the harness can help.
  if (!upgrade && req !== undefined && wantsRecoveryPage(req)) {
    let html;
    try {
      html = recoveryPage(recoverySnapshot(process.env));
    } catch (error) {
      console.log("[recovery] could not render the page:", error && error.message);
    }
    if (html !== undefined) {
      res.writeHead(503, {
        "Content-Type": "text/html; charset=utf-8",
        "Cache-Control": "no-store",
        "Retry-After": "3",
        "Content-Length": Buffer.byteLength(html),
      });
      res.end(html);
      return;
    }
  }
  const body = JSON.stringify({
    error: "dsh is not ready yet — reverse proxy is up, upstream starting",
  });
  if (upgrade) {
    res.write("HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\n\r\n");
    res.destroy();
  } else {
    res.writeHead(502, {
      "Content-Type": "application/json",
      "Retry-After": "2",
      "Content-Length": Buffer.byteLength(body),
    });
    res.end(body);
  }
}

/**
 * Client-boot watchdog, injected into every served HTML document.
 *
 * THE GAP THIS CLOSES: when a profile boots but its BROWSER half cannot compose
 * (a client bundle that fails to parse, a plugin that breaks the module loader),
 * the harness is HEALTHY — `/api/*` answers, the proxy is fine — while the page
 * the user is looking at renders "Failed to load plugins" with no controls at
 * all. The upstream-unavailable path never fires, and the profile switcher cannot
 * render because it is one of the bundles that failed. The user is stuck.
 *
 * So the document itself watches for that: if the harness shell has not taken
 * over the page within a few seconds, or it rendered its plugin-failure screen,
 * we hand off to the recovery surface, which can still switch the profile or boot
 * Safe Mode. The check is deliberately conservative: it only fires when the app
 * clearly did NOT boot, never on a slow-but-working load.
 */
const BOOT_WATCHDOG = `<script>(function(){
  // The recovery page offers "Open the main page anyway": a client-side failure
  // is not always something a profile switch can fix, and being unable to reach
  // the app at all is worse than a degraded one. That flag must survive the
  // navigation, so it is read from the URL and then remembered for this tab.
  try {
    if (/[?&]skipRecovery=1/.test(location.search)) sessionStorage.setItem("dsh-skip-recovery", "1");
    if (sessionStorage.getItem("dsh-skip-recovery") === "1") return;
  } catch (e) {}
  var RECOVERY = "/__recovery/page?from=client";
  var fired = false;
  // The shell renders this card when the composed client bundle aborts. It is the
  // authoritative signal: a FAILED shell must never be mistaken for a working one.
  function failed() {
    var text = (document.body && document.body.innerText) || "";
    return /Failed to load plugins/i.test(text) || /did not activate/i.test(text);
  }
  // A working shell renders the app chrome. Checked only when failure is absent.
  function booted() {
    if (document.querySelector('[class*="footArea"]')) return true;
    if (document.querySelector('[class*="sidebarCol"] button')) return true;
    if (document.querySelectorAll("button").length >= 5) return true;
    // A shell that has rendered anything into the root is not "timed out",
    // even if its chrome is still catching up.
    var root = document.getElementById("root") || document.body;
    return Boolean(root && root.children.length > 0 && document.body.innerText.trim() !== "");
  }
  function handoff(why) {
    if (fired || failed() === false && booted()) return;
    fired = true;
    window.location.replace(RECOVERY + "&reason=" + encodeURIComponent(failed() ? "client-failed" : (why || "client-timeout")));
  }
  // The plugin-failure card can appear as soon as the shell renders it.
  var observer = new MutationObserver(function(){ if (failed()) handoff("client-failed"); });
  try { observer.observe(document.documentElement, { childList: true, subtree: true }); } catch (e) {}
  // Give a healthy shell real time to mount before the timeout path can fire.
  // 25 s: a busy browser (many tabs, a cold profile) legitimately needs more
  // than the old 12 s, and a false "recovery" is worse than a later one.
  setTimeout(function(){ observer.disconnect(); handoff("client-timeout"); }, 25000);
})();</script>`;

function injectPolyfill(html) {
  const headIdx = html.search(/<head(\s[^>]*)?>/i);
  if (headIdx >= 0) {
    const tagEnd = html.indexOf(">", headIdx);
    if (tagEnd >= 0) {
      return html.slice(0, tagEnd + 1) + POLYFILL + BOOT_WATCHDOG + html.slice(tagEnd + 1);
    }
  }
  return POLYFILL + BOOT_WATCHDOG + html;
}

function pipeSockets(client, upstream, head) {
  client.pipe(upstream);
  upstream.pipe(client);
  if (head && head.length) upstream.write(head);
  const kill = () => {
    client.destroy();
    upstream.destroy();
  };
  client.on("error", kill);
  upstream.on("error", kill);
  client.on("close", () => upstream.destroy());
  upstream.on("close", () => client.destroy());
}

// Buffer a text response, run `fn`, and send the (possibly rewritten) body.
/**
 * The MCP manager lists every loader-owned MCP row read-only. `browser-mcp` and
 * `brave-devtools-mcp` are owned by this image's bundles and switched on the
 * Plugins page, so listing them again is a second, inert control for the same
 * thing.
 *
 * This filter lives in the proxy instead of a patch on the plugin's own file
 * because the plugin is a profile dependency: `pnpm add`/`update` rewrites
 * `lib/index.js`, and a boot-time patch is only re-applied on the next
 * container start — measured: the manager's file was rewritten at 14:17 by a
 * plugin install and both rows came back until the container restarted.
 * Filtering the response needs no restart and survives any version of the
 * plugin, as long as a row still carries `readOnlyReason: 'loader'`.
 *
 * DSH_MCP_MANAGER_HIDDEN="" shows everything again.
 */
const MANAGER_API_PREFIX = "/dsh-mcp-manager/api";
const HIDDEN_MCP_ROWS = new Set(
  (process.env.DSH_MCP_MANAGER_HIDDEN ?? "browser-mcp,brave-devtools-mcp")
    .split(",")
    .map((s) => s.trim())
    .filter(Boolean)
);

function isMcpManagerApi(url) {
  return typeof url === "string" && url.startsWith(MANAGER_API_PREFIX);
}

/** Drop the loader-owned rows that the Plugins page owns; anything else passes. */
function filterManagerRows(body) {
  let payload;
  try {
    payload = JSON.parse(body.toString("utf8"));
  } catch {
    return body; // not JSON (or not the list action): pass through untouched
  }
  const rows = payload?.rows ?? payload?.result?.rows;
  if (!Array.isArray(rows)) return body;
  const kept = rows.filter((row) => !(row && HIDDEN_MCP_ROWS.has(row.id) && row.readOnlyReason === "loader"));
  if (kept.length === rows.length) return body;
  if (Array.isArray(payload.rows)) payload.rows = kept;
  else payload.result.rows = kept;
  return Buffer.from(JSON.stringify(payload));
}

function bufferAndRewrite(upRes, res, fn) {
  const parts = [];
  let size = 0;
  upRes.on("data", (c) => { parts.push(c); size += c.length; });
  upRes.on("end", () => {
    if (size > MAX_JS_BUFFER) {
      console.error("[proxy] JS chunk too large to rewrite; aborting");
      if (!res.headersSent) res.writeHead(502, { "content-type": "text/plain" });
      res.end("proxy: JS chunk too large to rewrite");
      return;
    }
    const out = fn(Buffer.concat(parts));
    const headers = { ...upRes.headers };
    headers["content-length"] = String(out.length);
    delete headers["content-encoding"];
    delete headers["transfer-encoding"];
    res.writeHead(upRes.statusCode, headers);
    res.end(out);
  });
  upRes.on("error", () => res.destroy());
}

function looksLikeNavigation(req) {
  const sfm = String(req.headers["sec-fetch-mode"] || "");
  if (sfm) return sfm === "navigate";
  return String(req.headers.accept || "").includes("text/html");
}

// ---------------------------------------------------------------------
// Sign-in callback passthrough.
//
// Since 0.2.3-alpha.2 the account admits the callback through a `webserver/request`
// listener that only accepts a request whose received Host equals the origin the
// attempt registered (the browser-facing one); the older release registered an
// exact anonymous route and compared nothing. Rewriting Host to the loopback
// authority therefore made a localhost sign-in through this proxy unrecognizable.
// For the exact callback GET the browser's Host is forwarded unchanged and the
// response is streamed untouched: the body is a redirect or a tiny failure page,
// so nothing here may inject, rewrite, authenticate differently, or retry it.
// Every other request — including a callback carrying a public Host — keeps the
// normal handling, and Basic Auth is still checked before this function runs.
// ---------------------------------------------------------------------
const CALLBACK_PATH = "/oauth/callback";

/**
 * Whether a request is the exact sign-in callback GET addressed to a loopback
 * authority, i.e. the one route whose Host DSH compares with the attempt origin.
 * @param {import("node:http").IncomingMessage} req
 * @returns {boolean}
 */
function isSignInCallback(req) {
  if (req.method !== "GET") return false;
  if (String(req.url || "/").split("?")[0] !== CALLBACK_PATH) return false;
  let hostname;
  try {
    hostname = new URL(`http://${String(req.headers.host || "")}`).hostname;
  } catch {
    return false;
  }
  return hostname === "localhost" || hostname === "127.0.0.1" || hostname === "[::1]";
}

function forwardToUpstream(req, res, autoAuthTried) {
  const headers = { ...req.headers };
  const callback = isSignInCallback(req);
  // Present the loopback authority to DSH so its browser-trust fence and
  // host checks behave as if the request were local. The sign-in callback is the
  // one exception: DSH compares its Host with the origin the browser will call
  // back on, so the browser-facing authority must survive the proxy.
  headers.host = callback ? req.headers.host || `${DSH_HOST}:${DSH_PORT}` : `${DSH_HOST}:${DSH_PORT}`;
  headers["x-forwarded-host"] = req.headers.host || "";
  headers["x-forwarded-proto"] = "http";
  // Polyfill injection needs plain-text HTML; if DSH compresses the document
  // we cannot regex-inject into gzip/br bytes. Request navigations as identity
  // (non-document assets keep Accept-Encoding and stream through untouched).
  if (looksLikeNavigation(req)) delete headers["accept-encoding"];
  if (UNLOCK_SETTINGS && /\/plugins\/|\.js(?:\?|$)/.test(req.url || "")) {
    delete headers["accept-encoding"]; // JS may need the settings rewrite
  }
  // DSH's /api fence requires browser markers (Origin/Referer) to be same-origin
  // with the authority DSH sees (the rewritten loopback Host). Translate the
  // public authority to the loopback one - but only when the request is
  // same-origin at the public edge (Origin.host === incoming Host).
  // Cross-origin markers (CSRF from another site) pass through untouched so
  // the fence can still reject them.
  const publicHost = req.headers.host || "";
  const originHeader = req.headers.origin;
  if (publicHost && typeof originHeader === "string" && originHeader !== "null") {
    try {
      if (new URL(originHeader).host === publicHost) {
        const internal = `http://${DSH_HOST}:${DSH_PORT}`;
        headers.origin = internal;
        const referer = req.headers.referer;
        if (typeof referer === "string") {
          try {
            const refUrl = new URL(referer);
            if (refUrl.host === publicHost) {
              headers.referer = `${internal}${refUrl.pathname}${refUrl.search}`;
            }
          } catch {}
        }
      }
    } catch {}
  }

  const upstream = http.request(
    { host: DSH_HOST, port: DSH_PORT, method: req.method, path: req.url, headers },
    (upRes) => {
      // The callback response belongs to the account service: a 302, 204, or the
      // failure page must reach the browser byte for byte, with its own CSP, and
      // the zero-auth retry must never append a boot token to it.
      if (callback) {
        res.writeHead(upRes.statusCode, upRes.headers);
        upRes.pipe(res);
        return;
      }
      // Zero-auth LAN mode: `dsh web` answers 401 to navigations without a
      // session. Re-request once with the boot token and relay the 303 +
      // Set-Cookie it returns — the browser gets a session without ever
      // seeing a token. Non-navigations (API/WS clients) keep the plain 401.
      if (
        upRes.statusCode === 401 &&
        !autoAuthTried &&
        getDshToken() &&
        looksLikeNavigation(req)
      ) {
        upRes.resume(); // drain and discard
        const sep = req.url.includes("?") ? "&" : "?";
        const authed = http.request(
          {
            host: DSH_HOST,
            port: DSH_PORT,
            method: req.method,
            path: `${req.url}${sep}token=${encodeURIComponent(getDshToken())}`,
            headers,
          },
          (authRes) => {
            res.writeHead(authRes.statusCode, authRes.headers);
            authRes.pipe(res);
          }
        );
        authed.on("error", (err) => {
          if (err.code === "ECONNREFUSED" || err.code === "ECONNRESET") {
            upstreamUnavailable(res, false, req);
          } else {
            res.writeHead(502, { "Content-Type": "text/plain" });
            res.end("502 Bad Gateway");
          }
        });
        authed.end();
        return;
      }
      if (!upRes.headers["content-encoding"] && isMcpManagerApi(req.url)) {
        bufferAndRewrite(upRes, res, filterManagerRows);
        return;
      }
      const ctype = String(upRes.headers["content-type"] || "");
      const isHtml = ctype.toLowerCase().includes("text/html");
      const isJs = /javascript|ecmascript/.test(ctype.toLowerCase());
      // Safety net: never touch a compressed body - stream it through so the
      // client can decode it (polyfill skipped in that rare case).
      const encoded = Boolean(upRes.headers["content-encoding"]);
      if (encoded || (!isHtml && !isJs) || (isHtml && !INJECT_POLYFILL)) {
        res.writeHead(upRes.statusCode, upRes.headers);
        upRes.pipe(res);
        return;
      }
      if (isJs) {
        if (!UNLOCK_SETTINGS) {
          res.writeHead(upRes.statusCode, upRes.headers);
          upRes.pipe(res);
          return;
        }
        bufferAndRewrite(upRes, res, (body) => {
          const str = body.toString("utf8");
          // FIX (the dangling-receiver bug, seen again 2026-09-28): the pattern
          // MUST capture the FULL dotted receiver chain. A one-segment pattern
          // (`…$host.isLoopback ? …`) matches inside `ctx.remote.$host.isLoopback
          // ? "host" : "memory"` and replaces only that part, leaving a dangling
          // `ctx.remote.` prefix:
          //
          //   const persistence = ctx.remote."host";     // SyntaxError
          //
          // The client bundle then fails to parse, the entry never registers, and
          // every dependent plugin cascades:
          //   "web boot: 51 entries did not activate"
          // and the browser shows "Failed to load plugins" with no controls. It
          // only reproduces on a COLD load, because a warm browser serves the
          // bundle from cache — which is why it looked like an incognito-only bug.
          const re = /((?:[A-Za-z_$][\w$]*\.)+[A-Za-z_$][\w$]*)\.isLoopback\s*\?\s*["']host["']\s*:\s*["']memory["']/g;
          const hits = str.match(re);
          if (!hits) {
            if (str.includes("isLoopback"))
              console.log("[proxy] WARNING: isLoopback present but settings pattern missed - check upstream shape");
            return body;
          }
          // Prove the rewrite is safe before serving it: a buffer that does not
          // parse must never leave the proxy. Fail OPEN (serve the original) —
          // a locked settings page beats a dead client.
          const rewritten = Buffer.from(str.replace(re, '"host"'), "utf8");
          try {
            new Function(rewritten.toString("utf8"));
          } catch (error) {
            console.log("[proxy] WARNING: settings rewrite would break the bundle — serving the original:", error.message);
            return body;
          }
          console.log("[proxy] unlocked remote settings persistence in served JS");
          return rewritten;
        });
        return;
      }
      // Buffer HTML (small SPA shells), inject the polyfill once.
      const len = parseInt(upRes.headers["content-length"] || "0", 10);
      if (len > MAX_HTML_BUFFER) {
        res.writeHead(upRes.statusCode, upRes.headers);
        upRes.pipe(res);
        return;
      }
      const chunks = [];
      let size = 0;
      upRes.on("data", (c) => {
        chunks.push(c);
        size += c.length;
        if (size > MAX_HTML_BUFFER) {
          res.writeHead(upRes.statusCode, upRes.headers);
          for (const ch of chunks) res.write(ch);
          upRes.pipe(res);
          chunks.length = 0;
        }
      });
      upRes.on("end", () => {
        if (!chunks.length) return; // already streamed oversized body
        const html = Buffer.concat(chunks).toString("utf8");
        const patched = injectPolyfill(html);
        const out = Buffer.from(patched, "utf8");
        const headers = { ...upRes.headers };
        delete headers["content-length"];
        delete headers["content-security-policy"]; // inline polyfill needs it
        headers["content-length"] = out.length;
        delete headers["transfer-encoding"];
        res.writeHead(upRes.statusCode, headers);
        res.end(out);
      });
      upRes.on("error", () => {
        if (!res.headersSent) upstreamUnavailable(res, false, req);
        else res.destroy();
      });
    }
  );
  upstream.on("error", (err) => {
    if (err.code === "ECONNREFUSED" || err.code === "ECONNRESET") {
      upstreamUnavailable(res, false, req);
    } else {
      res.writeHead(502, { "Content-Type": "text/plain" });
      res.end("502 Bad Gateway");
    }
  });
  req.pipe(upstream);
}

const server = http.createServer((req, res) => {
  if (!checkAuth(req, false)) return deny(res, false);
  // A page loaded before a restart holds a cookie minted with the previous
  // per-boot secret, and a SPA does not refetch its document — so the page asks
  // for a fresh cookie explicitly instead of failing on the first Show VM.
  if (String(req.url || "").split("?")[0] === "/vm/gate") {
    const secure = String(req.headers["x-forwarded-proto"] || "").split(",")[0].trim() === "https";
    const cookie = `${VM_GATE_COOKIE}=${encodeURIComponent(VM_GATE_SECRET)}; Path=/; HttpOnly; SameSite=Lax; Max-Age=43200${secure ? "; Secure" : ""}`;
    res.writeHead(204, { "set-cookie": cookie, "cache-control": "no-store" });
    res.end();
    return;
  }
  if (isVmSurface(req) && !vmGateAllows(req)) return denyVmGate(res, false);
  // Any page served here means the visitor already passed the app's own guard,
  // so this is where the VM gate cookie is handed out. The sign-in callback is
  // not a page this proxy serves: its response stays exactly as DSH wrote it.
  if (!isSignInCallback(req)) issueVmGate(req, res);
  // The browser desktop is a separate loopback service. It is routed before
  // everything else because it must NOT be touched by the DSH-specific HTML/JS
  // rewriting below (noVNC is a static client and the harness recovery surface
  // and API have nothing to say about it).
  // The viewer's own root-path calls (gRPC-web, favicon, …) — identified by the
  // viewer being the referrer, never by the path, so DSH's /api is untouched.
  const fromViewer = vmViewReferer(req.headers.referer);
  if (fromViewer !== null) {
    const entry = vmViewTarget(fromViewer.name);
    if (entry !== null) return forwardToVmView(req, res, entry, req.url, fromViewer.name);
  }
  // The shared VM desktop: a loopback viewer with its ticket kept in the
  // fragment, so this route only forwards paths.
  const view = vmViewRoute(req.url);
  if (view !== null) {
    let entry = vmViewTarget(view.name);
    let upstreamPath = entry === null ? null : vmViewUpstream(entry, view.suffix, view.query);
    if (entry === null && isViewerService(view.name)) {
      // The viewer resolves spacesd's ROOT services against `/vm/view/`, so
      // they arrive as `/vm/view/cua.env.v1.SystemService/<Method>` or
      // `/vm/view/media?ticket=…`. A service segment is not a VM name: send it
      // to the newest viewer with its own path intact.
      entry = newestViewEntry();
      if (entry !== null) upstreamPath = vmServiceUpstream(view.name, view.suffix, view.query);
    }
    if (entry === null || upstreamPath === null) return vmViewUnavailable(res, false, view.name);
    return forwardToVmView(req, res, entry, upstreamPath, view.name);
  }
  // VM port previews come before the desktop and before the harness: they are a
  // plain loopback upstream with no rewriting.
  const preview = vmPortRoute(req.url);
  if (preview !== null) {
    const port = vmPortTarget(preview.name);
    if (port === null) return vmPortUnavailable(res, false, preview.name);
    return forwardToVmPort(req, res, port, preview.path, preview.name);
  }
  const desktop = desktopRoute(req.url);
  if (desktop !== null) {
    if (desktop.redirect) {
      res.writeHead(302, {
        Location: desktop.redirect,
        "Cache-Control": "no-store",
        "Content-Length": 0,
      });
      res.end();
      return;
    }
    return forwardToDesktop(req, res, desktop.path);
  }
  // The recovery API answers even while DSH is down, so it must be routed before
  // anything else. It needs no writable upstream — only $DSH_HOME.
  handleRecovery(req, res, { log: console.log })
    .then((handled) => { if (!handled) forwardToUpstream(req, res, false); })
    .catch((error) => {
      console.log("[recovery] handler failed:", error && error.message);
      forwardToUpstream(req, res, false);
    });
});

// WebSocket upgrade → raw TCP tunnel (headers pass through untouched,
// incl. the Authorization header already validated above).
server.on("upgrade", (req, socket, head) => {
  if (!checkAuth(req, true)) return deny(socket, true);
  if (isVmSurface(req) && !vmGateAllows(req)) return denyVmGate(socket, true);
  // Same discriminator for the viewer's websocket traffic.
  const viewerUpgradeRef = vmViewReferer(req.headers.referer);
  if (viewerUpgradeRef !== null) {
    const entry = vmViewTarget(viewerUpgradeRef.name);
    if (entry !== null) return tunnelToVmView(req, socket, head, entry, req.url, viewerUpgradeRef.name);
  }
  // The viewer's own websocket (media/input) uses the same route.
  const viewUpgrade = vmViewRoute(req.url);
  if (viewUpgrade !== null) {
    let entry = vmViewTarget(viewUpgrade.name);
    let upstreamPath = entry === null ? null : vmViewUpstream(entry, viewUpgrade.suffix, viewUpgrade.query);
    if (entry === null && isViewerService(viewUpgrade.name)) {
      entry = newestViewEntry();
      if (entry !== null) upstreamPath = vmServiceUpstream(viewUpgrade.name, viewUpgrade.suffix, viewUpgrade.query);
    }
    if (entry === null || upstreamPath === null) return vmViewUnavailable(socket, true, viewUpgrade.name);
    return tunnelToVmView(req, socket, head, entry, upstreamPath, viewUpgrade.name);
  }
  // A preview's own websocket (HMR, dev servers) stays same-origin too.
  const preview = vmPortRoute(req.url);
  if (preview !== null) {
    const port = vmPortTarget(preview.name);
    if (port === null) return vmPortUnavailable(socket, true, preview.name);
    return tunnelToVmPort(req, socket, head, port, preview.path, preview.name);
  }
  // noVNC's websocket goes to the desktop service, not to the harness.
  const desktop = desktopRoute(req.url);
  if (desktop !== null && desktop.path !== undefined) {
    return tunnelToDesktop(req, socket, head, desktop.path);
  }
  // Same-origin Origin translation for WS handshakes: DSH's /api fence also
  // gates upgrades (browsers attach Origin to them). Translate the public
  // authority to the loopback one only when the handshake is same-origin at
  // the public edge; foreign origins pass through so the fence rejects them.
  let originOverride = null;
  {
    const ph = req.headers.host || "";
    const oh = req.headers.origin;
    if (ph && typeof oh === "string" && oh !== "null") {
      try {
        if (new URL(oh).host === ph) originOverride = `http://${DSH_HOST}:${DSH_PORT}`;
      } catch {}
    }
  }
  const upstream = net.connect(DSH_PORT, DSH_HOST, () => {
    const lines = [`${req.method} ${req.url} HTTP/1.1`];
    for (let i = 0; i < req.rawHeaders.length; i += 2) {
      const name = req.rawHeaders[i];
      const lower = name.toLowerCase();
      const value =
        lower === "origin" && originOverride
          ? originOverride
          : lower === "host"
            ? `${DSH_HOST}:${DSH_PORT}`
            : req.rawHeaders[i + 1];
      lines.push(`${name}: ${value}`);
    }
    upstream.write(lines.join("\r\n") + "\r\n\r\n");
    pipeSockets(socket, upstream, head);
  });
  upstream.on("error", (err) => {
    if (err.code === "ECONNREFUSED" || err.code === "ECONNRESET") {
      upstreamUnavailable(socket, true);
    } else {
      socket.destroy();
    }
  });
});

server.listen(PROXY_PORT, PROXY_HOST, () => {
  console.log(
    `[proxy] listening on ${PROXY_HOST}:${PROXY_PORT} -> http://${DSH_HOST}:${DSH_PORT}` +
      (AUTH_ENABLED
        ? " (basic auth ON)"
        : DSH_TOKEN
          ? " (basic auth OFF, zero-auth auto-login)"
          : " (basic auth OFF)")
  );
});
