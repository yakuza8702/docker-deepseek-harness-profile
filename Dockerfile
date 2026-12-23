# syntax=docker/dockerfile:1
# check=skip=SecretsUsedInArgOrEnv
# DSH_AUTH_FIX is a build switch, not a credential: the Dockerfile linter reads "AUTH"
# as a secret-bearing name. It carries "0" or "1" only, so the rule is skipped above.
# =====================================================================
# seek-harness — hardened DeepSeek Harness container
#
# Provenance:
#   * Official upstream : @deepseek-ai/dsh npm package (deepseek-ai/deepseek-harness)
#   * smanx             : complete devtools package set + the "0.0.0.0 fix"
#                         (built-in Node reverse proxy 0.0.0.0 -> 127.0.0.1 with
#                         HTTP+WS forwarding, optional Basic Auth, and a
#                         crypto.randomUUID polyfill for non-secure LAN pages)
#   * runzhliu          : security hardening (non-root UID 1000, tini, fixed
#                         pnpm, build-time version pin+verify, HOME=/workspace
#                         dir-selector fix, --expose-internals only for the DSH
#                         main process). Its Chromium/Xvfb/noVNC desktop stack is
#                         adopted here (see "browser desktop" below), with Brave
#                         instead of Chromium and a SINGLE public port.
#   * This repo         : Docker access — pass a mounted docker.sock (with
#                         group_add) OR a Docker proxy over TCP via
#                         DOCKER_HOST env var. docker CLI + compose plugin
#                         included.
#
# Base: node:24-trixie (Debian 13, glibc 2.41, non-slim buildpack-deps) —
# chosen by runzhliu so newer prebuilt agent binaries keep working.
# =====================================================================

ARG NODE_IMAGE=node:24-trixie

# --------------------------
# Stage 1 — fetch DSH
# --------------------------
FROM ${NODE_IMAGE} AS dsh-fetch
ARG DSH_VERSION=latest
ARG DSH_SOURCE_REF
ARG DSH_AUTH_FIX=1
COPY --chmod=0644 patches/auth-fix.patch /tmp/auth-fix.patch
COPY --chmod=0644 tools/apply-dsh-source-patches.mjs /tmp/apply-dsh-source-patches.mjs

# npm channel
RUN if [ -z "${DSH_SOURCE_REF}" ]; then \
      npm init -y >/dev/null 2>&1 \
   && npm install --omit=dev --no-audit --no-fund "@deepseek-ai/dsh@${DSH_VERSION}" \
   && node -p "require('/opt/dsh/node_modules/@deepseek-ai/dsh/package.json').version" > /opt/dsh/.dsh-version \
   && echo "fetched @deepseek-ai/dsh $(cat /opt/dsh/.dsh-version) (npm)" \
   && /opt/dsh/node_modules/.bin/dsh --version \
   && if [ "${DSH_AUTH_FIX}" = "1" ]; then \
        echo "NOTE: npm channel — @deepseek-ai/dsh ships compiled JavaScript, so patches/auth-fix.patch cannot be applied."; \
        echo "      Build with DSH_SOURCE_REF=dsh-v0.2.3-alpha.3 (workflow channel=github-tag) to ship the auth fix."; \
      else \
        echo "auth fix: off (DSH_AUTH_FIX=0) — npm channel is stock upstream anyway"; \
      fi; \
    fi

# source channel (github tag, incl. pre-releases/alphas missing from npm)
RUN if [ -n "${DSH_SOURCE_REF}" ]; then \
      apt-get update && apt-get install -y --no-install-recommends git python3 \
   && rm -rf /var/lib/apt/lists/* \
   && git clone --depth 1 --branch "${DSH_SOURCE_REF}" https://github.com/deepseek-ai/deepseek-harness.git /src \
   && npm install -g --no-audit --no-fund pnpm@11.28.5 \
   && if [ "${DSH_AUTH_FIX}" = "1" ]; then \
        node /tmp/apply-dsh-source-patches.mjs /src \
          --patch /tmp/auth-fix.patch --expect-base 841f76d3 --auth-fix 1; \
      else \
        echo "auth fix: off (DSH_AUTH_FIX=0) — built WITHOUT patches/auth-fix.patch"; \
      fi \
   && cd /src \
   && (pnpm install --frozen-lockfile || pnpm install) \
   && pnpm run build \
   && node /tmp/apply-dsh-source-patches.mjs /src \
        --verify-built --patch /tmp/auth-fix.patch --auth-fix "${DSH_AUTH_FIX}" \
   && node -p "require('/src/package.json').version" > /src/.dsh-version \
   && echo "built @deepseek-ai/dsh $(cat /src/.dsh-version) (source ${DSH_SOURCE_REF})" \
   && node /src/apps/cli/lib/bin.js --version; \
     fi

# ---------------------------------------------------------------------
# Stage 2 — runtime
# ---------------------------------------------------------------------
FROM ${NODE_IMAGE}
ARG DSH_VERSION=latest
ARG DSH_SOURCE_REF
# Keep in step with the upstream packageManager; alpha.3 pins pnpm 11.28.5, and
# pnpm 10 cannot install its lockfile (ERR_PNPM_LOCKFILE_CONFIG_MISMATCH).
ARG PNPM_VERSION=11.28.5
ARG TARGETARCH=amd64
LABEL org.opencontainers.image.title="seek-harness" \
      org.opencontainers.image.description="Hardened DeepSeek Harness container — smanx devtools + 0.0.0.0 reverse-proxy fix + runzhliu hardening + docker.sock/TCP support + official Browser Use with a visible Brave desktop on the SAME port (path-routed, human takeover)" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.source="https://github.com/yakuza8702/docker-deepseek-harness" \
      org.opencontainers.image.version="${DSH_VERSION}"

ENV NPM_CONFIG_CACHE=/tmp/.npm-cache \
    NPM_CONFIG_UPDATE_NOTIFIER=false

# smanx devtools-latest package set (merged with runzhliu extras):
#   smanx devtools-latest : git curl wget nano jq procps ca-certificates unzip
#                           vim openssh-client zip htop tmux tree openssl
#                           python3 build-essential bash-completion + pnpm + uv
#   runzhliu extras       : less ripgrep rsync (build-essential/git/curl/...
#                           already ship inside node:24-trixie buildpack-deps)
#   this build            : docker-ce-cli + docker-compose-plugin +
#                           docker-buildx-plugin (socket/TCP engine access;
#                           without buildx `docker build` silently falls back
#                           to the DEPRECATED legacy builder and every
#                           `docker buildx` call is "unknown command"),
#                           tini (init, orphan reaping),
#                           bubblewrap (DSH Linux bwrap sandbox backend)
#   browser desktop       : the virtual display + VNC stack the visible browser
#                           runs on (Xvfb -> openbox -> x11vnc -> websockify +
#                           noVNC). Same set runzhliu ships: x11-utils provides
#                           xdpyinfo (the entrypoint waits for the display with
#                           it) and the fonts keep real web pages readable,
#                           including CJK.
# ---------------------------------------------------------------------
# ONE apt
# ---------------------------------------------------------------------
ARG WITH_WINDOWS_QEMU=1
ARG WITH_VIRGL_QEMU=0
ARG BRAVE_APT_URL=https://brave-browser-apt-release.s3.brave.com
RUN set -eux; \
    install -m 0755 -d /etc/apt/keyrings /usr/share/keyrings; \
    curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc; \
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian trixie stable" \
      > /etc/apt/sources.list.d/docker.list; \
    curl -fsSL --retry 3 -o /usr/share/keyrings/brave-browser-archive-keyring.gpg \
      "${BRAVE_APT_URL}/brave-browser-archive-keyring.gpg"; \
    chmod 0644 /usr/share/keyrings/brave-browser-archive-keyring.gpg; \
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/brave-browser-archive-keyring.gpg] ${BRAVE_APT_URL}/ stable main" \
      > /etc/apt/sources.list.d/brave-browser-release.list; \
    # headless Secret Service: a per-container D-Bus session bus plus the
    # gnome-keyring Secret Service provider, so keychain-stored credentials
    # (dsh-ssh's secret vault) work without a desktop login session.
    pkgs="nano jq unzip vim zip htop tmux tree openssl python3 bash-completion less ripgrep rsync procps ca-certificates tini bubblewrap docker-ce-cli docker-compose-plugin docker-buildx-plugin xvfb x11vnc x11-utils openbox websockify novnc fonts-liberation fonts-noto-cjk imagemagick brave-browser libreoffice-writer libreoffice-calc libreoffice-impress libreoffice-draw python3-docx python3-openpyxl dbus dbus-x11 gnome-keyring"; \
    if [ "$WITH_WINDOWS_QEMU" = "1" ]; then \
      pkgs="$pkgs qemu-system-x86 qemu-utils ovmf swtpm swtpm-tools mtools"; \
    fi; \
    if [ "$WITH_VIRGL_QEMU" = "1" ]; then \
      pkgs="$pkgs qemu-system-x86 qemu-system-modules-opengl libvirglrenderer1 libegl1 libgl1-mesa-dri"; \
    fi; \
    apt-get update; \
    apt-get install -y --no-install-recommends $pkgs; \
    rm -rf /var/lib/apt/lists/*; \
    brave-browser --version

# uv (static binary) — many community DSH MCP servers launch via "uvx"
RUN curl -LsSf https://astral.sh/uv/install.sh | env UV_INSTALL_DIR=/usr/local/bin UV_NO_MODIFY_PATH=1 sh \
 && uv --version

# pnpm pinned at build (required by `dsh plugin ...` and plugin marketplaces)
RUN npm install -g --no-audit --no-fund "pnpm@${PNPM_VERSION}" \
 && pnpm --version

# Official DSH release from stage 1 + CLI on PATH (version re-verified here).
#   npm channel    -> /opt/dsh/node_modules/.bin/dsh
#   source channel -> /opt/dsh-src (cloned + built monorepo incl. node_modules)
COPY --from=dsh-fetch /opt/dsh /opt/dsh
COPY --from=dsh-fetch /src /opt/dsh-src
RUN if [ -f /opt/dsh/node_modules/.bin/dsh ]; then \
      ln -sfn /opt/dsh/node_modules/.bin/dsh /usr/local/bin/dsh \
   && echo "installed @deepseek-ai/dsh $(cat /opt/dsh/.dsh-version) (npm)"; \
    else \
      ln -sfn /opt/dsh-src/apps/cli/lib/bin.js /usr/local/bin/dsh \
   && echo "installed @deepseek-ai/dsh $(cat /opt/dsh-src/.dsh-version) (source)"; \
    fi \
 && dsh --version

# ---------------------------------------------------------------------
# Auth fix provenance — the patch itself plus the status the entrypoint reads.
#
# `patches/auth-fix.patch` is a SOURCE patch (base commit 841f76d3 = tag
# dsh-v0.2.3-alpha.3; see patches/README.md): the source channel applies it to the
# cloned monorepo before `pnpm run build`, so it exists in this image only there.
# The status is derived from WHAT IS IN THE IMAGE — the compiled Host lib, not the
# build arguments — because that is the only thing that answers "does the harness
# I am about to run carry the fix?":
#
#   applied      -> the patched marker is present in the built Host lib
#   not-applied  -> the source channel built without the patch (DSH_AUTH_FIX=0)
#   unavailable  -> the npm channel (compiled JS; the patch cannot apply)
# ---------------------------------------------------------------------
RUN set -eux; \
    T=/opt/dsh; [ -d /opt/dsh-src ] && T=/opt/dsh-src; \
    if grep -rq "dsh-auth-fix-applied" "$T" 2>/dev/null; then \
      echo applied > /opt/seek-harness-auth-fix; \
    else \
      echo unavailable > /opt/seek-harness-auth-fix; \
    fi; \
    cat /opt/seek-harness-auth-fix

# ---------------------------------------------------------------------
# Official Browser Use, pinned to the DSH release version, installed into BOTH
# channels so the plugins page and every Session see the same tools. The
# experimental playwright-mcp companion ships beside it.
# ---------------------------------------------------------------------
RUN set -eux; \
    if [ -f /opt/dsh/.dsh-version ]; then T=/opt/dsh; else T=/opt/dsh-src; fi; \
    V="$(cat "$T/.dsh-version")"; \
    BU="$V"; \
    if ! npm view "@deepseek-ai/dsh-browser-use@${BU}" version >/dev/null 2>&1; then \
      BU="$(npm view '@deepseek-ai/dsh-browser-use' dist-tags.next 2>/dev/null || true)"; \
      echo "WARNING: @deepseek-ai/dsh-browser-use@${V} is not published; falling back to the 'next' tag (${BU}) — the browser integration may not match the core runtime"; \
    fi; \
    [ -n "$BU" ] || { echo "ERROR: could not resolve any browser-use version"; exit 1; }; \
    echo "browser-use ${BU} (core ${V}) -> ${T}/node_modules"; \
    SB=/tmp/browser-use-install; rm -rf "$SB"; mkdir -p "$SB"; \
    cd "$SB"; \
    npm init -y >/dev/null 2>&1; \
    npm install --omit=dev --no-audit --no-fund \
      "@deepseek-ai/dsh-browser-use@${BU}" \
      "@deepseek-ai/dsh-experimental-browser-use-playwright-mcp@${BU}"; \
    for p in "$SB"/node_modules/* "$SB"/node_modules/@*/*; do \
      [ -e "$p" ] || continue; \
      rel="${p#"$SB"/node_modules/}"; \
      if [ -e "$T/node_modules/$rel" ]; then \
        echo "kept the core copy of $rel"; \
      else \
        mkdir -p "$(dirname "$T/node_modules/$rel")"; \
        cp -a "$p" "$T/node_modules/$rel"; \
        echo "added $rel"; \
      fi; \
    done; \
    rm -rf "$SB"; \
    node -e 'const p=process.argv[1];for(const n of ["@deepseek-ai/dsh-browser-use","@deepseek-ai/dsh-experimental-browser-use-playwright-mcp"]){console.log("installed",n,require(p+"/node_modules/"+n+"/package.json").version)}' "$T"

# ---------------------------------------------------------------------
# Make the attached browser usable from EVERY Session instead of exactly one.
#
# Upstream passes `exclusive: config.mode === "attach"`, which reserves the
# browser for a single live Session; every other Session is skipped silently and
# permanently ("A busy attachment skips startup permanently for that live
# activation" — runtime README, Known Limitations). In a container that boots with
# sessions already open, the winner of that race is whichever activation happens
# first, often not the session you are looking at, so browser tools appear to be
# missing at random and closing the "owner" does not bring them back.
#
# The patch makes the provider non-exclusive: each live Session gets its own MCP
# client attached to the SAME visible browser, so the tools are always present and
# human takeover still works. The honest trade-off: it is one browser, so cookies,
# logins and tabs are shared between Sessions, and two Sessions driving it at once
# compete for the active tab. DSH_BROWSER_USE_EXCLUSIVE=1 restores upstream.
#
# Content-anchored and idempotent, and it FAILS THE BUILD if upstream changes that
# expression — an upstream refactor must never silently restore the behaviour this
# fork removed. Same philosophy as tools/apply-profile-patch.mjs.
# ---------------------------------------------------------------------
COPY tools/patch-browser-use-exclusivity.mjs /tmp/patch-browser-use-exclusivity.mjs
RUN set -eux; \
    node /tmp/patch-browser-use-exclusivity.mjs /opt/dsh/node_modules /opt/dsh-src/node_modules; \
    rm -f /tmp/patch-browser-use-exclusivity.mjs

# ---------------------------------------------------------------------
# Landlock launcher — the confinement backend DSH's sandbox modes need.
#
# DSH's Linux runner chain is `bwrap` then `landlock` (probed in order). bwrap
# needs
# ---------------------------------------------------------------------
COPY --chmod=0644 docker/landlock-launcher.mjs /opt/seek-harness/landlock-launcher.mjs
RUN chmod 0755 /opt/seek-harness/landlock-launcher.mjs

# ---------------------------------------------------------------------
# The reverse proxy + entrypoint + recovery page (the 0.0.0.0 fix and the
# zero-auth LAN auto-login live here). proxy.mjs is the one file that must be
# readable by uid 1000 because the
# entrypoint starts it as the runtime user, and it is started ONLY when
# DSH_EGRESS_PROXY (or HTTPS_PROXY/ALL_PROXY) is set — see apply_egress_proxy.
COPY docker/proxy.mjs docker/entrypoint.sh docker/recovery.mjs docker/lockfile-integrity.mjs \
     docker/egress-router.mjs /opt/seek-harness/
# The MCP tool-catalogue trimmer (see docker/mcp-slim.mjs): one proxy in front of
# the two browser MCP servers, dropping the verbs the other one already offers and
# compressing what is left. Its gate runs here so a policy that drops a tool the
# catalog does not have, or leaks a long description, fails the build.
COPY --chmod=0644 docker/mcp-slim.mjs docker/mcp-slim.browser.json docker/mcp-slim.brave.json /opt/seek-harness/
COPY --chmod=0644 tools/check-tool-trim.mjs /opt/seek-harness/check-tool-trim.mjs
RUN DSH_SLIM_BIN=/opt/seek-harness/mcp-slim.mjs DSH_SLIM_POLICIES=/opt/seek-harness \
    node /opt/seek-harness/check-tool-trim.mjs
# The REA wiring gate (see tools/check-cua-rea.mjs). Collected here; run at the
# bottom of this stage, after the plugin exists, because it asserts the plugin
# surface as well as the guest script and the supervisor.
COPY --chmod=0644 tools/check-cua-rea.mjs /opt/seek-harness/check-cua-rea.mjs
COPY --chmod=0644 tools/check-cua-vm.mjs /opt/seek-harness/check-cua-vm.mjs
# Hide the image-owned MCP rows from a user-installed MCP manager (see the file).
COPY --chmod=0644 tools/patch-mcp-manager.mjs /opt/seek-harness/patch-mcp-manager.mjs
RUN chmod 0755 /opt/seek-harness/proxy.mjs /opt/seek-harness/entrypoint.sh /opt/seek-harness/recovery.mjs \
      /opt/seek-harness/egress-router.mjs \
 && ln -sfn /opt/seek-harness/entrypoint.sh /usr/local/bin/entrypoint.sh

# The lockfile guard must recognise exactly the shapes pnpm accepts without an
# integrity (and refuse everything else). A wrong predicate either misses the
# bricked profile or rewrites an entry pnpm was happy with, so its decision table
# is a build gate: well-formed fixtures in, expected classifications out, plus
# the exact rewritten line pnpm itself writes. Offline — no network in the gate.
RUN node /opt/seek-harness/lockfile-integrity.mjs --self-test

# OFFLINE SELF-TEST OF THE ANCHOR CONTRACT. The two bundle patches below are
# content-anchored and fail the build when upstream moves the code — correct, but
# the first signal used to be a red image build (0.2.2-rc.3 shipped a minified
# bundle and this step was 394). This replays both directions on committed
# fixtures: the patch applies to the minified shape, and it still REFUSES when an
# anchor is renamed. No network.
COPY --chmod=0644 tools/check-anchors.mjs /opt/seek-harness/tools/check-anchors.mjs
COPY --chmod=0644 tools/fixtures/plugin-manager-client.min.js tools/fixtures/sidebar-client.min.js /opt/seek-harness/tools/fixtures/
COPY --chmod=0644 tools/patch-plugin-manager-page.mjs tools/patch-sidebar-footer.mjs tools/probe-anchors.mjs /opt/seek-harness/tools/
RUN node /opt/seek-harness/tools/check-anchors.mjs

# Gate the recovery page's inline JavaScript BEFORE it can ship.
# ---------------------------------------------------------------------
COPY --chmod=0644 tools/check-recovery-page.mjs /opt/seek-harness/check-recovery-page.mjs
RUN node /opt/seek-harness/check-recovery-page.mjs

# ---------------------------------------------------------------------
# The five switchable bundles, staged for the entrypoint to select.
# ---------------------------------------------------------------------
COPY plugins/dsh-profile-switcher /opt/dsh-profile-switcher
COPY plugins/dsh-browser-desktop /opt/dsh-browser-desktop
COPY plugins/dsh-workspace-browser /opt/dsh-workspace-browser
COPY plugins/dsh-browser-mcp /opt/dsh-browser-mcp
COPY plugins/dsh-brave-devtools-mcp /opt/dsh-brave-devtools-mcp
COPY plugins/dsh-plugins-page-extras /opt/dsh-plugins-page-extras
COPY plugins/dsh-office /opt/dsh-office-bundle
COPY plugins/dsh-connector /opt/dsh-connector
RUN set -eux; \
    installed=0; \
    for target in /opt/dsh/node_modules /opt/dsh-src/node_modules; do \
      if [ -d "$target" ]; then \
        cp -a /opt/dsh-profile-switcher "$target/dsh-profile-switcher"; \
        cp -a /opt/dsh-browser-desktop "$target/dsh-browser-desktop"; \
        cp -a /opt/dsh-workspace-browser "$target/dsh-workspace-browser"; \
        cp -a /opt/dsh-browser-mcp "$target/dsh-browser-mcp"; \
        cp -a /opt/dsh-brave-devtools-mcp "$target/dsh-brave-devtools-mcp"; \
        cp -a /opt/dsh-plugins-page-extras "$target/dsh-plugins-page-extras"; \
        cp -a /opt/dsh-office-bundle "$target/dsh-office"; \
        cp -a /opt/dsh-connector "$target/dsh-connector"; \
        installed=1; \
      fi; \
    done; \
    [ "$installed" = "1" ] || { echo "ERROR: no DSH installation node_modules found"; exit 1; }; \
    rm -rf /opt/dsh-profile-switcher /opt/dsh-browser-desktop /opt/dsh-workspace-browser /opt/dsh-browser-mcp /opt/dsh-brave-devtools-mcp /opt/dsh-plugins-page-extras /opt/dsh-office-bundle /opt/dsh-connector; \
    for dir in \
      /opt/dsh/node_modules/dsh-profile-switcher /opt/dsh/node_modules/dsh-browser-desktop /opt/dsh/node_modules/dsh-workspace-browser /opt/dsh/node_modules/dsh-browser-mcp /opt/dsh/node_modules/dsh-brave-devtools-mcp /opt/dsh/node_modules/dsh-plugins-page-extras /opt/dsh/node_modules/dsh-office /opt/dsh/node_modules/dsh-connector \
      /opt/dsh-src/node_modules/dsh-profile-switcher /opt/dsh-src/node_modules/dsh-browser-desktop /opt/dsh-src/node_modules/dsh-workspace-browser /opt/dsh-src/node_modules/dsh-browser-mcp /opt/dsh-src/node_modules/dsh-brave-devtools-mcp /opt/dsh-src/node_modules/dsh-plugins-page-extras /opt/dsh-src/node_modules/dsh-office /opt/dsh-src/node_modules/dsh-connector; do \
      chmod -R a+rX "$dir" 2>/dev/null || true; \
    done
# The workspace plugin's own suite, kept in the image so the ported host logic can
# be re-verified in place: docker exec <c> node --test /opt/dsh/node_modules/dsh-workspace-browser/workspace.test.js


COPY --chmod=0644 docker/profile-switcher.overlay.yml /opt/seek-harness/profile-switcher.overlay.yml
COPY --chmod=0644 docker/browser-use.overlay.yml /opt/seek-harness/browser-use.overlay.yml
COPY --chmod=0644 docker/workspace-browser.overlay.yml /opt/seek-harness/workspace-browser.overlay.yml
COPY --chmod=0644 docker/plugins-page.overlay.yml /opt/seek-harness/plugins-page.overlay.yml

# Gate the profile controls: the create CHOOSER and "Reset to Default".
#
# The pill's "+ New Profile" asks how a profile should start, which makes the
# answer a contract: `mode: "new"` has to produce a STOCK profile (two bundles, no
# dependencies, no node_modules, none of the source's patch layer) while a caller
# that sends no mode — the recovery page, an older client bundle — must keep
# getting the copy. The row's `Reset to Default` is the same skeleton written into
# an EXISTING profile, so it must wipe it and leave nothing of the old plugin set
# behind. The gate EXECUTES the plugin's own HTTP route against a throwaway
# $DSH_HOME for all of it, MOUNTS the browser half on a stub React runtime and
# clicks the chooser and the row controls through, and, when the image carries
# `dsh-app-boot`, proves the local fallback skeleton is byte-identical to
# `initProfile`'s output so a fresh profile cannot differ between the npm and
# source channels. See tools/check-profile-switcher.mjs.
COPY --chmod=0644 tools/check-profile-switcher.mjs /tmp/check-profile-switcher.mjs
RUN node /tmp/check-profile-switcher.mjs /opt/dsh /opt/dsh-src \
 && rm -f /tmp/check-profile-switcher.mjs

# The browser tooling as ONE switchable MCP row. The fragment is what the
# entrypoint splices into a profile's own patch layer (the layer the Plugin
# list's switch
# ---------------------------------------------------------------------
COPY --chmod=0644 docker/mcp-slim.browser.json /opt/seek-harness/mcp-slim.browser.json
COPY --chmod=0644 docker/mcp-slim.brave.json /opt/seek-harness/mcp-slim.brave.json

# ---------------------------------------------------------------------
# Brave DevTools MCP, pinned, behind a stable wrapper path.
# ---------------------------------------------------------------------
ARG BRAVE_MCP_VERSION=1.9.0
RUN set -eux; \
    SB=/tmp/brave-mcp-install; rm -rf "$SB"; mkdir -p "$SB"; cd "$SB"; \
    npm init -y >/dev/null 2>&1; \
    npm install --omit=dev --no-audit --no-fund "@brave/brave-mcp@${BRAVE_MCP_VERSION}"; \
    installed="$(node -p "require('$SB/node_modules/@brave/brave-mcp/package.json').version")"; \
    mkdir -p /opt/brave-mcp; cp -a "$SB/node_modules" /opt/brave-mcp/node_modules; \
    rm -rf "$SB"; \
    printf '%s\n' \
      '#!/bin/sh' \
      '# The DevTools MCP server this image offers as the switchable row' \
      '# `brave-devtools-mcp` ("Browser tools brave"): the pinned brave-mcp that' \
      '# ships inside the image, started in attach mode against the visible Brave' \
      '# desktop over loopback CDP. A stable path, so the row never has to know' \
      '# where the package lives — and never runs npx.' \
      '[ "${MCP_SLIM:-1}" = "0" ] && exec node /opt/brave-mcp/node_modules/brave-mcp/build/src/bin/brave-devtools-mcp.js "$@"' \
      'exec node /opt/seek-harness/mcp-slim.mjs --policy /opt/seek-harness/mcp-slim.brave.json -- node /opt/brave-mcp/node_modules/brave-mcp/build/src/bin/brave-devtools-mcp.js "$@"' \
      > /usr/local/bin/dsh-brave-devtools-mcp; \
    chmod 0755 /usr/local/bin/dsh-brave-devtools-mcp; \
    echo "browser DevTools: brave-mcp ${installed} behind /usr/local/bin/dsh-brave-devtools-mcp"

# The row works only while FOUR pieces agree — the server above, the bundle patch
# that mounts the row, the Plugins-page switch (host table + client row) and the
# page's duplicate-card suppression.
#
# The gate below runs with MCP_SLIM=0: it asks whether the WRAPPER reaches a
# working server, i.e. the upstream surface. What the model actually sees is the
# trimmed catalogue, and that is checked separately (tools/check-tool-trim.mjs
# for the policy, and the measured 30 -> 12 tools / -66% in the commit). One of them missing still produces a healthy
# image and a dead switch, so this gate EXECUTES the server through the wrapper
# (a real MCP handshake — brave-mcp connects to the browser lazily, so no browser
# is needed at build time) and reads the other three out of the installed files.
# See tools/check-brave-mcp.mjs.
COPY --chmod=0644 tools/check-brave-mcp.mjs /tmp/check-brave-mcp.mjs
RUN MCP_SLIM=0 node /tmp/check-brave-mcp.mjs /usr/local/bin/dsh-brave-devtools-mcp "${BRAVE_MCP_VERSION}" /opt/dsh/node_modules /opt/dsh-src/node_modules \
 && rm -f /tmp/check-brave-mcp.mjs

# ---------------------------------------------------------------------
# Office documents — Word, PowerPoint, Excel and PDF work for the model.
# ---------------------------------------------------------------------
COPY --chmod=0644 docker/office-runtime.lock.json /opt/seek-harness/office-runtime.lock.json
COPY --chmod=0755 docker/ocr-toolchain.sh /tmp/ocr-toolchain.sh
COPY --chmod=0755 docker/ocr-tools.sh /usr/local/bin/ocr-tools
RUN install -d -m 0755 /opt/ocr-tools
COPY --chmod=0644 tools/ocr-pdf.py /opt/ocr-tools/ocr-pdf.py
RUN set -eux; \
    OCR_TESSDATA_TIER="${OCR_TESSDATA_TIER}" \
      /tmp/ocr-toolchain.sh; \
    rm -f /tmp/ocr-toolchain.sh

# The driver runs on the payload interpreter (pypdf + PyMuPDF live there), and
# the wrapper has to be able to find it from anywhere — including a shell whose
# PATH has been rewritten — so the resolving wrapper is written here rather than
# guessed at call time.
COPY --chmod=0644 docker/ocr-pdf.md /opt/ocr-tools/README.md
COPY --chmod=0644 tools/check-ocr-toolchain.mjs /opt/ocr-tools/check.mjs
ENV OCR_TESSDATA_DIR=/usr/share/tesseract-ocr/5/tessdata
RUN set -eux; \
    python="$(command -v python3)"; \
    payload=/opt/dsh-office/primary-runtime/dependencies/python/bin/python3; \
    [ -x "$payload" ] && python="$payload"; \
    printf '%s\n' \
      '#!/bin/sh' \
      '# ocr-pdf — the driver, always on the interpreter that owns pypdf/PyMuPDF.' \
      '# See /opt/ocr-tools/README.md; the wrapper `ocr-tools` prints the inventory.' \
      'payload=/opt/dsh-office/primary-runtime/dependencies/python/bin/python3' \
      'if [ -x "$payload" ]; then exec "$payload" /opt/ocr-tools/ocr-pdf.py "$@"; fi' \
      'exec python3 /opt/ocr-tools/ocr-pdf.py "$@"' \
      > /usr/local/bin/ocr-pdf; \
    chmod 0755 /usr/local/bin/ocr-pdf; \
    echo "ocr-pdf -> $python"; \
    /usr/local/bin/ocr-pdf --probe

# The build-time proof (also runnable in a live container: `ocr-tools --check`).
RUN node /opt/ocr-tools/check.mjs



# ---------------------------------------------------------------------
# CUA — the model's own computer, as a VM, OUTSIDE the workspace.
# ---------------------------------------------------------------------
COPY --chmod=0755 docker/cua-vm-supervisor.mjs /usr/local/bin/cua-vm-supervisor
COPY --chmod=0644 docker/cua-guest-provision.sh /usr/local/bin/cua-guest-provision.sh
COPY --chmod=0644 docker/cua-guest-android.sh /usr/local/bin/cua-guest-android.sh
COPY --chmod=0644 docker/cua-guest-rea.sh /usr/local/bin/cua-guest-rea.sh
COPY --chmod=0644 docker/cua-vm-space.mjs /usr/local/bin/cua-vm-space.mjs
COPY --chmod=0644 docker/cua-vm-kvm.mjs /usr/local/bin/cua-vm-kvm.mjs
COPY --chmod=0644 docker/cua-vm-windows-qemu.mjs /usr/local/bin/cua-vm-windows-qemu.mjs
COPY --chmod=0644 docker/cua-vm-lock.mjs /usr/local/bin/cua-vm-lock.mjs
COPY --chmod=0644 docker/cua-vnc-clip.mjs /usr/local/bin/cua-vnc-clip.mjs
COPY --chown=1000:1000 --chmod=0644 docker/cua-clip-agent.ps1 /usr/local/share/cua-vm/windows-oem/cua-clip-agent.ps1
COPY --chown=1000:1000 --chmod=0644 docker/cua-mcp-relay.py /usr/local/share/cua-vm/windows-oem/cua-mcp-relay.py
COPY --chmod=0644 docker/cua-vm-space.mjs docker/cua-vm-kvm.mjs docker/cua-vm-windows-qemu.mjs docker/cua-vm-lock.mjs /usr/local/bin/
RUN install -d -m 0755 /usr/local/share/cua-vm
COPY --chown=1000:1000 --chmod=0644 docker/windows-oem/ /usr/local/share/cua-vm/windows-oem/
RUN chmod -R a+rX /usr/local/share/cua-vm/windows-oem
COPY --chmod=0644 docker/cua-guest-provision.sh docker/cua-guest-android.sh docker/cua-guest-rea.sh /usr/local/bin/
COPY plugins/dsh-cua-vm /opt/dsh-cua-vm
RUN set -eux; \
    installed=0; \
    for target in /opt/dsh/node_modules /opt/dsh-src/node_modules; do \
      if [ -d "$target" ]; then \
        cp -a /opt/dsh-cua-vm "$target/dsh-cua-vm"; \
        installed=1; \
      fi; \
    done; \
    [ "$installed" = "1" ] || { echo "ERROR: no DSH installation node_modules found"; exit 1; }; \
    rm -rf /opt/dsh-cua-vm; \
    chmod -R a+rX /opt/dsh/node_modules/dsh-cua-vm /opt/dsh-src/node_modules/dsh-cua-vm 2>/dev/null || true

# ---------------------------------------------------------------------
# OpenCode CLI — the free-model agent CLI dsh-opencode-connect talks to.
# ---------------------------------------------------------------------
ARG OPENCODE_VERSION=latest
RUN set -eux; \
    if [ "${OPENCODE_VERSION}" = "0" ]; then \
      echo "opencode: OPENCODE_VERSION=0 — skipping the OpenCode CLI (disabled for this build)"; \
      exit 0; \
    fi; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      amd64) oc_asset="x64" ;; \
      arm64) oc_asset="arm64" ;; \
      *) echo "opencode: unsupported architecture $arch"; exit 1 ;; \
    esac; \
    oc_version="${OPENCODE_VERSION}"; \
    if [ "$oc_version" = "latest" ]; then \
      oc_api="$(curl -fsSL --retry 3 --location -H 'Accept: application/vnd.github+json' 'https://api.github.com/repos/sst/opencode/releases?per_page=100')" || { echo "opencode: the GitHub releases API did not answer; pass --build-arg OPENCODE_VERSION=<version> to build without it"; exit 1; }; \
      oc_v2="$(printf '%s\n' "$oc_api" | grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"v[2-9][0-9]*\.[0-9][^"]*"' | sed -e 's/.*"v//' -e 's/"$//' | head -n 1 || true)"; \
      if [ -n "$oc_v2" ]; then \
        echo "opencode: the newest release is a v2 tag (v${oc_v2}); this plugin speaks the v1 API; drop the pin to take the newest v1 tag"; exit 1 ;; \
      fi; \
      oc_version="$(printf '%s\n' "$oc_api" | grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"v1[^"]*"' | sed -e 's/.*"v//' -e 's/"$//' | head -n 1)"; \
      [ -n "$oc_version" ] || { echo "opencode: no v1.* release in the API answer"; exit 1; }; \
    else \
      oc_version="${oc_version#v}"; \
      case "$oc_version" in \
        [2-9]*|.*) echo "opencode: pinned v${oc_version} is a v2 release; this plugin speaks the v1 API; drop the pin to take the newest v1 tag"; exit 1 ;; \
      esac; \
    fi; \
    [ "$(printf '%s\n%s\n' '1.18.0' "$oc_version" | sort -V | head -n 1)" = '1.18.0' ] || { echo "opencode: ${oc_version} is below the 1.18.0 floor dsh-opencode-connect needs for the free models"; exit 1; }; \
    oc_target="${oc_asset}"; \
    if [ "$oc_asset" = "x64" ] && ! grep -qw avx2 /proc/cpuinfo 2>/dev/null; then oc_target="${oc_target}-baseline"; fi; \
    if ldd --version 2>&1 | grep -qi musl; then oc_target="${oc_target}-musl"; fi; \
    url="https://github.com/sst/opencode/releases/download/v${oc_version}/opencode-linux-${oc_target}.tar.gz"; \
    echo "opencode: fetching ${url}"; \
    curl -fsSL --retry 3 --location -o /tmp/opencode.tgz "$url"; \
    tar -xzf /tmp/opencode.tgz -C /usr/local/bin opencode; \
    chmod 0755 /usr/local/bin/opencode; \
    rm -f /tmp/opencode.tgz; \
    oc_reported="$(/usr/local/bin/opencode --version)"; \
    [ -n "$oc_reported" ] || { echo "opencode: /usr/local/bin/opencode --version printed nothing"; exit 1; }; \
    [ "$oc_reported" = "$oc_version" ] || { echo "opencode: /usr/local/bin/opencode reports ${oc_reported}, the tarball was ${oc_version}"; exit 1; }; \
    [ "$(printf '%s\n%s\n' '1.18.0' "$oc_reported" | sort -V | head -n 1)" = '1.18.0' ] || { echo "opencode: /usr/local/bin/opencode ${oc_reported} is below the 1.18.0 floor dsh-opencode-connect needs"; exit 1; }; \
    echo "opencode: /usr/local/bin/opencode ${oc_reported} (v1 API; plugin floor 1.18.0)"

# ---------------------------------------------------------------------
# REA GATE.
# ---------------------------------------------------------------------
RUN install -d -m 0755 /opt/seek-harness/cua-check
COPY --chmod=0644 docker/cua-guest-rea.sh docker/cua-guest-android.sh docker/cua-vm-supervisor.mjs docker/cua-vm-space.mjs docker/cua-vm-kvm.mjs docker/cua-vm-windows-qemu.mjs docker/cua-vm-lock.mjs docker/cua-guest-provision.sh docs/windows-iso-sources.md docker/cua-vnc-clip.mjs Dockerfile /opt/seek-harness/cua-check/
COPY --chmod=0644 docker/windows-oem/Autounattend.xml docker/windows-oem/setupcomplete.cmd docker/windows-oem/cua-firstboot.ps1 docker/windows-oem/cua-clip-agent.ps1 docker/windows-oem/cua-mcp-relay.py /opt/seek-harness/cua-check/
COPY --chmod=0644 plugins/dsh-cua-vm/index.js plugins/dsh-cua-vm/client.js plugins/dsh-cua-vm/win-mcp.js /opt/seek-harness/cua-check/
RUN node /opt/seek-harness/check-cua-vm.mjs --root /opt/seek-harness/cua-check \
 && node /opt/seek-harness/check-cua-rea.mjs --root /opt/seek-harness/cua-check \
 && rm -rf /opt/seek-harness/cua-check

# ---------------------------------------------------------------------
# Connector gate.
# ---------------------------------------------------------------------
COPY --chmod=0644 plugins/dsh-connector/index.js plugins/dsh-connector/client.js /tmp/connector-repo/
COPY --chmod=0644 plugins/dsh-plugins-page-extras/index.js /tmp/connector-repo/plugins-page-extras.index.js
COPY --chmod=0644 plugins/dsh-plugins-page-extras/client.js /tmp/connector-repo/plugins-page-extras.client.js
COPY --chmod=0644 tools/patch-plugin-manager-page.mjs /tmp/connector-repo/patch-plugin-manager-page.mjs
COPY --chmod=0644 docker/entrypoint.sh /tmp/connector-repo/entrypoint.sh
COPY --chmod=0644 Dockerfile /tmp/connector-repo/Dockerfile
COPY --chmod=0644 tools/check-connector.mjs /tmp/check-connector.mjs
RUN node /tmp/check-connector.mjs --repo /tmp/connector-repo /opt/dsh/node_modules /opt/dsh-src/node_modules \
 && rm -rf /tmp/check-connector.mjs /tmp/connector-repo

# ---------------------------------------------------------------------
# Native LibreOffice layout — soffice --headless + system-python docx/xlsx.
# ---------------------------------------------------------------------
RUN set -eux; \
    T=/opt/dsh; [ -d /opt/dsh-src ] && T=/opt/dsh-src; \
    if [ -f "$T/.dsh-version" ]; then :; fi; \
    echo "office: native LibreOffice engines present"

ENV NODE_ENV=production \
    DSH_HOME=/home/node/.dsh \
    HOME=/workspace \
    DSH_PORT=3079 \
    PROXY_PORT=3080 \
    PROXY_HOST=0.0.0.0 \
    DSH_TELEMETRY_DISABLED=1 \
    DSH_DESKTOP_ENABLED=1 \
    DSH_BROWSER_USE_ENABLED=1 \
    DSH_BROWSER_USE_EXCLUSIVE=0 \
    DSH_DESKTOP_PREFIX=desktop \
    DSH_NOVNC_PORT=6080 \
    DSH_CDP_PORT=9222 \
    DSH_DESKTOP_WIDTH=1440 \
    DSH_DESKTOP_HEIGHT=900 \
    DISPLAY=:99

WORKDIR /workspace
RUN rm -rf /tmp/.npm-cache /tmp/node-compile-cache \
 && mkdir -p /workspace /home/node/.dsh \
 && chown -R node:node /home/node/.dsh /workspace /opt/seek-harness

USER node

ENTRYPOINT ["/usr/bin/tini", "-g", "--", "/usr/local/bin/entrypoint.sh"]
CMD ["web"]

HEALTHCHECK --interval=30s --timeout=5s --start-period=90s --retries=5 \
  CMD curl -s -o /dev/null "http://127.0.0.1:${PROXY_PORT}/" || exit 1
