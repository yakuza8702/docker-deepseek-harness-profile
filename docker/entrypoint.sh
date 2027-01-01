#!/usr/bin/env bash
# =====================================================================
# seek-harness entrypoint
#
#   docker run image                     -> DSH web + reverse proxy
#   docker run image web [extra args]    -> extra args forwarded to `dsh web`
#   docker run image --profile headless "task"
#                                        -> flags passed straight to `dsh`
#   docker run image bash                -> arbitrary command exec
#
# Docker engine access (this container's docker CLI):
#   * TCP proxy :  -e DOCKER_HOST=tcp://docker-proxy:2375
#   * socket    :  -v /var/run/docker.sock:/var/run/docker.sock
#                  + compose.docker.yaml override (group_add DOCKER_GID)
# =====================================================================
set -euo pipefail

DSH_PORT="${DSH_PORT:-3079}"
PROXY_PORT="${PROXY_PORT:-3080}"
PROXY_HOST="${PROXY_HOST:-0.0.0.0}"
DSH_NODE_FLAGS="${DSH_NODE_FLAGS---expose-internals}"
DSH_BIN="${DSH_BIN:-/usr/local/bin/dsh}"
PROXY_SCRIPT="${PROXY_SCRIPT:-/opt/seek-harness/proxy.mjs}"

# --- headless Secret Service (keychain for dsh-ssh and friends) ---
# The image ships no D-Bus session and no Secret Service daemon, so
# keychain-stored credentials (dsh-ssh's secret vault) die with a DBus
# autolaunch error. Start a per-container session bus and the gnome-keyring
# Secret Service provider as the runtime user, and export the bus address so
# every child (dsh web, proxy, plugins) reaches the same Secret Service.
if [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ] && command -v dbus-launch >/dev/null 2>&1; then
  eval "$(dbus-launch --sh-syntax)" || true
fi
if [ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ] && command -v gnome-keyring-daemon >/dev/null 2>&1; then
  gnome-keyring-daemon --start --components=secrets >/dev/null 2>&1 || true
  export DBUS_SESSION_BUS_ADDRESS
fi

# Bind the Secret Service "default" alias to the unlocked session collection.
# dsh-ssh's secret-service store resolves its target through ReadAlias("default");
# headless gnome-keyring ships only an in-memory session collection and never
# materializes a file-backed login keyring without a prompt agent, so that alias
# is empty and every write fails with "Secret Service: no result found". Pointing
# "default" at the live session collection makes reads/writes land there.
if [ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ] && command -v gdbus >/dev/null 2>&1; then
  SESS=""
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    SESS=$(gdbus call --session --dest org.freedesktop.secrets \
      --object-path /org/freedesktop/secrets \
      --method org.freedesktop.DBus.Properties.Get \
      org.freedesktop.Secret.Service Collections 2>/dev/null \
      | grep -o '/org/freedesktop/secrets/collection/session' | head -1)
    [ -n "$SESS" ] && break
    sleep 1
  done
  if [ -n "$SESS" ]; then
    gdbus call --session --dest org.freedesktop.secrets \
      --object-path /org/freedesktop/secrets \
      --method org.freedesktop.Secret.Service.SetAlias default "$SESS" >/dev/null 2>&1 || true
  fi
fi

# Persist session-collection credentials across restarts/recreates. The session
# collection is in-memory only, so restore any mirrored backup into it at boot,
# then keep mirroring in the background so mid-boot writes (dsh-ssh's vault) land
# on the persistent /workspace mount and survive the next restart or recreate.
if [ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ] && [ -x /opt/seek-harness/keyring-mirror.sh ]; then
  /opt/seek-harness/keyring-mirror.sh restore >/dev/null 2>&1 || true
  nohup /opt/seek-harness/keyring-mirror.sh watch 5 >/dev/null 2>&1 &
fi

log() { echo "[seek-harness] $*"; }
# ---------------------------------------------------------------------
# Boot diagnostics for the recovery surface (docker/recovery.mjs).
# The state file is the only witness of a boot that never reached the harness,
# so the reverse proxy can show WHY instead of a bare 502.
# ---------------------------------------------------------------------
BOOT_STATE_FILE="${DSH_BOOT_STATE_FILE:-/tmp/dsh-boot.json}"
write_boot_state() {   # write_boot_state <state> <reason> [detail]
  node -e '
    const fs = require("fs");
    const [file, state, reason, detail, profile] = process.argv.slice(1);
    let logTail = "";
    try {
      const full = fs.readFileSync("/tmp/dsh-web.log", "utf8");
      // The whole log is what a user needs to hand to an agent (DSH NEXT shows a
      // full, copyable report). Keep a generous tail rather than a teaser, and
      // REDACT boot tokens the way DSH NEXT does (?token=****) — the tail is
      // shown in a browser and exported in the diagnostic archive.
      const lines = full.split("\n").map((l) => l.replace(/(\?token=)[A-Za-z0-9_-]+/g, "$1****"));
      logTail = lines.slice(-400).join("\n").trim();
    } catch {}
    fs.writeFileSync(file, JSON.stringify({ state, reason: reason || null, detail: detail || null, profile: profile || null, at: new Date().toISOString(), logTail: logTail || null }, null, 2) + "\n");
  ' "$BOOT_STATE_FILE" "$1" "$2" "${3:-}" "${PROFILE:-}"
}
# The ready state is written the moment the HTTP listener answers — long before
# the harness banner (and most of the boot log) lands. Re-record the ready state
# once the banner appears so the Diagnostics tab and the exported archive carry
# the REAL boot log, not a single token line. Deliberate exits skip it.
record_ready_log() {
  (
    for _ in $(seq 1 30); do
      CURRENT="$(node -e 'try{const j=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));process.stdout.write(j.state||"")}catch{}' "$BOOT_STATE_FILE" 2>/dev/null || true)"
      [[ "$CURRENT" == "failed" || "$CURRENT" == "client-failed" ]] && exit 0
      # dsh itself prints little on stdout; the harness output is what it is.
      # Give the boot a settle window, then refresh the tail (degraded boots
      # accumulate their error lines during it).
      sleep 10
      break
    done
    if grep -qE "warning: [0-9]+ entr(y|ies) did not activate|failed to import" /tmp/dsh-web.log 2>/dev/null; then
      DEGRADED="$(grep -E "did not activate|failed to import|skipping profile bundle|Error:" /tmp/dsh-web.log 2>/dev/null | head -12 | paste -sd ' | ' - || true)"
      write_boot_state degraded "the harness started with errors" "${DEGRADED:-see the log tail}"
    else
      write_boot_state ready "" ""
    fi
  ) &
}
# ---------------------------------------------------------------------
# Auth durability fix provenance (patches/auth-fix.patch, base a27af8b).
#
# The fix is a SOURCE patch: it is applied to the cloned monorepo while the image
# builds (/opt/dsh-src) and compiled into the Host lib there. An image built on
# the npm channel ships upstream's compiled JavaScript and cannot carry it, so
# this function reads the status the Dockerfile wrote from what is ACTUALLY in the
# image instead of assuming what the build intended:
#
#   applied=a27af8b   the built Host lib carries the two-strike expiry + durable
#                      identity (one informational line)
#   applied=off        STOCK upstream, requested with DSH_AUTH_FIX=0 — a notice,
#                      not a warning: the operator asked for the unpatched tree
#   applied=no+source  a source-channel image that skipped the patch without the
#                      switch recorded — a WARN, because a sign-in can then be
#                      lost on restart and a single 401 still removes the grant
#   npm                 silent on purpose: the stock image, expected, and the
#                      README says so. Nothing to warn about on every boot.
# ---------------------------------------------------------------------
report_auth_fix() {
  # The reverse proxy ships on EVERY channel: it forwards the browser-facing Host for
  # the exact sign-in callback, so localhost Web sign-in works through this proxy even
  # on an npm build or with DSH_AUTH_FIX=0. The remote-sign-in relay and the durable
  # account work are Host-side and exist only in a patched source build.
  log "sign-in: proxy keeps the browser-facing Host for GET /oauth/callback (all channels)"
  local status=/opt/seek-harness/patches/auth-fix.status
  [[ -f "$status" ]] || return 0
  local applied channel
  applied="$(sed -n 's/^applied=//p' "$status" 2>/dev/null | head -1)"
  channel="$(sed -n 's/^channel=//p' "$status" 2>/dev/null | head -1)"
  if [[ "$applied" == "a27af8b" ]]; then
    log "auth fix: active — two-strike 401 expiry, durable account identity, and the remote sign-in relay are in the built Host lib (base a27af8b)"
  elif [[ "$applied" == "off" ]]; then
    log "auth fix: off — stock upstream dsh-v0.4.0-rc.1, requested with DSH_AUTH_FIX=0 (no relay in this image; localhost sign-in is unaffected)"
  elif [[ "$channel" == "source" ]]; then
    log "WARN: this source-channel image was built WITHOUT patches/auth-fix.patch (DSH_AUTH_FIX=0?):"
    log "      a sign-in can still be lost on restart, ONE HTTP 401 still removes the stored grant,"
    log "      and a LAN/reverse-proxy page has no callback relay (localhost sign-in still works)."
    log "      Rebuild with DSH_AUTH_FIX=1 (default) — see patches/README.md."
  fi
}
# ---------------------------------------------------------------------
# EGRESS — SELECTIVE, never global.
#
# THE STORY (2026-11-27/28, both halves measured from this image)
# ---------------------------------------------------------------
# chat.deepseek.com's edge answers a request from a container egress with a 403
# "Request blocked" page (curl AND a real Brave navigation — measured), and a
# browser User-Agent only turns that into a 202 with an EMPTY body. The Platform
# account read (`GET https://platform.deepseek.com/auth-api/v0/users/current`)
# answers the same way, so `[deepseek-account]` fails at `parse-json` and sign-in
# cannot complete. The SAME build on the host (VPN/proxy egress) works, so the
# difference is the egress path.
#
# The first fix exported HTTPS_PROXY/HTTP_PROXY/ALL_PROXY to the whole container.
# That was worse than the disease: ONE bad proxy address became the egress path
# for EVERY socket (Node's fetch with NODE_USE_ENV_PROXY=1, curl, apt, git, and
# the embedded browser — Chromium honours the upper-case spellings too: measured,
# `HTTPS_PROXY` alone makes Brave issue `CONNECT example.com:443`). If the proxy
# is unreachable — and `host.docker.internal` does NOT resolve inside a plain
# Linux/dind network, measured here — the container loses the ENTIRE internet and
# every cloud model fails to load. "The proxy is down" must never mean "the
# container has no internet".
#
# THE SHAPE OF THE FIX
# --------------------
#   * egress-router.mjs (loopback, started here) is the ONLY proxy the container
#     is told about. It sends the two Platform hosts to the operator's proxy and
#     tunnels everything else DIRECT — api.deepseek.com, npmjs, git, the model
#     routes all keep working when the proxy does not;
#   * the upstream is PROBED first. An unreachable or wrong-address proxy is
#     reported and the proxy env is simply NOT exported: the container stays on
#     direct egress instead of losing the internet;
#   * each routed request falls back to DIRECT if the upstream refuses it, so a
#     dead/half-working proxy degrades one host, never the whole container
#     (`DSH_EGRESS_STRICT=1` turns that fallback into a hard 502);
#   * the embedded Brave is pointed at the same router (see start_desktop), so the
#     sign-in browser leg uses the same route as the server side. `--no-proxy-server`
#     via DSH_DESKTOP_PROXY=direct opts the browser back out.
#
# WHY THE ROUTER IS NOT JUST `HTTPS_PROXY=<upstream>`: there is no per-host
# spelling of the proxy env. Routing the harness through the upstream and the
# browser direct (or vice versa) is only expressible with a local hop.
# ---------------------------------------------------------------------
EGRESS_ROUTER="${EGRESS_ROUTER:-/opt/seek-harness/egress-router.mjs}"
EGRESS_ROUTER_PORT="${EGRESS_ROUTER_PORT:-3090}"
EGRESS_ROUTER_LOG="${EGRESS_ROUTER_LOG:-/tmp/dsh-egress-router.log}"
EGRESS_ROUTE_HOSTS="${DSH_EGRESS_ROUTE_HOSTS:-chat.deepseek.com,platform.deepseek.com}"
EGRESS_ROUTER_URL=""
EGRESS_PID=""

# 0 = something is listening on that loopback port right now.
port_open() {
  node -e 'const net=require("node:net");const s=net.connect(+process.argv[1],"127.0.0.1");s.on("connect",()=>{s.destroy();process.exit(0)});s.on("error",()=>process.exit(1))' "$1" 2>/dev/null
}

# Wait until a loopback port accepts a TCP connection; 1 = never opened.
wait_for_port() {
  local port="$1" tries="${2:-100}"
  local i
  for ((i = 0; i < tries; i++)); do
    port_open "$port" && return 0
    sleep 0.1
  done
  return 1
}

apply_egress_proxy() {
  local upstream="${DSH_EGRESS_PROXY:-${HTTPS_PROXY:-${https_proxy:-${ALL_PROXY:-${all_proxy:-}}}}}"
  [[ -n "$upstream" ]] || return 0

  if [[ "$EGRESS_ROUTER_PORT" == "$DSH_PORT" || "$EGRESS_ROUTER_PORT" == "$PROXY_PORT" ]]; then
    log "WARN: egress: EGRESS_ROUTER_PORT (${EGRESS_ROUTER_PORT}) collides with a service port — keeping DIRECT egress"
    return 0
  fi
  if [[ ! -f "$EGRESS_ROUTER" ]]; then
    log "WARN: egress: ${EGRESS_ROUTER} is missing from this image — keeping DIRECT egress (no proxy env exported)"
    return 0
  fi

  # PROBE FIRST. This is the difference between "the proxy is broken" and "the
  # container is offline": an address the container cannot reach must not become
  # the egress path for everything.
  # `|| rc=$?` is load-bearing: this script runs under `set -e`, and a bare
  # assignment from a failing command substitution would KILL THE ENTRYPOINT —
  # i.e. the very case this probe exists to survive (an unusable proxy) would
  # abort the boot instead of falling back to direct egress.
  local probe rc=0
  probe="$(EGRESS_UPSTREAM="$upstream" EGRESS_ROUTE_HOSTS="$EGRESS_ROUTE_HOSTS" \
           EGRESS_TIMEOUT_MS="${EGRESS_TIMEOUT_MS:-6000}" \
           timeout 25 node "$EGRESS_ROUTER" --probe 2>&1)" || rc=$?
  case "$rc" in
    0)
      log "egress: upstream ${upstream} reachable — routing ${EGRESS_ROUTE_HOSTS} through it, everything else DIRECT"
      ;;
    3)
      log "WARN: egress: ${upstream} is reachable but REFUSES the Platform CONNECT:"
      printf '%s\n' "$probe" | sed 's/^/      /' >&2
      log "WARN: egress: routed hosts will fall back to DIRECT (set DSH_EGRESS_STRICT=1 to forbid that)"
      ;;
    *)
      log "WARN: egress: ${upstream} is NOT usable from this container:"
      printf '%s\n' "$probe" | sed 's/^/      /' >&2
      log "WARN: egress: NOT exporting the proxy env — the container keeps DIRECT egress,"
      log "      so cloud models, package installs and git keep working (this is the"
      log "      regression that made EVERY model unreachable when the proxy was exported)."
      log "      Fix the address and restart. Common causes:"
      log "        * host.docker.internal does not resolve on a plain Linux/dind network —"
      log "          add 'extra_hosts: [\"host.docker.internal:host-gateway\"]' (compose.yaml)"
      log "          or use an address the container can actually reach (the host's LAN IP);"
      log "        * the proxy is bound to 127.0.0.1 on the host only (it must listen on the"
      log "          docker bridge/gateway interface for the container to reach it);"
      log "        * the proxy needs auth: http://user:pass@host:port."
      return 0
      ;;
  esac

  # A port that is ALREADY taken is not "our router": exporting a proxy env that
  # points at some other listener would be the same class of failure this whole
  # change removes. Stay direct and say so.
  if port_open "$EGRESS_ROUTER_PORT"; then
    log "WARN: egress: 127.0.0.1:${EGRESS_ROUTER_PORT} is already in use (leftover router or another process) —"
    log "      not starting a second one and not exporting the proxy env; keeping DIRECT egress."
    log "      Set EGRESS_ROUTER_PORT to a free port to use the upstream proxy."
    return 0
  fi

  # Supervisor loop: the router is the egress path for the harness AND the
  # browser, so it must come back if it ever dies.
  (
    while :; do
      EGRESS_UPSTREAM="$upstream" \
      EGRESS_ROUTE_HOSTS="$EGRESS_ROUTE_HOSTS" \
      EGRESS_ROUTER_HOST=127.0.0.1 \
      EGRESS_ROUTER_PORT="$EGRESS_ROUTER_PORT" \
      EGRESS_STRICT="${DSH_EGRESS_STRICT:-0}" \
      EGRESS_TIMEOUT_MS="${EGRESS_TIMEOUT_MS:-20000}" \
        node "$EGRESS_ROUTER" >>"$EGRESS_ROUTER_LOG" 2>&1 && router_status=0 || router_status=$?
      # Same reason as the probe: under `set -e` the failing node call would end
      # the supervisor subshell, leaving the container with no router at all.
      log "egress: router exited (status=${router_status}) — restarting in 1s"
      sleep 1
    done
  ) &
  EGRESS_PID=$!

  if ! wait_for_port "$EGRESS_ROUTER_PORT" 120; then
    log "WARN: egress: the router never opened 127.0.0.1:${EGRESS_ROUTER_PORT} — keeping DIRECT egress"
    log "      (last lines of ${EGRESS_ROUTER_LOG}:)"
    tail -n 5 "$EGRESS_ROUTER_LOG" 2>/dev/null | sed 's/^/      /' >&2 || true
    # The supervisor is a subshell wrapping the node process: signal both, or a
    # router that never opened its port stays behind holding nothing useful.
    pkill -TERM -P "$EGRESS_PID" 2>/dev/null || true
    kill "$EGRESS_PID" 2>/dev/null || true
    EGRESS_PID=""
    return 0
  fi

  EGRESS_ROUTER_URL="http://127.0.0.1:${EGRESS_ROUTER_PORT}"
  export HTTPS_PROXY="$EGRESS_ROUTER_URL" HTTP_PROXY="$EGRESS_ROUTER_URL" ALL_PROXY="$EGRESS_ROUTER_URL"
  export https_proxy="$EGRESS_ROUTER_URL" http_proxy="$EGRESS_ROUTER_URL" all_proxy="$EGRESS_ROUTER_URL"
  # Node's fetch ignores the proxy env without this (measured on Node 24.22.3).
  export NODE_USE_ENV_PROXY="${NODE_USE_ENV_PROXY:-1}"
  # Loopback must never be proxied: the reverse proxy, the web server, the MCP
  # relays and the desktop stack all live on 127.0.0.1 inside this container.
  export NO_PROXY="${NO_PROXY:-127.0.0.1,localhost,::1}"
  export no_proxy="$NO_PROXY"
  log "egress: harness egress -> ${EGRESS_ROUTER_URL} (NODE_USE_ENV_PROXY=${NODE_USE_ENV_PROXY}); ${EGRESS_ROUTE_HOSTS} -> ${upstream}, all other hosts DIRECT"
}

# ---------------------------------------------------------------------
# `~/.dsh` must BE the harness home (fresh-start trap).
#
# This image keeps HOME=/workspace on purpose (the Web UI's directory picker
# treats the mounted workspace as home) while the harness home is
# DSH_HOME=/home/node/.dsh. But DSH resolves its user data as
# `--dsh-home` > `$DSH_HOME` > `~/.dsh` (@deepseek-ai/dsh-home-paths), and every
# guide, README and community recipe in the ecosystem says
# `~/.dsh/profiles/<name>/…`. Whenever a shell runs WITHOUT the image env (a
# `su -`, an ssh login, a console/exec with a scrubbed environment, an agent
# tool that starts from a bare env), the two spellings point at DIFFERENT
# directories, and everything that follows the documented path —
# `dsh plugin --profile web add dshmarket`, a hand-edited pnpm-workspace.yaml,
# a config copied out of a guide — lands in a phantom home the launcher never
# reads. That presents exactly as "my host-side edit does not reflect" and
# "the plugin market never appears", no matter how often the container is
# restarted.
#
# The alias makes both spellings one directory. A pre-existing REAL directory
# under $HOME/.dsh is PARKED (never deleted) — it is not the harness home and
# its contents are the user's own installs, so they are kept for inspection.
# ---------------------------------------------------------------------
ensure_home_alias() {
  local link="${HOME:-/workspace}/.dsh"
  [[ -n "${DSH_REAL_HOME:-}" ]] || return 0
  [[ "$link" != "$DSH_REAL_HOME" ]] || return 0
  mkdir -p "$DSH_REAL_HOME"
  local real
  real="$(readlink -f "$DSH_REAL_HOME" 2>/dev/null || printf '%s' "$DSH_REAL_HOME")"
  if [[ -L "$link" ]]; then
    local target
    target="$(readlink -f "$link" 2>/dev/null || true)"
    if [[ "$target" == "$real" ]]; then
      log "home alias: $link -> $DSH_REAL_HOME (already linked)"
      return 0
    fi
    log "home alias: $link pointed at ${target:-<broken link>} — relinking to $DSH_REAL_HOME"
    rm -f "$link"
  elif [[ -e "$link" ]]; then
    local parked="${link}.orphan-$(date -u +%Y%m%dT%H%M%SZ)"
    if mv "$link" "$parked" 2>/dev/null; then
      log "home alias: $link was a REAL directory (a phantom home, not the harness home)"
      log "            parked as $parked — reinstall anything found there once ~/.dsh is linked"
    else
      log "WARN: $link is a real directory and could not be parked — '~/.dsh' stays a phantom home"
      return 1
    fi
  fi
  if ln -s "$DSH_REAL_HOME" "$link" 2>/dev/null; then
    log "home alias: $link -> $DSH_REAL_HOME (one directory, so every '~/.dsh' recipe works)"
  else
    log "WARN: could not create the $link -> $DSH_REAL_HOME alias"
  fi
}


# ---------------------------------------------------------------------
# Fresh start: materialize the profile selection.
#
# A DSH profile is a BOOT-TIME launcher input read from
# $DSH_HOME/active-profile.json, and this entrypoint falls back to the shipped
# `web` profile when that file is missing or names a profile that cannot boot
# the Web app. That fallback used to be INVISIBLE: a fresh volume had no file at
# all, so the in-app panel and the recovery page reported the active profile as
# "unknown" and offered a "Switch" button for `web` — the profile already
# running. Recording the effective selection makes it a fact instead of an
# inference: the first boot of a fresh volume stores `web`, the panel greys that
# row out as the current profile, and the selection is inspectable (and
# editable) on the host, inside the mounted data directory.
# ---------------------------------------------------------------------
seed_profile_selection() {
  # NOTE: `node -e` evaluates a plain script — top-level `return` is a syntax
  # error there, so the branches below are if/else, not early returns.
  node -e '
    const fs = require("fs"), path = require("path");
    const [home, profile] = process.argv.slice(1);
    const file = path.join(home, "active-profile.json");
    let saved = null;
    try { saved = JSON.parse(fs.readFileSync(file, "utf8")); } catch { saved = null; }
    const current = typeof saved?.active === "string" && saved.active !== "" ? saved.active : null;
    if (current === profile) {
      console.log("[seek-harness] profile selection: " + profile + " (stored)");
    } else if (current !== null) {
      // The stored name cannot boot this build (no such profile, or no web
      // bundles). The fallback WAS used, but the user file is left untouched on
      // purpose: the intent survives and is repairable from the recovery page.
      console.log("[seek-harness] WARNING: active-profile.json selects \"" + current + "\" but it cannot boot the Web app — booted \"" + profile + "\"; the file is unchanged");
    } else {
      const temporary = file + ".tmp";
      fs.writeFileSync(temporary, JSON.stringify({ version: 1, active: profile }, null, 2) + "\n");
      fs.renameSync(temporary, file);
      console.log("[seek-harness] profile selection: seeded \"" + profile + "\" (fresh home, no selection file)");
    }
  ' "$DSH_REAL_HOME" "$PROFILE" || log "WARN: could not seed the profile selection"
}

# ---------------------------------------------------------------------
# Browser tools as ONE switchable BUNDLE (see plugins/dsh-browser-mcp).
#
# WHY A BUNDLE AND NOT A ROW: the Plugins page lists BUNDLES. It builds that list
# from `dsh.profile.bundles` ∪ the profile's dependencies ∪ the DSH
# installation's dependencies, and every entry with a `dsh.bundle.patch` gets a
# switch that adds/removes it from `dsh.profile.bundles` (plugin-manager
# `listBundles()` / `selectBundle()`). A row spliced into the profile patch shows
# up nowhere — which is exactly what happened with the first version of this
# feature. Shipping the row INSIDE a bundle puts it on that page, next to the
# shipped plugins, with the same switch as everything else.
#
# Seeding therefore means "select the bundle for the active profile", done once
# per home (marker), and never again — so switching it off is a decision this
# image never overrides. Nothing is written in Safe Mode.
#
# MIGRATION: the previous version spliced the same row straight into the profile
# patch. That block is removed here (exact text match, idempotent) because the
# bundle now provides the row — leaving both would be a duplicate entry id.
# ---------------------------------------------------------------------
BROWSER_MCP_BUNDLE="dsh-browser-mcp"
BROWSER_MCP_PATCH="${DSH_BROWSER_MCP_PATCH:-/opt/seek-harness/browser-mcp.patch.yml}"
seed_browser_mcp_bundle() {
  [[ "${SAFE_MODE:-0}" == "1" ]] && { log "browser MCP: Safe Mode — the real profile is left untouched"; return 0; }

  local dir="$DSH_REAL_HOME/profiles/$PROFILE"
  local manifest="$dir/package.json"
  local patch="$dir/cordis.patch.yml"

  # A fresh home has no profile yet: create the shipped `web` profile with DSH's
  # OWN initialiser (no template knowledge is duplicated here), so the bundle can
  # be selected before the harness composes its first tree.
  if [[ ! -f "$manifest" ]]; then
    if [[ "$PROFILE" != "web" ]]; then
      log "browser MCP: profile \"$PROFILE\" does not exist yet — it will be selected on the next boot"
      return 0
    fi
    local appboot=""
    for root in /opt/dsh /opt/dsh-src; do
      if [[ -f "$root/node_modules/@deepseek-ai/dsh-app-boot/lib/index.js" ]]; then appboot="$root/node_modules/@deepseek-ai/dsh-app-boot/lib/index.js"; break; fi
    done
    if [[ -z "$appboot" ]]; then
      log "WARN: dsh-app-boot not found — cannot initialise the profile early; it will be selected on the next boot"
      return 0
    fi
    if node -e 'import(process.argv[1]).then((m) => { m.initProfile(process.argv[2], ["@deepseek-ai/dsh-base", "@deepseek-ai/dsh-web-app"]); console.log("initialised") })' "$appboot" "$dir" >/dev/null 2>&1; then
      log "browser MCP: initialised the shipped \"web\" profile early (DSH would create it a moment later anyway)"
    else
      log "WARN: could not initialise the profile early — it will be selected on the next boot"
      return 0
    fi
  fi

  # Migration: drop a patch block an earlier image spliced in, so the bundle is
  # the single source of the row. Idempotent — absent text is a no-op — and it
  # runs even when the bundle is switched off, or re-selecting it later would
  # produce two entries with the same id.
  #
  # The result is PARSED before it is written (js-yaml, the same parser the
  # launcher uses; `!!js` tags neutralised, since only the structure is at stake).
  # If the edit would leave a file the launcher cannot read, the original is
  # restored and the boot continues: a broken profile patch costs the whole
  # harness, so a migration must never be able to produce one.
  if [[ -f "$patch" && -f "$BROWSER_MCP_PATCH" ]]; then
    local removed
    removed="$(node -e '
      const fs = require("fs");
      const [file, fragment] = process.argv.slice(1);
      let text = "";
      try { text = fs.readFileSync(file, "utf8"); } catch { process.stdout.write("absent"); process.exit(0); }
      const body = fs.readFileSync(fragment, "utf8").replace(/\s*$/, "") + "\n";
      if (!text.includes(body)) { process.stdout.write("absent"); process.exit(0); }
      let next = text.replace(body, "").replace(/\s*$/, "\n");
      const significant = next.split("\n").filter((line) => line.trim() !== "" && !line.trim().startsWith("#"));
      if (significant.length === 0) next = "# Your patch layer for this dsh profile, applied after every bundle layer.\n[]\n";
      let load = null;
      try { load = require("/opt/dsh/node_modules/js-yaml").load; } catch { /* validation is best-effort */ }
      const parses = (candidate) => {
        if (load === null) return true;
        try { return Array.isArray(load(candidate.replace(/!!js\s+/g, ""))); } catch { return false; }
      };
      if (!parses(next)) {
        // The block was appended after a lone `[]` flow sequence by some earlier
        // state, which no longer parses at all — the harness is already down.
        // Dropping that leftover `[]` is what repairs it; if that does not parse
        // either, the file is left exactly as it was.
        const repaired = next.replace(/^[ \t]*\[\][ \t]*$/mu, "").replace(/\n{3,}/gu, "\n\n");
        if (parses(repaired)) {
          fs.writeFileSync(file + ".tmp", repaired);
          fs.renameSync(file + ".tmp", file);
          process.stdout.write("removed-and-repaired");
          process.exit(0);
        }
        process.stdout.write("would-not-parse");
        process.exit(0);
      }
      fs.writeFileSync(file + ".tmp", next);
      fs.renameSync(file + ".tmp", file);
      process.stdout.write("removed");
    ' "$patch" "$BROWSER_MCP_PATCH" 2>/dev/null || true)"
    case "$removed" in
      removed) log "browser MCP: removed the row an earlier image had spliced into $patch (the bundle provides it now)" ;;
      removed-and-repaired) log "browser MCP: removed the row an earlier image had spliced into $patch, and repaired a leftover empty sequence in the same file" ;;
      would-not-parse) log "WARN: $patch still carries the row an earlier image spliced in, and removing it would leave a file the launcher cannot read — left untouched (remove the block by hand: it duplicates the bundle's row)" ;;
    esac
  fi

  [[ "${DSH_BROWSER_MCP:-1}" == "0" ]] && { log "browser MCP: not selected (DSH_BROWSER_MCP=0) — it stays available in the Plugins page"; return 0; }

  # Where the bundle lives in this image.
  local bundle_link=""
  for root in /opt/dsh /opt/dsh-src; do
    if [[ -d "$root/node_modules/$BROWSER_MCP_BUNDLE" ]]; then bundle_link="link:$root/node_modules/$BROWSER_MCP_BUNDLE"; break; fi
  done

  # THE PROFILE MUST NOT *DEPEND* ON THIS BUNDLE — only SELECT it.
  #
  # An earlier image added a `link:` dependency here so the bundle would show up as
  # a card on the Plugins page (that page lists a bundle only when it is a profile
  # dependency or a shipped optional bundle). That page now keeps the integrated
  # bundles out of its list BY NAME (tools/patch-plugin-manager-page.mjs), so the
  # dependency no longer buys anything — and it costs something: the community
  # Market's own "Installed" tab lists the profile manifest's `dependencies` and
  # filters only `@deepseek-ai/dsh-base|dsh-web-app|dsh-headless`
  # (`INBOX_BUNDLES` in dshmarket/lib/profile.js), so an image-shipped native add-on
  # showed up there as an installable/uninstallable community plugin. In DSH
  # Desktop the native add-ons (Remote Control, Computer Use) never appear there.
  #
  # Removing it is safe: bundle resolution tries the dsh INSTALLATION anchor before
  # the profile (resolveBundleDir in @deepseek-ai/dsh-app-boot), and this image
  # declares the package in the installation's own package.json. Selection — the
  # half that composes the row — lives in `dsh.profile.bundles` and is untouched.
  #
  # Only OUR `link:` into the image is dropped: a user who pinned the package
  # themselves keeps their pin. Runs BEFORE the DSH_BROWSER_MCP=0 return so a home
  # that opted out is cleaned up too, and it runs on every boot, so a home seeded by
  # an earlier image is repaired the first time it starts on this one.
  if [[ -n "$bundle_link" ]]; then
    local dropped
    dropped="$(node -e '
      const fs = require("fs");
      const [manifest, name] = process.argv.slice(1);
      let parsed;
      try { parsed = JSON.parse(fs.readFileSync(manifest, "utf8")); } catch { process.stdout.write("unreadable"); process.exit(0); }
      const dependencies = parsed.dependencies;
      if (dependencies === null || typeof dependencies !== "object" || !Object.hasOwn(dependencies, name)) { process.stdout.write("absent"); process.exit(0); }
      const spec = dependencies[name];
      const ours = typeof spec === "string" && spec.startsWith("link:") && spec.replace(/\/+$/, "").endsWith("/node_modules/" + name);
      if (!ours) { process.stdout.write("foreign"); process.exit(0); }
      delete dependencies[name];
      fs.writeFileSync(manifest + ".tmp", JSON.stringify(parsed, null, 2) + "\n");
      fs.renameSync(manifest + ".tmp", manifest);
      process.stdout.write("dropped");
    ' "$manifest" "$BROWSER_MCP_BUNDLE" 2>/dev/null || true)"
    case "$dropped" in
      dropped) log "browser MCP: dropped the profile dependency an earlier image added — the bundle stays selected, and \"$BROWSER_MCP_BUNDLE\" no longer shows up in the Market's Installed list" ;;
      foreign) log "browser MCP: the profile pins \"$BROWSER_MCP_BUNDLE\" itself ($dropped spec) — left exactly as the user set it" ;;
    esac
  fi

  [[ "${DSH_BROWSER_MCP:-1}" == "0" ]] && { log "browser MCP: not selected (DSH_BROWSER_MCP=0) — it stays available in the Plugins page"; return 0; }

  [[ -n "$bundle_link" ]] || { log "WARN: $BROWSER_MCP_BUNDLE is not in this image's node_modules — the browser tools will not be offered"; return 0; }

  local marker="$DSH_REAL_HOME/.browser-mcp-bundle-seeded"
  local seeded=0
  [[ -f "$marker" ]] && seeded=1

  # Select the bundle — exactly what the Plugins page's switch writes. `dsh.profile
  # .bundles` is the ONLY half that matters: it is what composes the MCP row. On a
  # home an earlier image already seeded the selection is never re-applied, so a
  # bundle the user switched off stays off.
  local how
  how="$(node -e '
    const fs = require("fs");
    const [manifest, name, seeded] = process.argv.slice(1);
    let parsed;
    try { parsed = JSON.parse(fs.readFileSync(manifest, "utf8")); } catch { process.stdout.write("unreadable"); process.exit(0); }
    const profile = parsed?.dsh?.profile;
    if (profile === null || typeof profile !== "object") { process.stdout.write("no-profile-block"); process.exit(0); }
    const bundles = Array.isArray(profile.bundles) ? profile.bundles : [];
    if (seeded === "1") { process.stdout.write("existing-home"); process.exit(0); }
    if (bundles.includes(name)) { process.stdout.write("already-selected"); process.exit(0); }
    parsed.dsh = { ...parsed.dsh, profile: { ...profile, bundles: [...bundles, name] } };
    fs.writeFileSync(manifest + ".tmp", JSON.stringify(parsed, null, 2) + "\n");
    fs.renameSync(manifest + ".tmp", manifest);
    process.stdout.write("selected");
  ' "$manifest" "$BROWSER_MCP_BUNDLE" "$seeded" 2>/dev/null || true)"

  case "$how" in
    selected|already-selected)
      printf '%s\n' "$how" > "$marker" 2>/dev/null || true
      log "browser MCP: \"$BROWSER_MCP_BUNDLE\" is selected for profile \"$PROFILE\" ($how) — switch it off in the Plugins page when you do not want the browser tools"
      ;;
    existing-home)
      ;;
    unreadable|no-profile-block)
      log "WARN: could not select \"$BROWSER_MCP_BUNDLE\" ($how) — enable it by hand in the Plugins page"
      ;;
    *)
      log "WARN: could not select \"$BROWSER_MCP_BUNDLE\" — enable it by hand in the Plugins page"
      ;;
  esac
}

# Browser Use as a switchable BUNDLE (see plugins/dsh-browser-desktop).
#
# The row lives in the bundle's own patch, NOT in browser-use.overlay.yml. An
# overlay is applied after the profile layer, so a row mounted there is re-declared
# on every boot and the Plugins page's switch can never turn it off — measured with
# `--dump-config` for the MCP row, and the same shadowing applies here. This host
# half registers the `browser_open` TOOL and a `tool:browser_open` system-prompt
# SECTION, so "always on" means a context cost in every Session. On the profile
# layer the plugin manager's `setPluginEnabled('browser-desktop', …)` writes an
# id-targeted override into the profile patch and the loader recomposes live.
#
# Seeding therefore means "select the bundle for the active profile", once per home
# (marker), and never again: switching it off in the Plugins page is a decision this
# image does not override. Nothing is written in Safe Mode.
#
# The bundle is SELECTED, never DEPENDED ON, for the same reasons as the MCP bundle
# above — a profile dependency is what puts an integrated feature into the Plugins
# list and the community Market's Installed tab.
BROWSER_DESKTOP_BUNDLE="dsh-browser-desktop"
seed_browser_desktop_bundle() {
  [[ "${SAFE_MODE:-0}" == "1" ]] && { log "browser desktop: Safe Mode — the real profile is left untouched"; return 0; }
  [[ "${DSH_DESKTOP_ENABLED:-1}" == "0" ]] && { log "browser desktop: not selected (DSH_DESKTOP_ENABLED=0)"; return 0; }

  local dir="$DSH_REAL_HOME/profiles/$PROFILE"
  local manifest="$dir/package.json"

  # The profile is created by the MCP seeder above (or by DSH itself); if it is not
  # there yet there is nothing to select into, and the next boot picks it up.
  [[ -f "$manifest" ]] || { log "browser desktop: profile \"$PROFILE\" does not exist yet — it will be selected on the next boot"; return 0; }

  local bundle_dir=""
  for root in /opt/dsh /opt/dsh-src; do
    if [[ -d "$root/node_modules/$BROWSER_DESKTOP_BUNDLE" ]]; then bundle_dir="$root/node_modules/$BROWSER_DESKTOP_BUNDLE"; break; fi
  done
  [[ -n "$bundle_dir" ]] || { log "WARN: $BROWSER_DESKTOP_BUNDLE is not in this image's node_modules — the browser desktop will not be offered"; return 0; }

  # Drop OUR `link:` dependency if an earlier image ever added one, so the package
  # cannot linger as a card. A user's own pin is left alone.
  node -e '
    const fs = require("fs");
    const [manifest, name] = process.argv.slice(1);
    let parsed;
    try { parsed = JSON.parse(fs.readFileSync(manifest, "utf8")); } catch { process.exit(0); }
    const dependencies = parsed.dependencies;
    if (dependencies === null || typeof dependencies !== "object" || !Object.hasOwn(dependencies, name)) process.exit(0);
    const spec = dependencies[name];
    if (!(typeof spec === "string" && spec.startsWith("link:") && spec.replace(/\/+$/, "").endsWith("/node_modules/" + name))) process.exit(0);
    delete dependencies[name];
    fs.writeFileSync(manifest + ".tmp", JSON.stringify(parsed, null, 2) + "\n");
    fs.renameSync(manifest + ".tmp", manifest);
    console.log("dropped");
  ' "$manifest" "$BROWSER_DESKTOP_BUNDLE" 2>/dev/null | grep -q dropped \
    && log "browser desktop: dropped the profile dependency an earlier image added — the bundle stays selected" || true

  local marker="$DSH_REAL_HOME/.browser-desktop-bundle-seeded"
  local seeded=0
  [[ -f "$marker" ]] && seeded=1

  local how
  how="$(node -e '
    const fs = require("fs");
    const [manifest, name, seeded] = process.argv.slice(1);
    let parsed;
    try { parsed = JSON.parse(fs.readFileSync(manifest, "utf8")); } catch { process.stdout.write("unreadable"); process.exit(0); }
    const profile = parsed?.dsh?.profile;
    if (profile === null || typeof profile !== "object") { process.stdout.write("no-profile-block"); process.exit(0); }
    const bundles = Array.isArray(profile.bundles) ? profile.bundles : [];
    if (seeded === "1") { process.stdout.write("existing-home"); process.exit(0); }
    if (bundles.includes(name)) { process.stdout.write("already-selected"); process.exit(0); }
    parsed.dsh = { ...parsed.dsh, profile: { ...profile, bundles: [...bundles, name] } };
    fs.writeFileSync(manifest + ".tmp", JSON.stringify(parsed, null, 2) + "\n");
    fs.renameSync(manifest + ".tmp", manifest);
    process.stdout.write("selected");
  ' "$manifest" "$BROWSER_DESKTOP_BUNDLE" "$seeded" 2>/dev/null || true)"

  case "$how" in
    selected|already-selected)
      printf '%s\n' "$how" > "$marker" 2>/dev/null || true
      log "browser desktop: \"$BROWSER_DESKTOP_BUNDLE\" is selected for profile \"$PROFILE\" ($how) — switch it off in the Plugins page under \"Browser Use\" to release the browser_open tool and its prompt section"
      ;;
    existing-home) ;;
    unreadable|no-profile-block) log "WARN: could not select \"$BROWSER_DESKTOP_BUNDLE\" ($how) — enable it by hand in the Plugins page" ;;
    *) log "WARN: could not select \"$BROWSER_DESKTOP_BUNDLE\" — enable it by hand in the Plugins page" ;;
  esac
}

# Browser troubleshooting as a switchable BUNDLE (see
# plugins/dsh-brave-devtools-mcp).
#
# Same contract as its two siblings above, and for the same reason: its row lives
# in the bundle's own patch (a row mounted by a launcher overlay re-declares itself
# enabled every boot and no switch can win), and this host registers 30 MCP tool
# definitions, i.e. a context cost in every Session while it is on.
#
# Two deliberate differences from the desktop seeder:
#   * it runs on DSH_DESKTOP_ENABLED=0 too. This is a TOOL row, like `browser-mcp`:
#     the row's own `disabled:` expression already covers "no desktop", and keeping
#     the selection means the Plugins page still SHOWS the feature (off) instead of
#     hiding it, so a user who later enables the desktop does not have to hunt for
#     a bundle that was never selected.
#   * there is no legacy migration. This bundle has never been shipped in another
#     form, so there is no earlier row to strip and no earlier `link:` dependency to
#     drop — the undo for a home that has one added by hand is the Plugins page.
BROWSER_DEVTOOLS_BUNDLE="dsh-brave-devtools-mcp"
seed_brave_devtools_bundle() {
  [[ "${SAFE_MODE:-0}" == "1" ]] && { log "browser DevTools: Safe Mode — the real profile is left untouched"; return 0; }
  [[ "${DSH_BRAVE_DEVTOOLS_MCP:-1}" == "0" ]] && { log "browser DevTools: not selected (DSH_BRAVE_DEVTOOLS_MCP=0) — it stays available in the Plugins page"; return 0; }

  local dir="$DSH_REAL_HOME/profiles/$PROFILE"
  local manifest="$dir/package.json"

  # The profile is created by the MCP seeder above (or by DSH itself); if it is not
  # there yet there is nothing to select into, and the next boot picks it up.
  [[ -f "$manifest" ]] || { log "browser DevTools: profile \"$PROFILE\" does not exist yet — it will be selected on the next boot"; return 0; }

  local bundle_dir=""
  for root in /opt/dsh /opt/dsh-src; do
    if [[ -d "$root/node_modules/$BROWSER_DEVTOOLS_BUNDLE" ]]; then bundle_dir="$root/node_modules/$BROWSER_DEVTOOLS_BUNDLE"; break; fi
  done
  [[ -n "$bundle_dir" ]] || { log "WARN: $BROWSER_DEVTOOLS_BUNDLE is not in this image's node_modules — the browser troubleshooting tools will not be offered"; return 0; }

  local marker="$DSH_REAL_HOME/.brave-devtools-bundle-seeded"
  local seeded=0
  [[ -f "$marker" ]] && seeded=1

  # Select the bundle — exactly what the Plugins page's switch writes. On a home an
  # earlier boot already seeded, the selection is never re-applied, so a bundle the
  # user switched off stays off.
  local how
  how="$(node -e '
    const fs = require("fs");
    const [manifest, name, seeded] = process.argv.slice(1);
    let parsed;
    try { parsed = JSON.parse(fs.readFileSync(manifest, "utf8")); } catch { process.stdout.write("unreadable"); process.exit(0); }
    const profile = parsed?.dsh?.profile;
    if (profile === null || typeof profile !== "object") { process.stdout.write("no-profile-block"); process.exit(0); }
    const bundles = Array.isArray(profile.bundles) ? profile.bundles : [];
    if (seeded === "1") { process.stdout.write("existing-home"); process.exit(0); }
    if (bundles.includes(name)) { process.stdout.write("already-selected"); process.exit(0); }
    parsed.dsh = { ...parsed.dsh, profile: { ...profile, bundles: [...bundles, name] } };
    fs.writeFileSync(manifest + ".tmp", JSON.stringify(parsed, null, 2) + "\n");
    fs.renameSync(manifest + ".tmp", manifest);
    process.stdout.write("selected");
  ' "$manifest" "$BROWSER_DEVTOOLS_BUNDLE" "$seeded" 2>/dev/null || true)"

  case "$how" in
    selected|already-selected)
      printf '%s\n' "$how" > "$marker" 2>/dev/null || true
      log "browser DevTools: \"$BROWSER_DEVTOOLS_BUNDLE\" is selected for profile \"$PROFILE\" ($how) — switch it off in the Plugins page under \"Browser tools brave\" to release the 30 DevTools tools"
      ;;
    existing-home) ;;
    unreadable|no-profile-block) log "WARN: could not select \"$BROWSER_DEVTOOLS_BUNDLE\" ($how) — enable it by hand in the Plugins page" ;;
    *) log "WARN: could not select \"$BROWSER_DEVTOOLS_BUNDLE\" — enable it by hand in the Plugins page" ;;
  esac
}

# Office documents as a switchable BUNDLE (see plugins/dsh-office).
#
# Same contract as its three siblings above, and for the same reason: the rows live
# in the bundle's own patch (a row mounted by a launcher overlay re-declares itself
# enabled every boot and no switch can win), and `skill-office` puts the Office skill
# descriptions into every session's catalog, i.e. a context cost while it is on.
#
# The payload is the difference: this feature is useless without
# /opt/dsh-office/primary-runtime, because the skills are instructed to run the
# interpreter `load_workspace_dependencies` returns. The bundle's own rows refuse to
# mount when runtime.json is missing (a boot-safety gate), so a home whose payload
# is gone boots with the feature hidden instead of a skill that fails at first use.
# This seeder only warns, it does not remove the selection — the payload is an image
# layer, and a user who pointed DSH_OFFICE_RUNTIME somewhere else is fine.
OFFICE_BUNDLE="dsh-office"
seed_office_bundle() {
  [[ "${SAFE_MODE:-0}" == "1" ]] && { log "office: Safe Mode — the real profile is left untouched"; return 0; }
  [[ "${DSH_OFFICE:-1}" == "0" ]] && { log "office: not selected (DSH_OFFICE=0) — it stays available in the Plugins page"; return 0; }

  local dir="$DSH_REAL_HOME/profiles/$PROFILE"
  local manifest="$dir/package.json"

  # The profile is created by the MCP seeder above (or by DSH itself); if it is not
  # there yet there is nothing to select into, and the next boot picks it up.
  [[ -f "$manifest" ]] || { log "office: profile \"$PROFILE\" does not exist yet — it will be selected on the next boot"; return 0; }

  local bundle_dir=""
  for root in /opt/dsh /opt/dsh-src; do
    if [[ -d "$root/node_modules/$OFFICE_BUNDLE" ]]; then bundle_dir="$root/node_modules/$OFFICE_BUNDLE"; break; fi
  done
  [[ -n "$bundle_dir" ]] || { log "WARN: $OFFICE_BUNDLE is not in this image's node_modules — Office documents will not be offered"; return 0; }

  local runtime="${DSH_OFFICE_RUNTIME:-/opt/dsh-office/primary-runtime}"
  [[ -f "$runtime/runtime.json" ]] || log "WARN: office: no payload at $runtime — the Office rows will stay unmounted (see tools/build-office-payload.mjs)"

  local marker="$DSH_REAL_HOME/.office-bundle-seeded"
  local seeded=0
  [[ -f "$marker" ]] && seeded=1

  local how
  how="$(node -e '
    const fs = require("fs");
    const [manifest, name, seeded] = process.argv.slice(1);
    let parsed;
    try { parsed = JSON.parse(fs.readFileSync(manifest, "utf8")); } catch { process.stdout.write("unreadable"); process.exit(0); }
    const profile = parsed?.dsh?.profile;
    if (profile === null || typeof profile !== "object") { process.stdout.write("no-profile-block"); process.exit(0); }
    const bundles = Array.isArray(profile.bundles) ? profile.bundles : [];
    if (seeded === "1") { process.stdout.write("existing-home"); process.exit(0); }
    if (bundles.includes(name)) { process.stdout.write("already-selected"); process.exit(0); }
    parsed.dsh = { ...parsed.dsh, profile: { ...profile, bundles: [...bundles, name] } };
    fs.writeFileSync(manifest + ".tmp", JSON.stringify(parsed, null, 2) + "\n");
    fs.renameSync(manifest + ".tmp", manifest);
    process.stdout.write("selected");
  ' "$manifest" "$OFFICE_BUNDLE" "$seeded" 2>/dev/null || true)"

  case "$how" in
    selected|already-selected)
      printf '%s\n' "$how" > "$marker" 2>/dev/null || true
      log "office: \"$OFFICE_BUNDLE\" is selected for profile \"$PROFILE\" ($how) — switch it off in the Plugins page under \"Office documents\" to release the Office skills"
      ;;
    existing-home) ;;
    unreadable|no-profile-block) log "WARN: could not select \"$OFFICE_BUNDLE\" ($how) — enable it by hand in the Plugins page" ;;
    *) log "WARN: could not select \"$OFFICE_BUNDLE\" — enable it by hand in the Plugins page" ;;
  esac
}

# The personal VM as a switchable BUNDLE (see plugins/dsh-cua-vm).
#
# Same contract as the four above: its row lives in the bundle's own patch, so
# the Plugins page switch is what mounts it, and a profile-level `disabled:`
# override wins. Selecting it once on a fresh home only makes the tools exist
# by default; DSH_CUA_VM=0 removes the row entirely.
CUA_VM_BUNDLE="dsh-cua-vm"

seed_cua_vm_bundle() {
  [[ "${SAFE_MODE:-0}" == "1" ]] && { log "cua vm: Safe Mode — the real profile is left untouched"; return 0; }
  [[ "${DSH_CUA_VM:-1}" == "0" ]] && { log "cua vm: not selected (DSH_CUA_VM=0)"; return 0; }

  local dir="$DSH_REAL_HOME/profiles/$PROFILE"
  local manifest="$dir/package.json"
  [[ -f "$manifest" ]] || { log "cua vm: profile \"$PROFILE\" does not exist yet — it will be selected on the next boot"; return 0; }

  local bundle_dir=""
  for root in /opt/dsh /opt/dsh-src; do
    if [[ -d "$root/node_modules/$CUA_VM_BUNDLE" ]]; then bundle_dir="$root/node_modules/$CUA_VM_BUNDLE"; break; fi
  done
  [[ -n "$bundle_dir" ]] || { log "WARN: $CUA_VM_BUNDLE is not in this image's node_modules — the VM tools will not be offered"; return 0; }

  local marker="$DSH_REAL_HOME/.cua-vm-bundle-seeded"
  local seeded=0
  [[ -f "$marker" ]] && seeded=1

  local how
  how="$(node -e '
    const fs = require("fs");
    const [manifest, name, seeded] = process.argv.slice(1);
    let parsed;
    try { parsed = JSON.parse(fs.readFileSync(manifest, "utf8")); } catch { process.stdout.write("unreadable"); process.exit(0); }
    const profile = parsed?.dsh?.profile;
    if (profile === null || typeof profile !== "object") { process.stdout.write("no-profile-block"); process.exit(0); }
    const bundles = Array.isArray(profile.bundles) ? profile.bundles : [];
    if (seeded === "1") { process.stdout.write("existing-home"); process.exit(0); }
    if (bundles.includes(name)) { process.stdout.write("already-selected"); process.exit(0); }
    parsed.dsh = { ...parsed.dsh, profile: { ...profile, bundles: [...bundles, name] } };
    fs.writeFileSync(manifest + ".tmp", JSON.stringify(parsed, null, 2) + "\n");
    fs.renameSync(manifest + ".tmp", manifest);
    process.stdout.write("selected");
  ' "$manifest" "$CUA_VM_BUNDLE" "$seeded" 2>/dev/null || true)"

  case "$how" in
    selected|already-selected)
      printf '%s\n' "$how" > "$marker" 2>/dev/null || true
      log "cua vm: \"$CUA_VM_BUNDLE\" is selected for profile \"$PROFILE\" ($how) — switch it off in the Plugins page to release the VM tools"
      ;;
    existing-home) ;;
    unreadable|no-profile-block) log "WARN: could not select \"$CUA_VM_BUNDLE\" ($how) — enable it by hand in the Plugins page" ;;
    *) log "WARN: could not select \"$CUA_VM_BUNDLE\" — enable it by hand in the Plugins page" ;;
  esac
}

# The Connector as a switchable BUNDLE (see plugins/dsh-connector).
#
# Same contract as the five above: the row lives in the bundle's own patch
# (`id: connector`), the Plugins page's top row (next to Personal VM (CUA)) is
# what mounts it, and a profile-level `disabled:` override wins. DSH_CONNECTOR=0
# removes the row entirely, exactly like DSH_CUA_VM=0 removes the VM tools.
#
# One thing the five do NOT need: a MIGRATION. An earlier iteration of this
# feature was shipped by pinning the plugin into the profile manifest as
# `"@local/connector": "link:/workspace/plugin/connector"`. That predates the
# rename and the built-in recipe, so on a home seeded by it the plugin would show
# up TWICE (once under "Installed plugins" as a profile dependency, once as the
# new built-in bundle) and its old patch row (`name: '@local/connector'`) would
# no longer resolve at all. Only OUR link is dropped — a user who pinned the
# package themselves (any other spec, or a different path) keeps their pin — and
# it runs on every boot so pre-rename homes are repaired the first time they
# start on this image, whether or not the feature stays selected afterwards.
CONNECTOR_BUNDLE="dsh-connector"

drop_connector_profile_link() {
  [[ "${SAFE_MODE:-0}" == "1" ]] && return 0
  local manifest="$DSH_REAL_HOME/profiles/$PROFILE/package.json"
  [[ -f "$manifest" ]] || return 0
  local dropped
  dropped="$(node -e '
    const fs = require("fs");
    const [manifest, name, suffix] = process.argv.slice(1);
    let parsed;
    try { parsed = JSON.parse(fs.readFileSync(manifest, "utf8")); } catch { process.stdout.write("unreadable"); process.exit(0); }
    const dependencies = parsed.dependencies;
    if (dependencies === null || typeof dependencies !== "object" || !Object.hasOwn(dependencies, name)) { process.stdout.write("absent"); process.exit(0); }
    const spec = dependencies[name];
    // Ours is a `link:` whose PATH SUFFIX is /plugin/connector (the source
    // checkout the old image pinned, wherever the checkout was mounted): a
    // link: into node_modules or any other path is the user\u0027s own pin.
    const ours = typeof spec === "string" && spec.startsWith("link:") && spec.replace(/\/+$/, "").endsWith(suffix);
    if (!ours) { process.stdout.write("foreign:" + String(spec)); process.exit(0); }
    delete dependencies[name];
    fs.writeFileSync(manifest + ".tmp", JSON.stringify(parsed, null, 2) + "\n");
    fs.renameSync(manifest + ".tmp", manifest);
    process.stdout.write("dropped");
  ' "$manifest" "@local/connector" "/plugin/connector" 2>/dev/null || true)"
  case "$dropped" in
    dropped) log "connector: dropped the pre-rename \"@local/connector\" profile link — the name is dsh-connector now, installed as a built-in bundle" ;;
    foreign:*) log "connector: the profile pins \"@local/connector\" itself (${dropped#foreign:}) — left exactly as the user set it" ;;
  esac
}

seed_connector_bundle() {
  [[ "${SAFE_MODE:-0}" == "1" ]] && { log "connector: Safe Mode — the real profile is left untouched"; return 0; }

  # Repair any pre-rename profile pin FIRST, i.e. before this boot decides whether
  # the bundle stays selected: a home the old image seeded must not keep a
  # dependency whose patch row name no longer exists, whether or not the feature
  # is on. Same ordering as seed_browser_mcp_bundle's drop block.
  drop_connector_profile_link

  [[ "${DSH_CONNECTOR:-1}" == "0" ]] && { log "connector: not selected (DSH_CONNECTOR=0)"; return 0; }

  local dir="$DSH_REAL_HOME/profiles/$PROFILE"
  local manifest="$dir/package.json"
  [[ -f "$manifest" ]] || { log "connector: profile \"$PROFILE\" does not exist yet — it will be selected on the next boot"; return 0; }

  local bundle_dir=""
  for root in /opt/dsh /opt/dsh-src; do
    if [[ -d "$root/node_modules/$CONNECTOR_BUNDLE" ]]; then bundle_dir="$root/node_modules/$CONNECTOR_BUNDLE"; break; fi
  done
  [[ -n "$bundle_dir" ]] || { log "WARN: $CONNECTOR_BUNDLE is not in this image's node_modules — the connector tools will not be offered"; return 0; }

  local marker="$DSH_REAL_HOME/.connector-bundle-seeded"
  local seeded=0
  [[ -f "$marker" ]] && seeded=1

  local how
  how="$(node -e '
    const fs = require("fs");
    const [manifest, name, seeded] = process.argv.slice(1);
    let parsed;
    try { parsed = JSON.parse(fs.readFileSync(manifest, "utf8")); } catch { process.stdout.write("unreadable"); process.exit(0); }
    const profile = parsed?.dsh?.profile;
    if (profile === null || typeof profile !== "object") { process.stdout.write("no-profile-block"); process.exit(0); }
    const bundles = Array.isArray(profile.bundles) ? profile.bundles : [];
    if (seeded === "1") { process.stdout.write("existing-home"); process.exit(0); }
    if (bundles.includes(name)) { process.stdout.write("already-selected"); process.exit(0); }
    parsed.dsh = { ...parsed.dsh, profile: { ...profile, bundles: [...bundles, name] } };
    fs.writeFileSync(manifest + ".tmp", JSON.stringify(parsed, null, 2) + "\n");
    fs.renameSync(manifest + ".tmp", manifest);
    process.stdout.write("selected");
  ' "$manifest" "$CONNECTOR_BUNDLE" "$seeded" 2>/dev/null || true)"

  case "$how" in
    selected|already-selected)
      printf '%s\n' "$how" > "$marker" 2>/dev/null || true
      log "connector: \"$CONNECTOR_BUNDLE\" is selected for profile \"$PROFILE\" ($how) — switch it off in the Plugins page to release the connector_* tools"
      ;;
    existing-home) ;;
    unreadable|no-profile-block) log "WARN: could not select \"$CONNECTOR_BUNDLE\" ($how) — enable it by hand in the Plugins page" ;;
    *) log "WARN: could not select \"$CONNECTOR_BUNDLE\" — enable it by hand in the Plugins page" ;;
  esac
}

fatal() {
  echo "[seek-harness] FATAL: $*" >&2
  write_boot_state failed "$*" "the harness process exited during startup"
  # KEEP THE PROXY ALIVE. This is the whole point of the recovery surface: if the
  # harness cannot boot, the proxy must stay up to serve the failure page and the
  # switch-profile / Safe-Mode actions. Tearing everything down (the stock
  # behaviour) turns a broken profile into an unrecoverable crash loop.
  if [[ -n "${PROXY_PID:-}" ]] && kill -0 "$PROXY_PID" 2>/dev/null; then
    log "harness failed to start — leaving the reverse proxy up on ${PROXY_HOST}:${PROXY_PORT} so the recovery page can fix the profile"
    write_boot_state failed "$*" "harness down; recovery surface serving on port ${PROXY_PORT}"
    set +e
    wait "$PROXY_PID"
    exit 0
  fi
  exit 1
}


if [[ "$DSH_PORT" == "$PROXY_PORT" ]]; then
  fatal "DSH_PORT (${DSH_PORT}) must differ from PROXY_PORT (${PROXY_PORT})."
fi

# Auth fix provenance — one line on every boot (patches/README.md).
report_auth_fix

# Route the harness's outbound calls through the operator's proxy, if any: Node's
# fetch ignores the env without NODE_USE_ENV_PROXY (see apply_egress_proxy).
apply_egress_proxy

# ---------------------------------------------------------------------
# Docker access diagnostics (non-fatal — purely informational)
# ---------------------------------------------------------------------
if [[ -n "${DOCKER_HOST:-}" ]]; then
  log "docker: engine via TCP proxy — DOCKER_HOST=${DOCKER_HOST}"
elif [[ -S /var/run/docker.sock ]]; then
  if [[ -w /var/run/docker.sock ]]; then
    log "docker: /var/run/docker.sock is mounted and writable"
  else
    log "WARN: /var/run/docker.sock mounted but NOT writable by uid=$(id -u)."
    log "      Fix: compose.docker.yaml override with group_add: [\"${DOCKER_GID:-999}\"]"
    log "      (run 'stat -c %g /var/run/docker.sock' on the HOST to get the gid)."
  fi
else
  log "docker: no DOCKER_HOST and no /var/run/docker.sock — CLI available, no engine access (ok if unintended)"
fi

# ---------------------------------------------------------------------
# Arg dispatch
# ---------------------------------------------------------------------
cmd="${1:-web}"

if [[ "$cmd" != "web" ]]; then
  if [[ "$cmd" == -* ]]; then
    log "forwarding flags to dsh: dsh $*"
    # DSH main process gets the same node flags as the web stack
    declare -a _nf=()
    [[ -n "$DSH_NODE_FLAGS" ]] && read -r -a _nf <<< "$DSH_NODE_FLAGS"
    exec node "${_nf[@]}" "$DSH_BIN" "$@"
  else
    log "exec: $*"
    exec "$@"
  fi
fi
shift || true

# ---------------------------------------------------------------------
# Start the stack: DSH on loopback + proxy on 0.0.0.0 (the 0.0.0.0 fix)
# ---------------------------------------------------------------------
declare -a trusted_args=()
if [[ -n "${DSH_TRUSTED_HOSTS:-}" ]]; then
  IFS=',' read -r -a _hosts <<< "$DSH_TRUSTED_HOSTS"
  for h in "${_hosts[@]}"; do
    h="${h#"${h%%[![:space:]]*}"}"; h="${h%"${h##*[![:space:]]}"}"
    [[ -n "$h" ]] && trusted_args+=(--trusted-host "$h")
  done
fi

declare -a node_flags=()
[[ -n "$DSH_NODE_FLAGS" ]] && read -r -a node_flags <<< "$DSH_NODE_FLAGS"

# DSH output goes to a log file (streamed to container logs by a tail helper)
# so the boot token can be extracted for the proxy's zero-auth auto-login.
DSH_LOG=/tmp/dsh-web.log
: > "$DSH_LOG"
: > /tmp/dsh-token
log "starting DSH web on 127.0.0.1:${DSH_PORT} (DSH_HOME=${DSH_HOME:-unset}, HOME=${HOME})"
# ---------------------------------------------------------------------
# Profile-aware boot (this repo's change against upstream).
# A DSH profile is a LAUNCHER input, so the selection has to be resolved here,
# at boot: $DSH_HOME/active-profile.json { version, active }. Anything missing,
# malformed, or not web-capable falls back to "web": a bad selection must never
# leave the container without a Web UI.
# ---------------------------------------------------------------------
PROFILE="$(node -e 'const fs=require("fs"),path=require("path");try{const home=process.env.DSH_HOME||"/home/node/.dsh";const j=JSON.parse(fs.readFileSync(path.join(home,"active-profile.json"),"utf8"));const n=String(j.active||"");if(!/^[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}$/.test(n))process.exit(0);const m=JSON.parse(fs.readFileSync(path.join(home,"profiles",n,"package.json"),"utf8"));const b=(m&&m.dsh&&m.dsh.profile&&m.dsh.profile.bundles)||[];if(b.includes("@deepseek-ai/dsh-base")&&b.includes("@deepseek-ai/dsh-web-app"))process.stdout.write(n)}catch{}' 2>/dev/null || true)"
PROFILE="${PROFILE:-web}"
log "active profile: ${PROFILE}"
write_boot_state starting "booting profile ${PROFILE}"

# ---------------------------------------------------------------------
# Safe Mode — a TRUE temporary environment (dsh-next parity).
# The recovery surface (or the in-app panel) writes $DSH_HOME/.safe-mode-request
# and restarts. This boot consumes the flag and starts the harness with a
# THROWAWAY tmpfs DSH_HOME: existing profiles, settings, sessions and
# credentials are never read or changed. ONLY the official DeepSeek API key
# credential (.credentials.yaml) is carried over so the harness still works.
# /tmp is tmpfs, so leaving Safe Mode is simply the next restart.
# DSH_REAL_HOME keeps pointing at the real home for tools that need it (the
# in-app panel's Safe Mode button writes the flag there even while running on
# the temporary home).
# ---------------------------------------------------------------------
DSH_REAL_HOME="${DSH_HOME:-/home/node/.dsh}"
export DSH_REAL_HOME

# The Office feature's extra skill root. The core skill filesystem reads
# DSH_BUNDLED_SKILL_DIR when the row has no explicit `bundledSkillDir`, and treats it
# as a trusted bundled root — the same rank as the skills that ship inside packages,
# so `pdf-documents` (this image's own PDF skill, see office-skills/) is discovered
# exactly like the harness's Office skills. An explicit value always wins.
if [[ "${DSH_OFFICE:-1}" != "0" && -d /opt/dsh-office/office-skills ]]; then
  export DSH_BUNDLED_SKILL_DIR="${DSH_BUNDLED_SKILL_DIR:-/opt/dsh-office/office-skills}"
fi
SAFE_MODE_FLAG="$DSH_REAL_HOME/.safe-mode-request"
SAFE_MODE=0
HARNESS_HOME="$DSH_REAL_HOME"
if [[ -f "$SAFE_MODE_FLAG" ]]; then
  rm -f "$SAFE_MODE_FLAG"
  SAFE_MODE=1
  SAFE_HOME="/tmp/dsh-safe-home"
  rm -rf "$SAFE_HOME"
  mkdir -p "$SAFE_HOME"
  [[ -f "$DSH_REAL_HOME/.credentials.yaml" ]] && cp -a "$DSH_REAL_HOME/.credentials.yaml" "$SAFE_HOME/.credentials.yaml"
  HARNESS_HOME="$SAFE_HOME"
  # Safe Mode is a STOCK environment (dsh-next semantics): the real home's
  # selection must not leak into the temporary one — only the shipped `web`
  # profile has a template, so only it can be materialized in a fresh home.
  PROFILE="web"
  log "SAFE MODE: booting a temporary environment (DSH_HOME=$SAFE_HOME) — the real home is untouched; only .credentials.yaml was carried over"
  write_boot_state starting "booting Safe Mode (temporary environment)"
fi

# `~/.dsh` is aliased to the harness home BEFORE anything else can write to the
# wrong one (see ensure_home_alias): every process started later — the harness,
# a shell the user opens, an agent tool that runs `dsh plugin …` — must resolve
# `~/.dsh` and `$DSH_HOME` to the same directory.
ensure_home_alias || true


# Make the boot-time selection explicit on a fresh volume (see
# seed_profile_selection). Safe Mode runs on a throwaway home and must never
# touch the real selection: the user is coming back to it.
if [[ "$SAFE_MODE" == "1" ]]; then
  log "profile selection: Safe Mode — the real home's selection is left untouched"
else
  seed_profile_selection
  # Offer the browser tooling as a switchable bundle (see seed_browser_mcp_bundle):
  # selected for the active profile once, so the Plugins page's switch is what
  # decides whether the browser tools exist at all.
  seed_browser_mcp_bundle
  # …and the browser DIAGNOSTICS as a SECOND, independent one (see
  # seed_brave_devtools_bundle): the console/network/performance/Lighthouse tool
  # surface, with its own switch, so releasing the driving tools never releases the
  # troubleshooting ones by accident. It runs after the MCP seeder for the same
  # reason the desktop seeder does — that one creates the profile on a fresh home.
  seed_brave_devtools_bundle
  # …and the visible desktop + browser_open bridge as a THIRD, independent one
  # (see seed_browser_desktop_bundle): one switch releases the MCP tool
  # definitions, the other releases the browser_open tool and its prompt section.
  # It runs after the MCP seeder because that one creates the profile on a fresh
  # home.
  seed_browser_desktop_bundle
  # …and Office documents as a FOURTH (see seed_office_bundle): the harness's own
  # Office skills — `office` from 0.2.3, split skills plus `office` through 0.2.2 —
  # on the payload this image bakes in, with one card in the Plugins page. Same
  # reason as the others —
  # the skills are catalog context in every request, so the switch that releases
  # them is the point.
  seed_office_bundle
  # …and the personal VM as a FIFTH (see plugins/dsh-cua-vm): build/test inside
  # a Linux VM whose disk lives outside the workspace, with the shell staying
  # confined to workspace-write.
  seed_cua_vm_bundle
  # …and the Connector as a SIXTH (see plugins/dsh-connector): GitHub /
  # Cloudflare / Gitea tokens and repo verbs, with the row id `connector`
  # mounted by the bundle patch and switched by the Extras row next to
  # Personal VM (CUA). Same contract as the five above.
  seed_connector_bundle
fi

# Hide the image's integrated MCP rows from a user-installed MCP manager:
# browser-mcp / brave-devtools-mcp are switched on the Plugins page, and a
# read-only duplicate in the MCP list is a second control that does nothing.
# Best effort, idempotent, and it never blocks the boot.
if [[ -f /opt/seek-harness/patch-mcp-manager.mjs ]]; then
  node /opt/seek-harness/patch-mcp-manager.mjs "$DSH_REAL_HOME" 2>&1 | sed 's/^/entrypoint: /' || true
fi

# ---------------------------------------------------------------------
# Lockfile integrity guard (see docker/lockfile-integrity.mjs).
#
# pnpm verifies a profile's lockfile BEFORE any add/remove, and rejects a
# tarball resolution that carries no `integrity` unless it can recognise the URL
# as git-hosted itself. A GitHub RELEASE ASSET is not one of those shapes — and
# pnpm writes exactly that shape when such a URL is installed (the Plugin Market
# installs curated entries that ship a prebuilt release archive, ~70 of them).
# One such entry therefore stops every install and uninstall in that profile:
# the Market's Install button fails even for plugins that are perfectly fine,
# with a pnpm stack that names none of this. Measured 2026-10-02 on
# seek-harness-browser-test.
#
# The guard pins the integrity of the entries pnpm would refuse — the URL is
# already in the profile's own manifest — backs the lockfile up first, and never
# blocks the boot. DSH_LOCKFILE_REPAIR=0 switches it off; =dry reports only.
# ---------------------------------------------------------------------
# `set -u` is on for this whole script, so every read of the switch goes through
# the :-default form — an unset DSH_LOCKFILE_REPAIR must mean "on", not a fatal
# "unbound variable" in the boot path (it did exactly that on the first ship).
guard_mode="${DSH_LOCKFILE_REPAIR:-1}"
case "$guard_mode" in
  0 | off | false)
    log "lockfile integrity guard: disabled (DSH_LOCKFILE_REPAIR=$guard_mode)"
    ;;
  *)
    guard_args=(--home "$HARNESS_HOME")
    if [[ "$guard_mode" == "dry" ]]; then guard_args+=(--dry-run); fi
    node /opt/seek-harness/lockfile-integrity.mjs "${guard_args[@]}" \
      || log "lockfile integrity guard: see the message above — the boot continues"
    ;;
esac

# ---------------------------------------------------------------------
# In-app profile control (dsh-profile-switcher) as a launcher overlay.
# Applied AFTER the profile layer, so no profile directory is ever edited: the
# pill in the Web UI comes from this file. DSH_PROFILE_OVERLAY=<path> overrides
# it; DSH_PROFILE_OVERLAY= disables it.
# ---------------------------------------------------------------------
declare -a overlay_args=()
OVERLAY="${DSH_PROFILE_OVERLAY-/opt/seek-harness/profile-switcher.overlay.yml}"
if [[ -n "$OVERLAY" && -f "$OVERLAY" ]]; then
  overlay_args+=(--patch "$OVERLAY")
  log "overlay: $OVERLAY"
fi
# Browser Use + desktop bundle rows. Applied unconditionally when the file is
# present: the rows carry their own `disabled` conditions (DSH_DESKTOP_ENABLED /
# DSH_BROWSER_USE_ENABLED), so switching the feature off never needs a rebuild.
BROWSER_OVERLAY="${DSH_BROWSER_USE_OVERLAY-/opt/seek-harness/browser-use.overlay.yml}"
if [[ -n "$BROWSER_OVERLAY" && -f "$BROWSER_OVERLAY" ]]; then
  overlay_args+=(--patch "$BROWSER_OVERLAY")
  log "overlay: $BROWSER_OVERLAY"
fi
# Workspace file manager. Same convention: the row carries its own `disabled`
# condition (DSH_WORKSPACE_BROWSER_ENABLED), so the feature is switched off in
# config rather than by removing the file.
WORKSPACE_OVERLAY="${DSH_WORKSPACE_BROWSER_OVERLAY-/opt/seek-harness/workspace-browser.overlay.yml}"
if [[ -n "$WORKSPACE_OVERLAY" && -f "$WORKSPACE_OVERLAY" ]]; then
  overlay_args+=(--patch "$WORKSPACE_OVERLAY")
  log "overlay: $WORKSPACE_OVERLAY"
fi
# Plugins-page extras: the integrated browser tooling and the plugin-market
# selector, rendered above the official group (the page gets a slot for them from
# tools/patch-plugin-manager-page.mjs at image-build time).
PAGE_EXTRAS_OVERLAY="${DSH_PLUGINS_PAGE_OVERLAY-/opt/seek-harness/plugins-page.overlay.yml}"
if [[ -n "$PAGE_EXTRAS_OVERLAY" && -f "$PAGE_EXTRAS_OVERLAY" ]]; then
  overlay_args+=(--patch "$PAGE_EXTRAS_OVERLAY")
  log "overlay: $PAGE_EXTRAS_OVERLAY"
fi

# ---------------------------------------------------------------------
# Browser Use + the visible desktop (this fork).
#
# The desktop is a second local service, NOT a second published port: Xvfb ->
# openbox -> x11vnc -> websockify/noVNC all bind 127.0.0.1, Brave exposes CDP on
# 127.0.0.1:$DSH_CDP_PORT, and the reverse proxy path-routes
# /${DSH_DESKTOP_PREFIX}/ to the noVNC port. One public port stays the whole
# story, which is what makes an https reverse proxy (Pangolin/nginx) able to
# embed the panel instead of being blocked by mixed content.
#
# DSH_DESKTOP_ENABLED=0 skips the whole stack; the overlay rows are disabled too.
# ---------------------------------------------------------------------
DESKTOP_ENABLED="${DSH_DESKTOP_ENABLED:-1}"
DSH_NOVNC_PORT="${DSH_NOVNC_PORT:-6080}"
DSH_CDP_PORT="${DSH_CDP_PORT:-9222}"
DSH_DESKTOP_WIDTH="${DSH_DESKTOP_WIDTH:-1440}"
DSH_DESKTOP_HEIGHT="${DSH_DESKTOP_HEIGHT:-900}"
DSH_DESKTOP_PREFIX="${DSH_DESKTOP_PREFIX:-desktop}"
DISPLAY="${DISPLAY:-:99}"
export DISPLAY
# Persistent browser profile: cookies, logins and installed extensions live in
# $DSH_HOME (the dsh-home volume), so they survive a restart/recreate — that is
# the point of human takeover. Everything else (caches, XDG state) goes to /tmp
# so the read-only rootfs stays read-only.
DESKTOP_PROFILE="${DSH_DESKTOP_USER_DATA_DIR:-$DSH_REAL_HOME/brave-profile}"
DESKTOP_TMP="${DSH_DESKTOP_TMP:-/tmp/dsh-desktop}"
declare -a desktop_pids=()

# Run a desktop process with a writable XDG/HOME environment. Deliberately NOT
# exported globally: HOME is /workspace and XDG_CONFIG_HOME must keep pointing at
# the real home for the harness and its tools.
desktop_env() {
  env HOME="$DESKTOP_TMP/home" \
      XDG_CONFIG_HOME="$DESKTOP_TMP/config" \
      XDG_CACHE_HOME="$DESKTOP_TMP/cache" \
      XDG_DATA_HOME="$DESKTOP_TMP/data" \
      XDG_RUNTIME_DIR="$DESKTOP_TMP/runtime" \
      "$@"
}

write_desktop_state() {  # write_desktop_state <state> <detail>
  node -e '
    const fs = require("fs");
    fs.writeFileSync(process.argv[1], JSON.stringify({ state: process.argv[2], detail: process.argv[3] || null, at: new Date().toISOString() }, null, 2) + "\n");
  ' /tmp/dsh-desktop-state.json "$1" "${2:-}" 2>/dev/null || true
}

start_desktop() {
  mkdir -p "$DESKTOP_TMP"/{home,config,cache,data,runtime,logs} "$DESKTOP_PROFILE"
  chmod 0700 "$DESKTOP_TMP/runtime" 2>/dev/null || true
  # A container killed mid-write leaves Chromium singleton locks in the
  # persistent profile, and the browser then refuses to start.
  rm -f "$DESKTOP_PROFILE"/Singleton{Cookie,Lock,Socket}

  desktop_env Xvfb "$DISPLAY" -screen 0 "${DSH_DESKTOP_WIDTH}x${DSH_DESKTOP_HEIGHT}x24" \
    -ac -nolisten tcp >"$DESKTOP_TMP/logs/xvfb.log" 2>&1 &
  local xvfb_pid=$!
  desktop_pids+=("$xvfb_pid")

  local attempt=0
  until xdpyinfo -display "$DISPLAY" >/dev/null 2>&1; do
    if ! kill -0 "$xvfb_pid" 2>/dev/null; then
      log "WARNING: Xvfb exited before ${DISPLAY} was ready:"
      sed 's/^/    /' "$DESKTOP_TMP/logs/xvfb.log" >&2 || true
      return 1
    fi
    attempt=$((attempt + 1))
    if [[ "$attempt" -ge 50 ]]; then
      log "WARNING: timed out waiting for the virtual display ${DISPLAY}"
      return 1
    fi
    sleep 0.1
  done

  desktop_env openbox >"$DESKTOP_TMP/logs/openbox.log" 2>&1 &
  desktop_pids+=("$!")

  # x11vnc stays on loopback and without a password: it is reachable only
  # through websockify, which is reachable only through the auth-protected
  # proxy. -repeat keeps the framebuffer flowing so a long-lived VNC socket
  # never looks idle to an intermediate proxy.
  desktop_env x11vnc -display "$DISPLAY" -forever -shared -repeat -noxdamage \
    -rfbport 5900 -localhost -nopw >"$DESKTOP_TMP/logs/x11vnc.log" 2>&1 &
  desktop_pids+=("$!")

  desktop_env websockify --web=/usr/share/novnc \
    "127.0.0.1:${DSH_NOVNC_PORT}" 127.0.0.1:5900 >"$DESKTOP_TMP/logs/novnc.log" 2>&1 &
  desktop_pids+=("$!")

  # /dev/shm defaults to 64 MB. Chromium uses it for renderer shared memory and
  # crashes under load without it; when the host did not size it generously
  # (compose does: shm_size), fall back to /tmp storage automatically instead of
  # making it the user's problem.
  declare -a browser_extra=()
  local shm_kb
  shm_kb="$(df -k /dev/shm 2>/dev/null | awk 'NR==2 {print $2}')"
  if [[ -n "$shm_kb" && "$shm_kb" -lt 262144 ]]; then
    browser_extra+=(--disable-dev-shm-usage)
    log "desktop: /dev/shm is only $((shm_kb / 1024)) MB — starting the browser with --disable-dev-shm-usage (set shm_size on the service to remove this)"
  fi

  # EGRESS FOR THE BROWSER — the same selective policy as the harness, never the
  # raw upstream. Chromium does read the proxy env in its UPPER-CASE spelling
  # (measured on this image's Brave 158: `HTTPS_PROXY` alone made it emit
  # `CONNECT example.com:443`), so an unqualified export would drag the browser
  # through whatever the harness uses — a second consumer of a hop that already
  # proved able to take the whole container offline. Point the browser at the same
  # loopback router while it exists: the Platform hosts take the upstream route
  # (the sign-in authorize page is on chat.deepseek.com, which the container's own
  # address cannot load: measured 403 CloudFront block page in a real Brave), and
  # everything else — noVNC, the harness UI, the WebSocket event streams — is
  # tunneled DIRECT. A dead proxy therefore costs one host, never the desktop.
  #   DSH_DESKTOP_PROXY=direct   force DIRECT (--no-proxy-server)
  #   DSH_DESKTOP_PROXY=<url>    force that proxy for the whole browser
  declare -a browser_proxy=()
  local desktop_proxy="${DSH_DESKTOP_PROXY:-router}"
  if [[ "$desktop_proxy" == "direct" ]]; then
    browser_proxy+=(--no-proxy-server)
    desktop_proxy="direct (forced)"
  elif [[ "$desktop_proxy" == "router" ]]; then
    if [[ -n "${EGRESS_ROUTER_URL:-}" ]]; then
      browser_proxy+=(--proxy-server="${EGRESS_ROUTER_URL}")
      desktop_proxy="${EGRESS_ROUTER_URL} (selective: ${EGRESS_ROUTE_HOSTS} -> upstream, rest DIRECT)"
    else
      browser_proxy+=(--no-proxy-server)
      desktop_proxy="direct (no egress router)"
    fi
  else
    browser_proxy+=(--proxy-server="${desktop_proxy}")
  fi
  log "desktop: browser egress = ${desktop_proxy}"

  # Supervise the browser: a crash must not take the desktop (and with it the
  # panel and the model's browser tools) down for the rest of the container's
  # life.
  (
    while :; do
      desktop_env env -u HTTPS_PROXY -u HTTP_PROXY -u ALL_PROXY \
                     -u https_proxy -u http_proxy -u all_proxy -u NODE_USE_ENV_PROXY \
        brave-desktop \
        --user-data-dir="$DESKTOP_PROFILE" \
        --password-store=basic \
        --remote-debugging-address=127.0.0.1 \
        --remote-debugging-port="$DSH_CDP_PORT" \
        --window-position=0,0 \
        --window-size="${DSH_DESKTOP_WIDTH},${DSH_DESKTOP_HEIGHT}" \
        --no-first-run --no-default-browser-check --hide-crash-restore-bubble \
        ${browser_extra[@]+"${browser_extra[@]}"} \
        ${browser_proxy[@]+"${browser_proxy[@]}"} \
        "${DSH_DESKTOP_START_URL:-about:blank}" >>"$DESKTOP_TMP/logs/brave.log" 2>&1
      log "desktop: browser exited (status=$?) — restarting"
      sleep 1
    done
  ) &
  desktop_pids+=("$!")
  write_desktop_state up "display ${DISPLAY} ${DSH_DESKTOP_WIDTH}x${DSH_DESKTOP_HEIGHT}, noVNC on 127.0.0.1:${DSH_NOVNC_PORT}, CDP on 127.0.0.1:${DSH_CDP_PORT}, profile ${DESKTOP_PROFILE}"
  return 0
}


# ---------------------------------------------------------------------
# The personal VM supervisor (see docker/cua-vm-supervisor.mjs).
#
# It starts BEFORE any Session and outside the agent's sandbox, because that is
# the only way a workspace-write session can have a VM at all: the sandbox
# grants /dev/null + /tmp + the workspace root, and QEMU needs /dev/kvm O_RDWR
# while the disks must stay outside the workspace. The tools talk to this
# process over the socket; nothing else opens the device.
#
# A boot here without /dev/kvm (compose.emulator.yaml not applied) is not fatal:
# the supervisor still starts, and vm_ensure reports the device error.
# ---------------------------------------------------------------------
start_cua_supervisor() {
  [[ "${DSH_CUA_VM:-1}" == "0" ]] && { log "cua vm: disabled (DSH_CUA_VM=0)"; return 0; }
  if [[ ! -r /usr/local/bin/cua-vm-supervisor ]]; then
    log "WARN: cua vm: supervisor is not installed — VM tools will report the failure"
    return 0
  fi
  local store="${CUA_VM_STORE:-/cua-vm}"
  local sock="${CUA_SUPERVISOR_SOCK:-/tmp/cua-vm/supervisor.sock}"
  mkdir -p "$store/home" "$(dirname "$sock")" 2>/dev/null || true
  if [[ ! -w "$store" ]]; then
    log "WARN: cua vm: $store is not writable — mount the cua-vm volume at /cua-vm"
    return 0
  fi
  CUA_VM_STORE="$store" CUA_VM_HOME="$store/home" CUA_SUPERVISOR_SOCK="$sock" \
    CUA_WORKSPACE_ROOT="${CUA_WORKSPACE_ROOT:-/workspace}" CUA_BIN="${CUA_BIN:-/usr/local/bin/cua}" \
    node /usr/local/bin/cua-vm-supervisor >>"$store/supervisor.log" 2>&1 &
  CUA_SUPERVISOR_PID=$!
  local i
  for i in $(seq 1 50); do [[ -S "$sock" ]] && break; sleep 0.1; done
  if [[ -S "$sock" ]]; then
    log "cua vm: supervisor ready on $sock (store $store, ONE VM per workspace)"
  else
    log "WARN: cua vm: supervisor did not create $sock — see $store/supervisor.log"
  fi
}


# Reached only for the `web` command: every other form exec'd above.
DESKTOP_ACTIVE=0
if [[ "$DESKTOP_ENABLED" != "0" ]]; then
  if start_desktop; then
    DESKTOP_ACTIVE=1
    log "browser desktop ready — served by the proxy at /${DSH_DESKTOP_PREFIX}/ (no extra port published)"
  else
    write_desktop_state failed "the desktop stack did not start"
    log "WARNING: the browser desktop failed to start — the harness boots without it, and /${DSH_DESKTOP_PREFIX}/ returns 502 until it is fixed"
  fi
else
  write_desktop_state disabled "DSH_DESKTOP_ENABLED=0"
  log "browser desktop disabled (DSH_DESKTOP_ENABLED=0)"
fi

# The harness child gets the (possibly temporary) DSH_HOME; every other process
# — the proxy, the recovery surface, the entrypoint — keeps the real home.
start_cua_supervisor || true

DSH_HOME="$HARNESS_HOME" node "${node_flags[@]}" "$DSH_BIN" --profile "${PROFILE}" \
  ${overlay_args[@]+"${overlay_args[@]}"} \
  --no-open --host 127.0.0.1 --port "$DSH_PORT" \
  ${trusted_args[@]+"${trusted_args[@]}"} "$@" >"$DSH_LOG" 2>&1 &
DSH_PID=$!
tail -F "$DSH_LOG" 2>/dev/null &
TAIL_PID=$!

log "starting reverse proxy on ${PROXY_HOST}:${PROXY_PORT}"
node "$PROXY_SCRIPT" &
PROXY_PID=$!

terminate() {
  log "signal received — stopping DSH (${DSH_PID}), proxy (${PROXY_PID}) and the desktop"
  : > /tmp/dsh-stopping
  kill -TERM "$DSH_PID" "$PROXY_PID" ${TAIL_PID:+"$TAIL_PID"} ${WATCHDOG_PID:+"$WATCHDOG_PID"} \
    ${CUA_SUPERVISOR_PID:+"$CUA_SUPERVISOR_PID"} 2>/dev/null || true
  # The browser lives under a restart supervisor: stop the supervisor first,
  # otherwise it simply brings the browser back while we are tearing down.
  for pid in ${desktop_pids[@]+"${desktop_pids[@]}"}; do
    kill -TERM "$pid" 2>/dev/null || true
  done
  pkill -TERM -f '/usr/bin/brave-browser' 2>/dev/null || true
}
trap terminate TERM INT

# Wait for DSH to accept HTTP on its loopback port (profile boot can take a while)
for i in $(seq 1 120); do
  if curl -s -o /dev/null "http://127.0.0.1:${DSH_PORT}/"; then
    break
  fi
  if ! kill -0 "$DSH_PID" 2>/dev/null; then
    fatal "dsh exited during startup (exit=$?) — check logs above"
  fi
  sleep 1
done

# Reuse the persistent Brave tab instead of adding another about:blank on every
# boot. The desktop bridge also closes the other page tabs after CDP is ready.
# DSH requires the boot session cookie for API calls; a bare token query only
# authenticates the initial navigation, so establish the cookie first.
if [[ "$DESKTOP_ACTIVE" == "1" ]]; then
  desktop_start_url="${DSH_DESKTOP_START_URL:-about:blank}"
  desktop_payload="$(node -e 'process.stdout.write(JSON.stringify({ url: process.argv[1], reveal: false }))' "$desktop_start_url")"
  desktop_token=""
  for _ in $(seq 1 30); do
    desktop_token="$(grep -m1 -oE '\?token=[A-Za-z0-9_-]+' "$DSH_LOG" 2>/dev/null | cut -d= -f2 || true)"
    [[ -n "$desktop_token" ]] && break
    sleep 1
  done
  if [[ -n "$desktop_token" ]]; then
    curl -sS -f -c /tmp/dsh-desktop-cookie \
      "http://127.0.0.1:${DSH_PORT}/?token=${desktop_token}" >/dev/null 2>&1 && \
    curl -sS -f -b /tmp/dsh-desktop-cookie -X POST -H 'content-type: application/json' \
      --data "$desktop_payload" \
      "http://127.0.0.1:${DSH_PORT}/browser-desktop/open" >/dev/null 2>&1 || \
      log "WARNING: could not normalize browser tabs"
  else
    log "WARNING: could not normalize browser tabs (boot token unavailable)"
  fi
fi

# Zero-auth LAN mode: `dsh web` generates a session token at boot and prints
# its URL. Capture it and hand it to the reverse proxy so it can transparently
# mint browser sessions — the user just opens the bare LAN URL. The token is
# in-memory per boot; that is fine because the proxy re-mints on next visit.
DSH_TOKEN=""
[[ -s "$DSH_LOG" ]] && DSH_TOKEN="$(grep -m1 -oE '\?token=[A-Za-z0-9_-]+' "$DSH_LOG" | cut -d= -f2 || true)"
if [[ -n "$DSH_TOKEN" ]]; then
  export DSH_TOKEN
  printf '%s\n' "$DSH_TOKEN" > /tmp/dsh-token
  log "dsh web token captured — proxy auto-authenticates browsers (zero-auth LAN)"
fi
# The token line can land AFTER the HTTP listener answers (race seen in the
# wild: banner said "n/a" while dsh printed its token moments later). Retry in
# the background — the proxy re-reads /tmp/dsh-token per request, so auto-login
# activates the moment the token appears, no restart needed.
(
  for _ in $(seq 1 300); do
    tok="$(grep -m1 -oE '\?token=[A-Za-z0-9_-]+' "$DSH_LOG" 2>/dev/null | cut -d= -f2 || true)"
    if [[ -n "$tok" ]]; then
      printf '%s\n' "$tok" > /tmp/dsh-token
      log "dsh web token captured (background retry) — auto-login active"
      exit 0
    fi
    kill -0 "$DSH_PID" 2>/dev/null || exit 0
    sleep 1
  done
  log "WARNING: boot token never appeared — zero-auth auto-login inactive"
) &
DSH_TOKEN_URL="$(grep -m1 -oE '/\?token=[A-Za-z0-9_-]+' "$DSH_LOG" 2>/dev/null || true)"

AUTH_STATE="OFF"
[[ -n "${PROXY_USERNAME:-}" && -n "${PROXY_PASSWORD:-}" ]] && AUTH_STATE="ON"

# Bail out early (rather than printing a misleading ready banner) if either
# process died while we were waiting for DSH to boot.
if ! kill -0 "$DSH_PID" 2>/dev/null; then fatal "dsh exited during startup — check logs above"; fi
if ! kill -0 "$PROXY_PID" 2>/dev/null; then fatal "proxy exited during startup — check logs above"; fi

# A degraded boot still SERVES the UI, so it is not a failure — but the user
# should not have to open the container log to learn that an entry did not
# activate, or which profile is missing a plugin. Record it as degraded with
# the reasons; the in-app panel and the recovery page both read this.
if grep -qE "warning: [0-9]+ entr(y|ies) did not activate|failed to import" "$DSH_LOG" 2>/dev/null; then
  DEGRADED="$(grep -E "did not activate|failed to import|skipping profile bundle|Error:" "$DSH_LOG" 2>/dev/null | head -12 | paste -sd ' | ' - || true)"
  write_boot_state degraded "the harness started with errors" "${DEGRADED:-see the log tail}"
  log "WARNING: degraded boot — see the recovery panel for details"
else
  write_boot_state ready "" ""
  # Healthy boot: capture a startup checkpoint for the recovery screen's
  # Rollback tab (3 rotating slots in $DSH_HOME/.recovery-checkpoints).
  # A degraded boot is NOT checkpointed — it is the configuration itself
  # that may need rolling back. Failures here must never block the boot.
  # A Safe Mode boot captures nothing either: it is the temporary
  # environment, not the configuration anyone would want to roll back to.
  if [[ "$SAFE_MODE" == "1" ]]; then
    log "SAFE MODE: checkpoint capture skipped (temporary environment)"
  else
    node -e 'import("/opt/seek-harness/recovery.mjs").then((m) => { const r = m.captureCheckpoint(process.env); if (r) console.log("[seek-harness] startup checkpoint", r.skipped ? "skipped after restore (slots preserved)" : "captured into " + r.slot); }).catch(() => {})' || true
  fi
fi
# Re-record the ready/degraded state with the FULL boot log once the banner
# lands (see record_ready_log above) — without this the Diagnostics tab shows
# a single token line for healthy boots.
record_ready_log
# Late-death watchdog: if the harness dies AFTER the ready banner (a plugin that
# crashes on its first request, an OOM), flip the state to failed so the recovery
# page shows the real reason instead of an empty 502. A deliberate stop writes the
# flag first, so a normal container stop is never reported as a boot failure.
# A REQUESTED profile switch (/tmp/dsh-restart-requested, written by the in-app
# switcher) is deliberate too: it must not be recorded as a crash.
(
  while kill -0 "$DSH_PID" 2>/dev/null; do
    [[ -f /tmp/dsh-stopping || -f /tmp/dsh-restart-requested ]] && exit 0
    sleep 5
  done
  [[ -f /tmp/dsh-stopping || -f /tmp/dsh-restart-requested ]] && exit 0
  write_boot_state failed "the harness process exited after startup" "exit observed by the entrypoint watchdog"
) &
WATCHDOG_PID=$!

log "=============================================================="
log " DeepSeek Harness is ready"
log "   local : http://127.0.0.1:${PROXY_PORT}/"
log "   LAN   : http://<host-ip>:${PROXY_PORT}/   (basic auth: ${AUTH_STATE})"
log "   token : ${DSH_TOKEN_URL:-pending (background capture)}   (append to your LAN URL; auto-login usually makes it unnecessary)"
log "   WS channels are forwarded automatically by the proxy"
if [[ "$DESKTOP_ACTIVE" == "1" ]]; then
  log "   browser desktop (Browser Use + human takeover):"
  log "     same port, no extra publish:  http://<host-ip>:${PROXY_PORT}/${DSH_DESKTOP_PREFIX}/vnc.html"
else
  log "   browser desktop: not running (see the warning above)"
fi
log "   DSH pid=${DSH_PID}  proxy pid=${PROXY_PID}"
log "=============================================================="

# Supervise. A DSH exit keeps the REVERSE PROXY serving the recovery page, so a
# profile that cannot boot is fixable from the browser instead of becoming a
# crash loop. The proxy's own exit (a deliberate restart from that page) still
# shuts the stack down so the container policy can boot the new selection — and so
# does a profile switch requested in the UI (/tmp/dsh-restart-requested).
set +e
while true; do
  wait -n "$DSH_PID" "$PROXY_PID"
  status=$?
  if ! kill -0 "$PROXY_PID" 2>/dev/null; then
    log "proxy exited (status=${status}) — shutting down"
    terminate
    exit "$status"
  fi
  if [[ -f /tmp/dsh-restart-requested ]]; then
    log "profile switch requested — shutting the stack down so the container boots the new selection"
    terminate
    exit 0
  fi
  write_boot_state failed "the harness process exited" "recovery surface serving on port ${PROXY_PORT}"
  log "harness exited (status=${status}) — recovery surface still serving on ${PROXY_HOST}:${PROXY_PORT}"
  log "open the harness URL to switch profile or boot Safe Mode"
  wait "$PROXY_PID"
  exit 0
done
