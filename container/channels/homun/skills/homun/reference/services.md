# Services, the proxy, the edge and the small helper services

## Services and the proxy

A service is a directory `~/claude/.services/<name>/` with an executable `run` that stays in
the foreground (exec the server). Optional `env` (KEY=VALUE lines; `PORT=` for its port) and
`disabled` (marker). The supervisor writes `log` and `pid` there.

```sh
claude-services start|stop|restart <name>
claude-services list
claude-services logs <name> [lines]
claude-services retire|unretire <name>
```

`retire` is how a service goes away for good: it stops it, moves the directory to
`.services/.retired/<name>-<date>` (saving the registry info there), removes the registry entry and
any proxy route and regenerates the proxy config. Moving the directory by hand leaves the registry
entry behind and the Auditor reports it as registered but missing. `unretire` restores the newest
copy (minus `disabled`, entry included) without starting it.

Rules: bind `127.0.0.1` only; work under a path prefix (relative links, no `/...` URLs); name
services by function. The bundled `proxy` (Caddy, `127.0.0.1:8080`) serves every running
service that has a `PORT` at `http://127.0.0.1:8080/<name>/`. It needs HTTP basic auth
(`claude-services proxy-password [user]`, private LAN only) and answers 403 until that is set.
Port 8080 is relayed to the host by default. Services started on boot only by the manager's
container. Never touch another role's state under `.services/`.

The edge exists only when the host config sets `edge.domain` (home-manager option `edgeDomain`; the container gets it as `NEOMOON_EDGE_DOMAIN`; alternatively, or until it arrives, the first line of the per-host file `~/claude/.services/edge/domain`, which the send service reads at start): with neither set every edge command refuses and the manager's guide leaves the edge out. The share hosts are file.share.<domain>, page.share.<domain> and test.<domain>.

To make a whole local app public on the internet (one that authenticates its own users), run
`claude-services edge site add <name> <port>|<service> [auth]`: it is served over TLS at
`https://<name>.<share suffix>/` through the edge tunnel, with no change on the relay box;
`auth` adds basic auth in front (password in `~/claude/.services/edge/sites/<name>.password`).
`edge site list` and `edge site del <name>` show and remove them.

Share hits: the edge logs every request to the page host and the sites (not the test host) as JSON
in `~/claude/.services/edge/access.log` (10 MiB files, 5 kept, 30 days). Never logged: the query
string, Cookie, Authorization, Referer, X-Forwarded-For, response headers, TLS details; the
address is only Caddy's 4-byte hash, so it is a visitor key and not an address (short enough to
guess back for a known address, so the log stays private, mode 600). Every 5 minutes the edge
runs `claude-edge stats collect`: per day, host and page, hits (successful GETs of the page, not
its assets), visitors (distinct address hash plus browser, bots left out; bots are UA with
bot, crawl or spider) and bots go into `edge/hits.sqlite` (`share_hits`), read by Grafana's
Cockpit / "Shares: hits" dashboard (`graphs` service, datasource `shares`). `claude-edge stats [days]`
prints the same in a terminal. The tunnel passes raw TLS, so Caddy sees every request from
127.0.0.1 and visitors would all be one: the relay box must send a PROXY protocol header (v1 or
v2) on the connection it forwards, and `edge/proxy-protocol` (an empty file) must exist so Caddy
reads it (only loopback may send one; a connection without the header is then refused), then
restart the edge service.

The `discordstats` service (no port) writes `~/claude/.services/discordstats/discord.sqlite` every
minute from `discord-cleanroom/audit.jsonl` (event, time and the author as a keyed hash, key in `discord.key`, for unique visitors per day) and the "cleanroom: done" lines of
`ping-groups/log` (outcome, chime or mention, took, since the message; no text, drafts or ids). Rows
are keyed by their own timestamp and only added, so re-reads, rotation and truncation lose or double
nothing. It feeds Cockpit / "Discord" (datasource `discord`: outcomes and unique visitors per day, p50 and p95 of the
time taken, chime against mention). Cockpit / "Events" reads the `events` table of `usage.sqlite`
(rate per hour by source and kind, and by scheduler alarm). `python3
~/claude/.services/discordstats/collect.py once` runs one pass.

## Build logs, build progress and the model check

Project flakes the manager makes source `container/buildlog/cargo-wrap.sh` in their devShell (it defines `cargo` and `go` and, in bash, exports them with their helpers, so `just` and `bash -c` get them too; no `export -f` needed): `cargo build|run|test|check|clippy` then, inside a container only (the user's host shell runs plain cargo), logs to `~/claude/.services/buildlog/<project>/` (20 newest, `latest.json`), and the `buildlog` service sends the manager a `build-failed` alarm for a new failure.

**Build progress.** The same wrapper runs cargo with `--message-format=json-render-diagnostics` (unless the command line has its own `--message-format`) through `container/homun_buildprog.py filter`: the terminal keeps cargo's text, with a progress line of its own on stderr (`[####------] 12/80 serde eta 0:45`), and every build keeps one record `~/claude/.services/buildlog/progress/<id>.json` and the `build.progress` event (src `build`, key the id): `{id, tool, cmd, cwd, total, done, current, eta_s, first_error, state running|done|failed}` plus pid, pgid, where, log, updated. cargo's total is the packages of `cargo metadata`, done the packages with a `compiler-artifact`; the ETA is the stored per-crate times of the last successful run of the same command in the same cwd (`buildlog/history.json`). `filter go` reads `go build -v` (a bare import path is a package; total the non-std packages of `go list -deps`, an upper bound; the `go` function of `container/buildlog/cargo-wrap.sh` pipes `go build|test|install` through it, adding `-v` when absent, so project devShells that source that file get the row; other go subcommands run plain). A build without a total (cargo test) still sends done/current and its Bench row gets a bar whose block moves with each step; the row's line carries the ETA. `homun_buildprog.py filter nix` reads `nix --log-format internal-json` (Builds and CopyPaths activity counts) for a nix wrapper to pipe through (no nix wrapper is in this repository). Each build is also a `build-<id>` task; the Bench row under the agent that started it comes from that task (the `heavy` service sets its `owner` and answers `x`; `apps/claude-board-heavy.el`), not from the progress file, and the phone glance carries its line. The file stays for the event log, the stage feed and `neomoon-task audit`. An old homund without `events` only means no event: the record file is the source of truth.

**Model check.** `bin/claude-models [--changed]` lists the models the Anthropic API offers (`/v1/models`, with the haiku service's key file, no other credential) and prints one line for a new model with no usage-db price row and for a pinned model ID in the repository that is no longer offered. The morning digest runs it with `--changed` and adds a `## Models` section only when the line differs from the last one (state `digest/models.json`). Price rows of older models stay: old usage samples need them.

## Quick questions in Neomoon

`neomoon-ask` (`container/emacs/neomoon-ask.el`) asks one throwaway question outside every session through the `ask` service of the manager's container (`container/services/ask/`, Unix socket `sock`, POST `{question, model}`, at most 3 at once): `claude -p --model sonnet` (`neomoon-ask-model`) run in `~/claude` (so with its CLAUDE.md and memory, no session history), one allowed tool (`container/neomoon-ask-search`, a read-only fixed-string search of the Manager's past chat, user and assistant text), no hooks, `NEOMOON_ASK=1` (`is-role.sh`, the usage and follow hooks skip it), `--no-session-persistence`, a timeout (`neomoon-ask-timeout`, 90 s), async. Keys: `C-c a` in the transcript and compose, `gb` in the transcript's evil states, `A` in the Neomoon menu, the phone's "Ask a quick question" pill. One mode, no prefix. The answer lands in `*neomoon-ask*` (Markdown as the transcript, newest first, five kept, spinner while waiting, errors and timeouts said in place), shown without focus in the stage region; on the phone full screen with Back. The phone's question runs in the daemon through the gateway entries `aside start` and `aside get`. Never use it for work that must reach the session.

## Renewing the manager's Claude sign-in

Sign in (`I` in the Neomoon menu's Ops, and in the phone's transcript menu; `claude-signin`,
`container/emacs/claude-signin.el`) renews the manager's Claude Code sign-in with no terminal.
Neomoon's container cannot sign in (its `~/.claude` is read-only, the credentials masked), so
the `signin` service in the manager's container (`container/services/signin/broker.py`) runs
`claude auth login` under a pty behind the Unix socket `~/claude/.services/signin/sock`. The
`*homun-signin*` buffer shows the sign-in page as a link button (only a claude.ai or anthropic.com
https address), then a secret Code pill: Paste puts in the code the page shows (on the phone,
Type code opens its text window instead), and the buffer reports Signed in or the CLI's failure
line. The desktop's daemon talks to the socket itself; the phone POSTs each step as the
gateway's `signin` action (Approve devices only) straight from memory, never through the outbox,
and the gateway forwards it to the socket. The code never touches a file, a process's arguments,
a log, the bus or the transcript; the CLI's output is data, and only its state, URL and one
cleaned line leave the service. Whoever starts a login gets a nonce that code and cancel must
carry (the daemon and the gateway each keep their own), so another container can end a login by
starting its own but never type into it; the socket cannot tell containers apart (same uid,
shared `~/claude`). A sign-in left
open is killed after 15 minutes. The doctor row `signin.expiry` (Roles) reads
`~/claude/.services/signin/status.json` (`loginExpiresAt` from `claude auth status`, refreshed
every 30 min and after a sign-in) and warns when under a day is left. Never run a sign-in for the
user: they approve it in their browser.

## The local model (`neomoon-ask-local`)

When the host declares `programs.neomoon.localModel` (host config key `local_model`, docs/operating.md), a model served on the host is a backend any role or job can ask, at no usage cost: `/opt/homun/cmd/neomoon-ask-local [--system T] [--max-tokens N] [--timeout S] [--gpu-wait S] [--json] [PROMPT]` (prompt as the argument or on stdin; plain text out, the reply object with `--json`). It reaches the server through a relay from the host on the container's own `127.0.0.1:<port>`. Exit codes, each refusal one line on stderr: 3 not declared, switched off (the Settings row "Local model" writes `.services/local-model/off`) or key file unreadable; 4 gaming (`locks/gaming` or `game.running`); 5 the GPU is busy (`locks/gpu.lock` not free within `--gpu-wait`, default 30 s; the command holds the lock for its request, so never call it from inside a `flock` of that lock); 6 unreachable, timed out (`--timeout`, default 120 s) or an error answer. Treat 3 to 6 as "no local model now": fall back or skip, never retry in a loop. The answer is a smaller model's: use it for drafts, summaries and triage, not for decisions. The doctor row `neomoon.local-model` shows whether the server answers. The board shows it as one row (up/down, idle/busy with the asking role, model, tok/s) fed by the `local-model` service (`neomoon-ask-local --status`, `.services/local-model/status.json`); no row while it is undeclared or off.

## Quick Haiku calls (the `haiku` service)

Neomoon's quick model calls (`C-.`: embark with an AI section, `neomoon-at-point.el`) go through `neomoon-haiku-request`
(`container/emacs/neomoon-haiku.el`) to the `haiku` service in the manager's container
(`container/services/haiku/serve.py`), which asks through Claude Code (`claude -p`) with that
container's own sign-in, the same one the sessions use; Neomoon's container has none. The
service listens on the Unix socket `~/claude/.services/haiku/sock` (HTTP, no port) and answers
one request:

```sh
curl -s --unix-socket ~/claude/.services/haiku/sock http://haiku/ \
  -d '{"kind":"explain","system":"One sentence.","prompt":"What is a socket?","max_tokens":60}'
# {"text": "...", "latency_ms": 640}     or     {"error": "one line"} with a 4xx/5xx status
```

`kind` is `actions`, `complete` or `explain`; `system` and `max_tokens` (1 to 400, the default)
are optional; the body is at most 8 KB; any other field, method or path is refused. The model is
fixed (`claude-haiku-5-5`) and the cap is 30 requests a minute (`HAIKU_RATE` in the service's `env`).
Each request gets a Claude Code process of its own, so none sees another's text: `HAIKU_POOL`
(default 1, about 210 MB each) processes wait started ahead, one answers and ends, and its
replacement starts at once; a waiting one is replaced after 30 minutes. They have no tools, no
customizations and no stored session, and get the request on stdin (`system` leads the user turn
as an `<instructions>` block). A typical `C-.` request takes about 1.5 s. The model thinks first
and Claude Code caps thinking and answer together at 1000 tokens, so `max_tokens` is not exact
here; an answer cut at that cap comes back as far as it got, and one that takes over 20 s
(`HAIKU_TIMEOUT`) is a 504. Its log (`claude-services logs haiku`) has one line per request (kind,
bytes, status, milliseconds, `cli` or `api`), never a prompt or an answer. Every container that
sees `~/claude` can ask, so use it only for short suggestions shown to the user; it spends the
subscription's usage. The Messages API with the key file `~/.config/anthropic/api.key` is only a
fallback: tried when Claude Code failed (not after a timeout), the file is there and the API has
not refused that very key (a refused key is sent again only once the file changed); the key goes
only into the `x-api-key` header. The desktop's daemon talks to the socket itself, async; a paired device POSTs the
gateway's `haiku` action (args `kind`, `system`, `prompt`, `max_tokens`; any device that is not
read-only, 20 a minute per device), which the gateway forwards to the same socket. Without the
socket (or, on a device, the gateway) the callers stay quiet: `C-.` is plain `embark-act`, the
style finds nothing. `neomoon-haiku-last-latency` holds the seconds of the last call, end to end.
"Claude Code gave an error 401" means the manager's sign-in ended: the user renews it (Sign in, `I`
in the Neomoon menu); "Claude Code cannot be started here" that `claude` is not on the service's PATH.

## The LAN binary cache (the `cache` service)

`container/services/cache/` (shipped like `proxy`) runs harmonia on `127.0.0.1:5000`, serving
`/nix/store` as a Nix binary cache signed with `~/claude/.services/cache/secret.key`. The pair
(`nix-store --generate-binary-cache-key neomoon-lan-1`) is made on the first start; the secret is mode
0600 and is never printed or logged, `public.key` is what hosts trust. The proxy exposes it at
`http://<host>:8080/cache/` behind its basic auth (`handle_path` strips the prefix);
`curl http://127.0.0.1:5000/nix-cache-info` is the local check. Serving copies nothing: the cost is
the closures `neom release` builds in its step 8. Start it with `claude-services start cache`.

`neom release` step 8, "warm cache", runs after the CI wait, never fails the release and is
idempotent: it builds Neomoon's `neom-follow` and `deps` and each dotfiles host's
`homeConfigurations.<host>.activationPackage`, with GC roots in
`~/claude/.services/cache/roots/<name>` (the current release only: a name built again replaces its
root). Below 100 GB free on the store's disk it builds nothing and alarms the manager
(`cache-skipped`); a failed build is `cache-warm-failed`. `dry-run` lists it.

Host side (the user applies it in the dotfiles; agents do not edit them), in the host's nix settings:

```nix
nix.settings = {
  extra-substituters = [ "http://<lan-host>:8080/cache" ];
  extra-trusted-public-keys = [ "neomoon-lan-1:<public.key, after the colon>" ];
  netrc-file = "~/.config/nix/netrc";
  fallback = true;
  connect-timeout = 3;
};
```

and `~/.config/nix/netrc` (mode 0600, by hand): `machine <lan-host> login claude password <proxy
password>`. A user-level substituter needs the user in `trusted-users` (or the system's
`trusted-substituters`): check `nix show-config | grep trusted`. `fallback` and the short timeout let
a host off the LAN carry on without it.
