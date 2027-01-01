# dsh-connector — GitHub, Cloudflare and Gitea for the model

The connector as a **built-in bundle**: six `connector_*` agent tools, the
`/api/connector` Host routes, one `tool:connector` system-prompt section, and one
sidebar page (`Connector`, order 21 — directly under **Personal VM (CUA)** at 20).

This package is the `@local/connector` plugin from the source checkout, renamed
and installed by the image. The rename is functional, not cosmetic: the loader
mounts a patch row by **package specifier**, every built-in bundle in this image
is a bare package name, and `@local/...` is not a name any installation can
resolve.

## What the row gives the model

| Tool | Purpose |
|---|---|
| `connector_status` | which providers/aliases resolve, whether the token is LIVE or EXPIRED, and the reference NAMES only (`liveness:false` / `rateLimit:false` skip the probes) |
| `connector_repos_list` | repositories the alias can see |
| `connector_repo_actions` | issues, PRs, labels, assignees, branches, tags, workflow runs, `pr_merge` |
| `connector_file` | read a tree, read a file, commit one whole-text file (`sha` replaces, absent creates) |
| `connector_cloudflare` | zones, DNS, WAF, Access, analytics, DDoS, botnet feed |
| `connector_push` | push existing local commits from a clean workspace git directory to GitHub/Gitea; Cloudflare Pages deploys run `wrangler deploy` (`dryRun:false`). Use `put_file` for single-file commits. |

`READ ✓` calls are unrestricted; every `WRITE ⚠` is approval-gated. A write is
pre-flighted with one cheap identity call, so a dead token is refused *before*
the request (HTTP 401, "no write was attempted") instead of surfacing later as a
provider 401.

The GitHub device flow asks for `repo workflow offline_access` by default
(`githubRequestedScopes`); a login that grants neither `repo` nor `workflow` still
succeeds but yields an identity-only token, so the panel prints the granted scopes
and warns when `repo` is missing. A push the git transport refuses for want of
Contents write is classified as `CONNECTOR_PUSH_FORBIDDEN` (HTTP 403,
authenticated-but-not-allowed) and names the OAuth App permission screens, never
re-labelled as a dead token.

## Automatic renewal

An OAuth access token expires; the host renews it without asking the user.

| Fact | Detail |
|---|---|
| Status self-heals | `connector_status` renews an expired GitHub/Gitea login (and one inside the margin) through the same single refresh a 401 would spend, then re-probes. A row that just rotated says `renewed: true`. Cloudflare publishes no identity probe, so its status row reports `unknown` and renewal there stays reactive (the first 401). |
| Push preflight | `connector_push` renews *before* git runs, so a push never pays a 401 first. |
| Proactive margin | 5 minutes: a token whose recorded expiry is inside `REFRESH_LEEWAY_MS` is renewed by the next status/preflight instead of by the request that would have failed. |
| GitHub | `offline_access` makes GitHub issue an expiring access token **plus** a refresh token even when the OAuth App has not enabled expiring tokens. Both lifetimes come from GitHub's own answer (`expires_in`, `refresh_token_expires_in`); the documented six-month refresh lifetime is only a default. |
| Gitea | 1-hour access token, ~30-day refresh token (`730 * 60 * 60`, i.e. 730 **hours** — Gitea publishes no refresh lifetime, so this is a ledger default). The client secret is OPTIONAL: a public OAuth2 application refreshes with `client_id` alone. |
| Transient failures | A 5xx, a 429, a network error, `invalid_client`/`unauthorized_client` or a missing `access_token` keeps BOTH references and surfaces `CONNECTOR_REFRESH_UNAVAILABLE` (HTTP 424). Retry is the fix. |
| Terminal refusal | Only `invalid_grant`/`bad_refresh_token`/`expired_token` (or a bare 400) clears the pair and asks for Login. |
| Proactive safety | A pre-emptive renewal runs while the access token still authenticates. If the provider refuses THAT attempt (`refresh_refused_proactive`), the access token is left in place and only the ledger is marked; clearing both references is reserved for a real 401. A transient failure also stamps a 30-second cooldown so repeated status polls cannot hammer an endpoint that is already rate-limiting. |
| Ledger | Renewal deadlines live in `refreshDeadlines`, in memory only. Nothing derived from a token is persisted; a restart starts with no deadlines and falls back to the reactive 401-then-refresh path, which is unchanged. |

`connector_status` also reports `row.refresh`: `available` (a refresh reference
resolves **and** the provider's public client id is configured — a rejected
prerequisite carries a short `reason` such as `no GitHub device-flow client id
configured`), `accessExpiresAt` / `refreshExpiresAt` / `lastRefreshedAt` when
known, and `lastOutcome` / `lastFailure`. The tool line ends with
`· auto-renew ready` or `· auto-renew unavailable`. `liveness:false` still makes
no request and no write.

**No secret is ever in this package.** Configuration carries credential
*reference names* (`GITHUB_TOKEN`), never values: DSH resolves a reference per
call, and the value is handed to one request's `Authorization` header. It is never
returned, logged, displayed, measured or masked — a mask is still an oracle.

## Installed as a built-in (not a marketplace plugin)

`plugins/dsh-connector/` is copied into **both** installation roots at build time
(`/opt/dsh/node_modules/dsh-connector` and `/opt/dsh-src/node_modules/dsh-connector`)
and declared in each installation's own `package.json`, exactly like
`dsh-cua-vm` and `dsh-office`. That is why it can be mounted by bare name from ANY
profile, and why it appears **once**, in the top section of the Plugins page next
to "Personal VM (CUA)" — never under "Installed plugins" and never in the market
(`tools/patch-plugin-manager-page.mjs` keeps it out of the page's own list).

Selection — the half that composes the row — lives in `dsh.profile.bundles` and
is seeded once per home by `docker/entrypoint.sh:seed_connector_bundle`. A home
the pre-rename image seeded with `"@local/connector": "link:…/plugin/connector"` is
repaired on boot: only a `link:` whose path suffix is `/plugin/connector` is
dropped, so a user's own pin (any other spec or path) is left alone.

## Switches

| Variable | Effect |
|---|---|
| `DSH_CONNECTOR=0` | the patch row is `disabled:` — no connector tools, routes or prompt section |
| `CONNECTOR_WORKSPACE_ROOT` | the only tree `connector_push` may read (default `/workspace`) |

Switching the row off in the Plugins page releases the tools, the routes and the
prompt section from the next request. Nothing stored is touched: no credential is
read, moved, or deleted.

## Wiring

| Piece | Where |
|---|---|
| bundle patch (`id: connector`, `name: dsh-connector`) | `cordis.patch.yml` |
| host half (tools, routes, prompt) | `index.js`, `lib/` |
| client half (sidebar row + page) | `client.js` — loader id `dsh-connector` |
| Plugins-page switch | `plugins/dsh-plugins-page-extras` (`{ id: 'connector', bundle: 'dsh-connector' }`) |
| boot selection + migration | `docker/entrypoint.sh` (`seed_connector_bundle`, `drop_connector_profile_link`) |
| build gate | `tools/check-connector.mjs` |

## Following builds

`connector_repo_actions` grew read verbs so a failing workflow can be diagnosed
without shell access (private repos included — everything goes through the
resolved token):

* `actions_logs` without `runId` lists runs and accepts `workflow` (run name/id),
  `status` and `since` filters; with `runId` it returns one log tail, narrowed by
  `jobId` and trimmed to the last `tail` lines. `run_dispatch` accepts a workflow
  file name (for example `ci.yml`) or id, and its `inputs` values are strings
  (use `"true"` / `"false"` for boolean workflow inputs).
* `run_get` returns a run's header plus its jobs (id/name/status/conclusion), and
  that job's steps when `jobId` is given — enough to name the failing step.
* `run_watch` polls a run until it reaches a terminal state (bounded by `waitMs`,
  default 10 min) and reports every status transition, then the failing job's log
  tail when the conclusion is `failure`.
* Failed logs carry `anchor:` hints from `lib/anchors.js`: the failing Dockerfile
  line, a moved `--expect-base` sha, or the plugin-manager slot declaration — the
  three anchors that have broken builds in this repo.
* `run_dispatch` accepts `cancelSiblings: true` to cancel only pre-existing
  in-flight runs of the same workflow after dispatching the new run; the new run
  is never cancelled, so a push-triggered run cannot race a dispatch for `:latest`.

`connector_push` pushes existing local commits from a clean workspace git directory;
uncommitted working-tree changes are not included. For a Cloudflare Pages project,
no git working tree is required: `dryRun:true` returns a `wrangler deploy` plan and
`dryRun:false` runs `wrangler deploy`. Use `connector_file put_file` for single-file commits.
