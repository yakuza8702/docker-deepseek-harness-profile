# seek-harness

A self-built, hardened **DeepSeek Harness (DSH)** container image.

It packages the **official npm release** of [`@deepseek-ai/dsh`](https://github.com/deepseek-ai/deepseek-harness) and combines the best of the two unofficial reference builds — **without** runzhliu's browser stack:

| Input | What is taken |
|---|---|
| **official** [deepseek-ai/deepseek-harness](https://github.com/deepseek-ai/deepseek-harness) | `@deepseek-ai/dsh` npm package, pinned + verified at build time |
| **smanx** [`devtools-latest`](https://hub.docker.com/r/smanx/deepseek-harness) | complete devtools package set **+ the "0.0.0.0 fix"**: built-in Node reverse proxy (`0.0.0.0:3080 → 127.0.0.1:DSH_PORT`) with HTTP+WS forwarding, optional Basic Auth, `crypto.randomUUID` polyfill for non-secure LAN pages |
| **runzhliu** [deepseek-harness-docker](https://github.com/runzhliu/deepseek-harness-docker) | security hardening: non-root UID 1000, `tini` init, fixed pnpm, build-time version verification, `HOME=/workspace` dir-selector fix, `--expose-internals` only on the DSH main process, cap_drop ALL / no-new-privileges / read-only rootfs in compose. **Also taken:** its visible-desktop stack (Xvfb → openbox → x11vnc → websockify/noVNC) and its `dsh-browser-desktop` plugin — vendored, since it is not on npm — but running **Brave** instead of Chromium, with the panel on the **same port** as the UI |
| **this repo** | Docker engine access: mounted `docker.sock` **or** Docker proxy over TCP via `DOCKER_HOST`; docker CLI + compose plugin inside the image; GitHub workflow that auto-follows the official repo and keeps `:latest` current |

## Browser tools + a visible browser desktop — on ONE port

The image carries a real browser: **the browser tools** for the model and a
**noVNC desktop** you can take over by hand. Both are the same browser instance —
same tabs, same cookies, same logins — because both tool servers run in
**attach mode** against it over CDP.

There are **two** model-facing tool surfaces, each with its own switch:
`browser-mcp` (**Browser tools**) *drives* the page, and `brave-devtools-mcp`
(**Browser tools brave**) *diagnoses* it — console, network, CSS, performance,
Lighthouse, heap. Turn either off when you do not want to pay for its tools — see
[Browser tools as a switchable plugin row](docs/integrated-plugins.md#browser-tools-as-a-switchable-plugin)
and [Browser troubleshooting](docs/integrated-plugins.md#browser-troubleshooting-as-a-switchable-plugin).

```
        your browser
             │  https://seek-harness.dfm.homes   ← one host, one port, one login
             ▼
   Pangolin / nginx / bare LAN :3080
             │
   ┌─────────┴──────────────────────────────────────────────┐
   │ container: proxy.mjs on 0.0.0.0:3080                   │
   │   /                 → 127.0.0.1:3079  dsh web          │
   │   /desktop/...      → 127.0.0.1:6080  noVNC  ─────┐    │
   │   /websockify       → 127.0.0.1:6080  (its WS)     │   │
   └────────────────────────────────────────────────────┼───┘
                                                        ▼
   Xvfb :99 → openbox → x11vnc :5900 → websockify :6080
                    ▲
                    └── Brave ── CDP 127.0.0.1:9222 ◄──┬─ `browser-mcp`         (drives)
                                                     └─ `brave-devtools-mcp`  (diagnoses)
```

**No second port is published.** That is not just tidiness: a plain `http://host:6080`
panel would be blocked as mixed content inside an https UI, and it would sit outside
your reverse proxy's auth. Path-routing it through the same port means the panel is
same-origin, shares the cert and the login, and needs nothing new forwarded in
Pangolin/nginx/Cloudflare.

What you get:

* `browser_open` — the model can reveal a page in the visible desktop for you to take over;
* the **DevTools troubleshooting tools** on that same browser — console, network,
  CSS cascade, performance traces, Lighthouse, heap — from the `brave-devtools-mcp`
  row, so "why is this page broken" is answered from evidence, not a screenshot;
* the desktop button in the sidebar footer, and the noVNC panel at `/desktop/vnc.html`;
* a **persistent browser profile** at `$DSH_HOME/brave-profile`, inside the `dsh-home`
  volume: cookies, logins, saved sessions and Chrome-Web-Store extensions
  (Bitwarden-style password managers, uBlock-style blockers) survive
  `restart` / `up` / `recreate`. Only `docker compose down -v` wipes them. Brave's
  Shields block ads natively, so no ad-block extension is required at all;
* Brave is launched with `--no-sandbox` through the `brave-desktop` wrapper — the
  container itself is the sandbox boundary (`cap_drop: ALL` + `no-new-privileges`), so
  the in-process setuid sandbox cannot be used. Never call `brave-browser` directly.

Switches:

| Variable | Default | Meaning |
|---|---|---|
| `DSH_DESKTOP_ENABLED` | `1` | `0` = no desktop stack, no browser rows at boot (packages stay in the image) |
| `DSH_BROWSER_MCP` | `1` | `0` = do not offer the browser tools at all (the switchable row is never seeded) |
| `DSH_BRAVE_DEVTOOLS_MCP` | `1` | `0` = a deployment-level opt-out: the bundle is never selected and the row is disabled by its own patch (the Plugins page still *shows* it, off) |
| `DSH_BROWSER_USE_PROVIDER` | `0` | `1` = use the official Browser Use **provider** rows instead of the MCP row (do not enable both — same tool names twice) |
| `DSH_BROWSER_USE_ENABLED` | `1` | `0` = no model-facing browser tools, panel still available |
| `DSH_BROWSER_USE_EXCLUSIVE` | `0` | provider only: `0` = **every** Session drives the same visible browser (this image's default, see [One browser, every Session](docs/integrated-plugins.md#one-browser-every-session-provider-path--this-fork-patches-upstream)); `1` = upstream's single-owner attachment |
| `DSH_BROWSER_MCP_TIMEOUT` | `60000` | per-tool-call timeout for the browser MCP row, in ms |
| `DSH_BRAVE_MCP_TIMEOUT` | `120000` | per-tool-call timeout for the DevTools row, in ms — longer on purpose, Lighthouse and performance traces legitimately run long |
| `DSH_DESKTOP_PREFIX` | `desktop` | path the proxy serves the desktop on (`/desktop/…`) |
| `DSH_NOVNC_PORT` | `6080` | internal noVNC/websockify port (loopback only) |
| `DSH_CDP_PORT` | `9222` | internal DevTools port the browser tool server attaches to |
| `DSH_DESKTOP_WIDTH` / `DSH_DESKTOP_HEIGHT` | `1440` / `900` | virtual display size |
| `DSH_DESKTOP_START_URL` | `about:blank` | first page the browser opens |

## Contents

This file is the overview and the quick start. The long operational chapters are one
document per theme, so a change lands in one place:

| Document | What is in it |
|---|---|
| **[README.md](README.md)** (this file) | overview, quick start (compose and `docker run`), environment variables, image coordinates, credits |
| [docs/integrated-plugins.md](docs/integrated-plugins.md) | the Plugins page rows: Browser tools, Browser troubleshooting, Office, OpenCode, OCR, the Files entry |
| [docs/profiles-and-data.md](docs/profiles-and-data.md) | profile switching, `~/.dsh` / `$DSH_HOME` / `/workspace`, the in-app profile pill |
| [docs/docker-engine.md](docs/docker-engine.md) | Docker engine access: mounted socket, socket proxy over TCP, dind and sysbox |
| [docs/personal-vm.md](docs/personal-vm.md) | the Personal VM (`cua`): one computer two kinds, the Windows install and its tools, the loopback MCP relay, the clipboard, `/dev/kvm`, GPU, coordinates, the store, provenance |
| [docs/troubleshooting.md](docs/troubleshooting.md) | host-side edits that "do not reflect", the Plugin Market lockfile refusal, GitHub plugin installs |
| [docs/operations.md](docs/operations.md) | auto-update workflow and release channels, security model, read-only-rootfs debugging, smoke test, factory reset |
| [docs/overrides.md](docs/overrides.md) | the `overrides/` directory and its build-time rule |
| [docs/windows-iso-sources.md](docs/windows-iso-sources.md) | ISO provenance and the source chain per Windows code |
| [docs/cua-capability-roadmap.md](docs/cua-capability-roadmap.md) | what the Personal VM can and cannot do yet |
| [docs/compose-hardening.md](docs/compose-hardening.md) | the compose hardening notes |
| [plugins/dsh-cua-vm/README.md](plugins/dsh-cua-vm/README.md) | the Personal VM plugin's own architecture, tools and limits |
| [patches/README.md](patches/README.md) | the source patches applied to the upstream monorepo — the auth fix: what it fixes, its base commit `841f76d3`, how the build applies and verifies it |

Sections that stayed in this file:

- [Browser tools + a visible browser desktop — on ONE port](#browser-tools--a-visible-browser-desktop--on-one-port)
- [Why a reverse proxy? (the 0.0.0.0 fix)](#why-a-reverse-proxy-the-0000-fix)
- [Quick start (compose)](#quick-start-compose)
- [Quick start (plain docker run)](#quick-start-plain-docker-run)
- [Environment variables](#environment-variables)
- [What's inside (smanx devtools-latest set)](#whats-inside-smanx-devtools-latest-set)
- [Image coordinates](#image-coordinates)
- [Credits](#credits)

## Why a reverse proxy? (the 0.0.0.0 fix)

`dsh web` serves `http://127.0.0.1:3080` and the CLI **intentionally refuses `--host 0.0.0.0`** (anti unauthenticated-RCE measure). A container port forward needs a non-loopback listener, so this image keeps DSH on `127.0.0.1:$DSH_PORT` inside the container and exposes a zero-dependency Node reverse proxy on `$PROXY_HOST:$PROXY_PORT` (smanx approach) that provides:

- HTTP **and** WebSocket forwarding (`/api/events.mux`, `/api/events.host`, ...)
- optional **HTTP Basic Auth** (enabled when `PROXY_USERNAME` *and* `PROXY_PASSWORD` are set; applies to HTTP and WS; `/manifest.webmanifest`, `/favicon.svg`, `/favicon.ico` are bypassed)
- **zero-auth LAN auto-login** (default): `dsh web` generates a session token at boot and requires it (`401` + `?token=` URL). The entrypoint captures that token from DSH's stdout and hands it to the proxy, which transparently re-requests with it and relays the `303` + session cookie for browser navigations (`sec-fetch-mode: navigate` / `Accept: text/html`). You just open the bare URL — no token, no prompt, survives every restart. Non-navigation clients (API scripts) still get the plain `401`
- a **`crypto.randomUUID` polyfill** injected into served HTML — pages opened over a LAN IP are a browser *non-secure context* where `randomUUID` is unavailable, which otherwise leaves the realtime WS channel pending forever
- `Host` rewritten to the loopback authority so DSH's `/api` browser-trust fence treats proxied traffic as local (add real authorities via `DSH_TRUSTED_HOSTS` when fronting with your own authenticated proxy)

## Quick start (compose)

```bash
cp .env.example .env            # edit: workspace path, bind, auth, docker access
docker compose pull
DSH_WORKSPACE=/abs/path/to/project docker compose up -d
# open http://127.0.0.1:3080/
```

## Quick start (plain docker run)

```bash
docker pull ghcr.io/yakuza8702/docker-deepseek-harness-profile:latest

docker run -d --name seek-harness \
  -p 3080:3080 \
  -v seek-harness-home:/home/node/.dsh \
  -v "$PWD":/workspace \
  --shm-size=1g \
  --restart unless-stopped \
  ghcr.io/yakuza8702/docker-deepseek-harness-profile:latest
```

`--shm-size=1g` is for the browser (renderer shared memory); the entrypoint copes
without it by falling back to `--disable-dev-shm-usage`, just more slowly.

Other entrypoint forms:

```bash
# flags go straight to dsh (headless one-shot)
docker run --rm -v "$PWD":/workspace ghcr.io/yakuza8702/docker-deepseek-harness-profile:latest \
  --profile headless "summarize this repository"

# arbitrary command (shell into the devtools image)
docker run --rm -it --entrypoint bash ghcr.io/yakuza8702/docker-deepseek-harness-profile:latest
```

## Environment variables

| Variable | Default | Meaning |
|---|---|---|
| `PROXY_PORT` | `3080` | Public proxy port (the only listening surface) |
| `DSH_PORT` | `3079` | DSH loopback port inside the container (must differ) |
| `PROXY_HOST` | `0.0.0.0` | Proxy bind address inside the container |
| `PROXY_USERNAME` / `PROXY_PASSWORD` | unset | Basic Auth (HTTP+WS); enabled only when **both** set |
| `PROXY_INJECT_POLYFILL` | `1` | Inject the `crypto.randomUUID` polyfill into HTML |
| `PROXY_UNLOCK_REMOTE_SETTINGS` | `1` | Rewrite served JS so LAN pages get host settings persistence (DSH otherwise restricts settings editing to loopback pages) |
| `DSH_TRUSTED_HOSTS` | empty | **REQUIRED for LAN access.** Comma-list of `host[:port]` authorities DSH's `/api` trust fence accepts — set to your LAN authority, e.g. `192.168.0.6:3080`. Without it, `/api` calls (models, plugins, settings) return 403 |
| `DOCKER_HOST` | unset | Docker proxy over TCP (e.g. `tcp://socket-proxy:2375`) |
| `DOCKER_GID` | `999` | Host docker group gid for the `compose.docker.yaml` override |
| `DIND_DATA` | `./dind-data` | `compose.dind.yaml`: the isolated engine's whole state. **Real filesystem only** (ext4/xfs/btrfs — overlay2 refuses FUSE/mergerfs). Deleted = the engine is purged |
| `DIND_EXPORT` | `./image-export` | `compose.dind.yaml`: host-visible dir mounted at `/export`; finished images leave the isolated engine here (`docker save … > /export/x.tgz`) and **survive a purge** |
| `DIND_REGISTRY_DATA` | `./dind-registry` | `compose.dind.yaml`: storage of the bundled `registry:2` durable image store; **survives a purge** |
| `DIND_IMAGE_TAG` | `29-dind` | `compose.dind.yaml`: engine image tag for the sidecar (match the host engine's major) |
| `DIND_NETWORK` | `harness-docker` | `compose.dind.yaml`: private network shared by the harness and its engine; the engine API is never published |
| `DSH_WORKSPACE` | `./workspace` | Compose-only: workspace bind source |
| `DSH_BIND` | `127.0.0.1` | Compose-only: host publish address (`0.0.0.0` = LAN) |
| `DEEPSEEK_API_KEY` | unset | Runtime credential (or configure in the Web UI settings) |
| `DSH_TELEMETRY_DISABLED` | `1` | Hard-disabled locally by default (empty = upstream default) |
| `DSH_PERMISSION_MODE` | unset | `read-only` / `workspace-write` / `danger-full-access` — confined modes use the Landlock launcher that ships **inside the image** (kernel ≥ 5.13) and is probe-verified at build time; nothing to mount. `bwrap` is installed too but cannot create user namespaces under this hardening, so Landlock is the backend that runs |
| `DSH_TOOLS_MODE` | unset | `native` / `ptc` / `both` |
| `DSH_NODE_FLAGS` | `--expose-internals` | Node flags for the DSH main process only (agent children don't inherit) |
| `DSH_EGRESS_PROXY` | unset | Optional upstream proxy used **only** for `DSH_EGRESS_ROUTE_HOSTS`; the entrypoint probes it, starts the loopback router and leaves the env unset when it is unusable. `HTTPS_PROXY`/`ALL_PROXY` are accepted as the same knob |
| `DSH_EGRESS_ROUTE_HOSTS` | `chat.deepseek.com,platform.deepseek.com` | Comma list of hosts that travel through `DSH_EGRESS_PROXY`; every other host is tunneled DIRECT |
| `DSH_EGRESS_STRICT` | `0` | `1` = a failed upstream CONNECT is a 502 instead of a DIRECT fallback |
| `DSH_DESKTOP_PROXY` | `router` | Embedded Brave egress: `router` (same selective policy as the harness), `direct` (`--no-proxy-server`) or a `http://host:port` proxy URL |
| `EGRESS_ROUTER_PORT` | `3090` | Loopback port of the egress router (must differ from `DSH_PORT`/`PROXY_PORT`) |

## Sign-in fixes — proxy callback passthrough and source-channel patch

Two pieces fix the sign-in path here. `docker/proxy.mjs` ships in **every** image
and restores the localhost callback through the bundled proxy.
`patches/auth-fix.patch` adds the Host-side work — the remote relay, the durable
identity, the two-strike expiry and abort survival — for the DeepSeek account code
that upstream `0.2.3-alpha.3` (commit `841f76d3`) still gets wrong:

* an account that reads as **signed out after a restart** while the Platform is
  unreachable — the identity is now persisted beside the grant and seeded back at
  boot, and only a *ready* Platform read replaces it;
* a **fresh browser session, or a second device, shown as signed out** even though
  the grant is on disk — `getProfile` now answers that persisted identity before
  any Platform round-trip and refreshes it in the background, so a new cookie jar
  and a restarted container both render the signed-in account while the Platform
  is unreachable (the refresh is coalesced and shares the failure window);
* the Host **exiting on a browser reload**: an aborted `/api` response is a normal
  carrier teardown now — the bridge cancels with a marked `AbortError`, settles
  without writing to the dead socket, and the fail-loud guard ignores that reason,
  so a page reload, navigation or closed tab can never take the Host down;
* **one HTTP 401 deleting the stored grant** (a proxy, a clock skew, a platform
  edge is enough — the "logged out again" / 403 storms): a rejection now only
  records a strike, and the grant is removed when a **second** rejection of the
  same token arrives at least one `requestTimeoutMs` later and outside the boot
  grace;
* a settings card that stays **blank while the account cannot be reached**: the
  account section now mounts in the unknown state with "Can't reach DeepSeek right
  now / Try again", and the retry shares the grant handle so a revoked grant
  starts no read.
* a **localhost sign-in that silently does nothing through the bundled proxy**:
  since 0.2.3-alpha.2 the account admits the callback through a `webserver/request` listener that
  accepts it only when the received `Host` equals the origin the browser
  registered, and `docker/proxy.mjs` rewrote every Host to `127.0.0.1:3079`. The
  proxy now forwards the browser-facing Host for the exact `GET /oauth/callback`
  and streams that response untouched — no HTML/JS injection, no settings
  rewrite, no zero-auth retry — while every other route keeps its old handling
  (Basic Auth included);
* a **sign-in from a LAN address or an HTTPS reverse proxy that failed before any
  browser tab opened**: the Platform only redirects to a loopback origin, and
  upstream validates the origin before `auth_init`. A Web page on any other origin
  now starts the attempt on the container's own validated loopback callback and
  the dialog offers a one-time callback field: authorize in the new tab, copy the
  address that tab fails to open, paste it, and the Host offers it to the same
  official handler that validates state/PKCE, exchanges the code, and commits the
  grant. That success closes the authorization tab, so the page the user started
  from stays the only tab on their own address. Localhost and Desktop stay
  automatic.

**Which channel carries what.** The localhost-through-proxy fix is *not* in the
patch: `docker/proxy.mjs` belongs to this image and ships on **every** channel, so
an `npm` build and a `DSH_AUTH_FIX=0` source build get it too. The remote-sign-in
relay, the durable identity, the two-strike expiry, the rate bound and the
abort-survival work are Host-side and exist **only** in a patched source build.

It also **bounds the account read rate** against a destination that rejects every
request: the field failure a WAF/edge challenge produced (HTTP 202 with an empty
body, `stage=parse-json`) used to be re-read on every client refresh, at ~1
request/second. One unreachable answer is still retried at once; a *run* of them
opens a doubling window (5 s → 60 s) in which profile and wallet reads replay
their last outcome without another round trip, so a broken destination is probed
rather than hammered.

The Host-side patch is a diff against the upstream **TypeScript sources**, so it
can only reach a **source build**: the image applies it between the clone and
`pnpm run build` (`DSH_AUTH_FIX=1`, the default), then proves the compiled Host lib
carries it and fails the build if the patch stops applying.
`--build-arg DSH_AUTH_FIX=0` is the escape hatch: the source tree is built
unpatched, the applier records `status: "off"`, and the post-build check proves the
markers are absent — the entrypoint logs `auth fix: off` for that image.

```bash
docker build --build-arg DSH_SOURCE_REF=dsh-v0.2.3-alpha.3 -t seek-harness:auth-fix .
# or: Actions → docker-build → Run workflow → channel = github-tag
```

### Signing in from a LAN address or a reverse proxy

A browser on another device resolves the Platform's loopback redirect to *its own*
`127.0.0.1`, so that callback can never reach the container. Upstream rejects such
an origin before any Platform request: on the built image, signing in from
`https://<public-host>` and from `http://192.168.0.100:3080` through the Account
menu returned the RPC envelope `{ok:false, code:"gateway/internal",
message:"account: protocol"}`, opened no authorization tab, and wrote no
`deepseek-account` server log. The dialog therefore shows a **callback link**
field while such an attempt waits:

1. Sign in from the Account menu; the authorization tab opens as usual.
2. On DeepSeek, approve the sign-in. The tab then fails to open an address like
   `http://127.0.0.1:3079/oauth/callback?code=…&state=…` — that is expected.
3. Copy that address from the tab's address bar and paste it into the dialog.
4. The Host accepts it once and completes the same official exchange; the dialog
   closes when the account stream reports the stored credential, and the
   authorization tab is closed for you instead of staying parked on the loopback
   address.

The relay is part of the **source patch**. A stock `npm` image, or a source build
with `DSH_AUTH_FIX=0`, still gets the proxy's localhost callback fix but has no
relay: a LAN or reverse-proxy page there shows the generic failure and needs a
patched image (or an API key). The field appears only when the page's own origin
differs from the attempt's callback origin (a LAN page, a reverse proxy, or a
client that joined an attempt someone else started); the two are compared as URL
origins, so a default port and its omission agree. The link is validated strictly — exact callback origin and
path, exactly one `code` and `state`, no extra parameters, bounded length — and is
discarded by the Host after the submission. It never enters DSH logs, persisted
state, returned errors, or test snapshots; it does exist transiently in the
browser's address bar and history of the tab that failed to open it, which no Web
application can prevent.

The **npm channel** installs compiled JavaScript and cannot carry a source patch,
so an image built that way keeps upstream's Host-side behaviour: no remote relay,
no durable identity, no two-strike expiry. It still gets the **proxy callback
fix**, because `docker/proxy.mjs` ships in every image on every channel.
`docker logs` names exactly which combination is running: the line
`sign-in: proxy keeps the browser-facing Host for GET /oauth/callback (all channels)`
appears on every boot, and `auth fix: active — two-strike 401 expiry …` only on a
patched source build. Base commit, scope and the update recipe:
[patches/README.md](patches/README.md).

## Platform egress — selective by design, never one proxy for the internet

> **Optional, and unrelated to sign-in.** The proxy callback-Host fix ships in
> every image, and the remote relay (patched source builds only) is Host-side:
> neither needs a proxy, a VPN, an `extra_hosts` entry, or a `network_mode`
> change. What follows is a separate, optional workaround for a
> *different* problem: a WAF/edge that blocks the container's egress for Platform
> reads and code exchange. On the normal deployment leave `DSH_EGRESS_PROXY`,
> `HTTPS_PROXY`/`HTTP_PROXY`/`ALL_PROXY`, `extra_hosts`, VPN and `network_mode`
> unused — the container reaches the Platform directly.

**Different symptom, different cause.** The failure *before* `auth_init` —
`{ok:false, code:"gateway/internal", message:"account: protocol"}`, no
authorization tab, no `deepseek-account` server log — is the **callback-origin
rejection** described above, not an egress problem: the Host refuses a
non-loopback callback origin before it ever contacts the Platform. The egress
problem in this section appears **later**: the authorization tab opens, then the
code exchange or a profile/wallet read fails (*could not complete the operation*,
HTTP 202/403 from the edge) and cloud models fail to load. It was seen in the
field as the same build working on the host (`npx dsh web`, or the source
checkout) and failing inside the container.

### What is actually measured (from a container of this image)

| request | result |
| --- | --- |
| `GET chat.deepseek.com/auth-api/v0/users/current`, Node/`curl` UA | **403**, CloudFront "Request blocked" page |
| the same request in a **real Brave** navigation | **403** block page (not a UA problem) |
| the same request with a browser `User-Agent` | **202**, empty body |
| `GET platform.deepseek.com/auth-api/v0/users/current` | **403** / **202** (never JSON) |
| `GET platform.deepseek.com/api/v0/users/get_user_summary` | **200 JSON** `{"code":40002,"msg":"Missing Token"}` |
| `GET api.deepseek.com/models` | **401 JSON** (the API edge is fine) |

So the Platform **auth-api/pages** are what rejects a container egress; the
inference API is not. DSH reads the account and exchanges the sign-in code on
`platform.deepseek.com/auth-api/v0/dsh/*`, and the authorize page it opens lives
on `chat.deepseek.com` — both are behind that rejection. `docker logs` shows it
as `[deepseek-account] response rejected { … stage: 'parse-json' }`; the local
state stays fine, so the UI is the only thing that looks broken.

This rejection only affects requests that actually reach the Platform — the
authorize page, `auth_init`/`auth_exchange`, and later profile/wallet reads. It
never produces `account: protocol` before `auth_init`, because that check is
local; a sign-in that fails with that envelope has a callback-origin cause, not an
egress one. Where the two do meet, the difference between host and container is
the **egress path**: a host VPN or proxy is what usually makes the host work, and
Docker traffic does not follow it. That is a workaround for this separate WAF
problem — not part of the login fix.

### The shape of the fix (and why the obvious fix was worse)

The first attempt exported `HTTPS_PROXY`/`HTTP_PROXY`/`ALL_PROXY` to the whole
container. That made **one** proxy address the egress path for **every** socket —
Node fetch, curl, git, apt **and the embedded browser** (Chromium honours the
upper-case spellings too: measured, `HTTPS_PROXY` alone made Brave issue
`CONNECT example.com:443`). When that address was unreachable, the container lost
its entire internet: no model, no package install, no web UI upstream. And it is
unreachable by default — `host.docker.internal` does **not** resolve on a plain
Linux/docker network, and inside dind it is the dind gateway, **not** the machine
running your desktop Docker (measured: `getent hosts host.docker.internal` fails
on both the default and a user-defined bridge).

So the container is never told about the upstream directly. The entrypoint starts
a **loopback router** (`docker/egress-router.mjs`) and points everything at it:

```
harness/browser ─► 127.0.0.1:3090 (router) ─┬─► chat.deepseek.com, platform.deepseek.com ─► upstream proxy
                                            └─► everything else (api.deepseek.com, npm, git, …) ─► DIRECT
```

Four properties fall out of that shape:

1. **General egress never depends on the proxy.** `api.deepseek.com` (the model
   routes), npm, git and the web UI go out directly, exactly as before.
2. **An unusable upstream is detected, not exported.** The entrypoint runs
   `egress-router.mjs --probe` first: TCP-unreachable (or a URL that is not an
   http(s) proxy) logs the cause and leaves the proxy env **unset** — the
   container keeps direct egress and says why.
3. **A routed request falls back to DIRECT** if the upstream refuses the CONNECT,
   so a half-broken proxy degrades one host, never the container. Set
   `DSH_EGRESS_STRICT=1` to forbid that fallback (a 502 instead).
4. **The embedded browser uses the same route.** It is started with
   `--proxy-server=http://127.0.0.1:3090` and the proxy env stripped, so the
   sign-in authorize page takes the upstream route while noVNC and the harness UI
   stay direct (the router relays WebSocket upgrades).

### Configure (optional, WAF workaround only)

Skip this unless Platform requests are actually being blocked. The image boots and
signs in without any of it.

```yaml
# compose.override.yaml — local only, and only for the WAF workaround
services:
  seek-harness:
    environment:
      DSH_EGRESS_PROXY: "http://host.docker.internal:7890"   # or any HTTPS_PROXY
      # DSH_EGRESS_ROUTE_HOSTS: "chat.deepseek.com,platform.deepseek.com"  # default
      # DSH_EGRESS_STRICT: "0"     # 1 = no DIRECT fallback for routed hosts
      # DSH_DESKTOP_PROXY: "router"  # router (default) | direct | http://proxy:port
```

`host.docker.internal` is mapped by `compose.yaml` (`extra_hosts:
host.docker.internal:host-gateway`), which fixes plain Linux/docker. Under
**dind** that name is the dind container's gateway — point `DSH_EGRESS_PROXY` at
an address the container can really reach (the host's LAN IP, or the proxy's own
container/service name).

`network_mode: host` and VPN sidecars are **not** login steps and are **not**
needed for the callback/relay fix. If you deliberately route this optional egress
through a VPN interface instead of a proxy, that is an unrelated choice: give the
container that route (`network_mode: host` or a VPN sidecar) so the Platform sees
the source address it sees for the host. Leave it unset for the normal no-proxy
deployment.

### Verify

```bash
# 1. what the entrypoint decided (every boot):
docker compose logs seek-harness | grep 'egress:'
#   ok:   egress: harness egress -> http://127.0.0.1:3090 (…); chat.deepseek.com,… -> http://…, all other hosts DIRECT
#   bad:  WARN: egress: http://… is NOT usable from this container: … (the env stays unset)

# 2. probe the upstream directly (same code path the entrypoint uses):
docker compose exec seek-harness sh -c \
  'EGRESS_UPSTREAM=http://host.docker.internal:7890 node /opt/seek-harness/egress-router.mjs --probe'
#   exit 0 usable · 3 reachable but CONNECT refused · 2 unreachable

# 3. what the Platform actually answers (401/200 + JSON = accepted;
#    202/403 + HTML/empty = this egress is blocked, no code change will fix it):
docker compose exec seek-harness sh -c \
  "curl -sS -o /dev/null -w '%{http_code} %{content_type}\\n' -H 'x-dsh-auth-token: probe' \
     https://platform.deepseek.com/auth-api/v0/users/current"
```

### Troubleshooting

| log line | cause | fix |
| --- | --- | --- |
| `tcp=ENOTFOUND` | `host.docker.internal` does not resolve (dind, or no `extra_hosts`) | use the host's LAN IP, or the proxy's service name |
| `tcp=ECONNREFUSED` | the proxy listens on the host's loopback only | bind it to the docker gateway / `0.0.0.0`, or forward the port |
| `CONNECT 407` | the proxy wants auth | `http://user:pass@host:port` |
| `CONNECT 403/502` (verdict `upstream-reachable-but-connect-refused`) | the proxy refuses CONNECT to that host | allow CONNECT to `chat.deepseek.com:443` and `platform.deepseek.com:443` |
| `egress: router exited … restarting` | the router crashed | report it with `/tmp/dsh-egress-router.log`; the supervisor restarts it |
| `egress: … keeping DIRECT egress` | the probe rejected the upstream | see the two rows above; the container is still online |

The router itself is small and dependency-free (`docker/egress-router.mjs`); its
contract — routed vs direct, the DIRECT fail-safe, `EGRESS_STRICT`, the
WebSocket relay and the probe exit codes — is pinned by
`tests/egress-router.mjs` and runs in `node tools/ci-gates.mjs`.

## What's inside (smanx devtools-latest set)

`git` `curl` `wget` `nano` `jq` `less` `ripgrep` `rsync` `procps` `ca-certificates` `unzip` `vim` `zip` `htop` `tmux` `tree` `openssl` `python3` `bash-completion` `build-essential` (via base image) · npm globals: **pnpm** (pinned) · **uv** (`uvx` for MCP servers) · **docker CLI + compose plugin** · `tini` · `bubblewrap` (DSH Linux sandbox backend)

No browser is *forced* on you: the desktop is started only for a `web` boot
(`DSH_DESKTOP_ENABLED=0` turns it off entirely) and DSH still runs with `--no-open`
so it never tries to open a host browser. The image does ship the browser stack now —
**Brave**, Xvfb, openbox, x11vnc, websockify and noVNC — because that is what Browser
Use and human takeover run on.

## Image coordinates

- Git: `git@github.com:yakuza8702/docker-deepseek-harness.git`
- Image: `ghcr.io/yakuza8702/docker-deepseek-harness-profile:latest` — the workflow derives the image name from `github.repository`, so no per-run edits are needed. After the first push, trigger it once from **Actions → docker-build → Run workflow** (or wait for the 6h cron), then point your docker manager at `:latest`.

## Credits

- [deepseek-ai/deepseek-harness](https://github.com/deepseek-ai/deepseek-harness) — the official project (MIT)
- [runzhliu/deepseek-harness-docker](https://github.com/runzhliu/deepseek-harness-docker) — hardening patterns
- [smanx/deepseek-harness](https://hub.docker.com/r/smanx/deepseek-harness) — devtools package set + reverse-proxy "0.0.0.0 fix"
