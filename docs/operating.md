# Operating Neomoon

Commands run on the host to run and inspect Neomoon: the doctor, roles, session mode,
configuration, transcript renderers, mounts and ports, `neom report`. Custom roles are in
[`docs/custom-roles.md`](custom-roles.md), the host terminal in [`docs/host-term.md`](host-term.md), the host signer of permission
requests (`neom sign`) in [`docs/ask-sign.md`](ask-sign.md),
updates, the host service and live code in [`docs/updates.md`](updates.md).

## Operating it

Run these on the host. Destructive verbs (`container stop|restart`,
`mount del`, `port del`) refuse while work is running (`claude-busy` in the Manager's container or a held deploy lock)
unless `force` is added. `mechanic stop|restart`, `role stop|restart <key>` and `<key> stop|restart` read only that
role's own container (its `claude-busy`, no deploy locks); `editor stop|restart` and `container restart only editor` (`only editor-a` or `only editor-b`: one container) never refuse. Do not add `force`
without the user's say-so.

| Task                                                       | Command                                       |
| ---------------------------------------------------------- | --------------------------------------------- |
| Start or check the manager's container                     | `neom container start`, `neom container show` |
| Recreate containers after a change of image or plan        | `neom container restart`                      |
| Attach this terminal to Claude Code (the way in if broken) | `neom session attach`                         |
| A shell in the manager's container                         | `neom shell`                                  |
| Print one role's container plan as plain lines, to diff    | `neom container plan [<role>]`                |
| Live container code: state, on, off, back to a rev         | `neom live show\|on\|off\|to <rev>`           |
| Check the health of every container, service and component | `neom doctor [json]`                          |
| Print the launcher's commit and date, and whether it is the published one | `neom version` (`neom --version`, `-V`) |

## Version

`neom version` (also `neom --version` and `-V`) prints the launcher checkout's commit (12
characters) and date, then `matches the pin` when it is the commit the host follows
(`lib/pin.nu`), `pin is <rev>` when it is not, so a stale host copy shows, or `pin unknown` where
no pin file exists, as inside a container. It works on the host and in a container.

## Doctor

`neom doctor` prints one check per container, host fact, service and component, grouped by area
(Containers, Host, Services, Neomoon, Roles, Data): a status (`ok`, `warn`, `fail`, `unknown`),
the key facts and, when it is not ok, one line of what to do. It exits 1 when a check fails;
`neom doctor json` prints the same as one object. The checks are `container/homun-doctor`, so the
same list is `homun-doctor` inside a container and Neomoon tool `doctor_get`. Neomoon's
page (D in its menu, the tab `doctor` of the stage region) draws only the role rows: the manager's
channel, the mechanic and every broker session; RET on a row opens its log, a held Restart on a
session's row asks the host to restart it, and the mechanic's row always has one that recreates the
mechanic's container (a `side` request of the host service, so the mechanic is not needed for it).
Each row also says whether Neomoon follows that session's transcript (the file, how long ago it
was written, whether a buffer watches it and has read it all; from the daemon's `doctor probe`). A
section of the script that throws is one failing `doctor.<section>` row, never an empty answer. What only the host can see (the
containers' state, image and restarts, the service itself, the units, the disks) is written by the
host service to `~/claude/.services/host/status.json` at every supervise tick; without that file
those rows read `unknown`. Start troubleshooting here.

## The containers' Wayland socket

A container with a display (the editor's, and a role whose manifest says `wayland = true`) mounts
the directory `$XDG_RUNTIME_DIR/claude-wayland.d` at `/run/claude-wayland.d`, read-only (a client
connects through a read-only mount; nothing in a container can put a socket of its own there), and
draws on `wayland-0` in it. That socket is never the compositor's own: a client of the compositor's socket
may bind the virtual pointer and keyboard, screen copy, input method and the other privileged
protocols, so any program in the container could make input on the desktop (hold Allow on a host
prompt) and read the screen. Instead the user unit `neomoon-wayland` (written and started by the
launcher at each launch, `lib/wayland.nu`; the helper is `core/neomoon-wayland`, from the flake's
`deps` or the module's packages) asks the compositor to listen there as a security context
(`wp_security_context_v1`, sandbox engine `podman`, app id `neomoon`). The compositor then treats
every client that connects as sandboxed and hides those protocols from it; niri and sway do.

- The unit holds the context open for as long as it runs and restarts itself when the compositor
  went away, so a compositor that comes back under the same socket name needs no launch. A launch
  from another login rewrites the unit for that session's socket. The socket is replaced inside the
  mounted directory, so running containers see the new one without a recreate; `neom emacs` still
  recreates the editor's container when its mount is stale (the runtime directory was recreated).
- It fails closed: a compositor without `wp_security_context_manager_v1` (the helper exits 3 and
  the unit stays down), a missing helper or a unit that does not come up leave **no** socket, and
  the launch logs why. The containers then have no display; `neom editor tty` and the phone still
  work.
- `wayland_unfiltered: true` in the host config (the module's `waylandUnfiltered`) is the opt-out:
  the compositor's own socket is hard-linked there, as before. Only for a compositor without the
  protocol, and never together with a host prompt that confirms by pointer or key.
- The doctor row `neomoon.render` (host only) warns when the compositor (found by name in `/proc`) draws in software: swrast/llvmpipe/softpipe in its memory maps, or LLVM loaded and no `/dev/dri` fd. It names the GPU driver, the distro, whether the binary is from `/nix/store` and the fix, and offers `neom report`; nothing is filed on its own.
- The doctor row `neomoon.wayland` lists the globals behind the socket from inside a container
  (`container/wayland-globals`, registry only): `ok` when none of the virtual pointer, virtual
  keyboard, screen copy, input method, security context and session lock managers nor the layer
  shell is there, `fail` when one is,
  `warn` under the opt-out or without a socket. By hand, in a container:
  `nix shell nixpkgs#wayland-utils -c wayland-info | grep -c virtual` prints 0.
- A client that connected before the socket was filtered keeps what it had: recreate the containers
  once after the change (`neom container restart with editor`).

## Allowing a permission request from the desktop

A permission request of the manager's session can be allowed in a popup on the host instead of
at the terminal prompt ([`docs/ask-sign.md`](ask-sign.md) has the threat model and the details):

- Two user units on the host: `neomoon-ask` (askd, the verifier the permission hook asks) and
  `neomoon-sign` (the popup, `neom sign watch`, in the graphical session). Off by default:
  `programs.neomoon.allow = true` in the home-manager module installs them and sets the host
  config key `allow`; without the module, `neom host systemd add allow` (`del allow`, `show
allow`) and `"allow": true` in the host config.
- The manager's container gets askd's socket directory at `/run/neomoon` and askd's state at
  `/run/neomoon/ask`, both read-only. A container made before this needs one `neom container
restart`.
- It fails closed. Without askd, the signer or the mounts nothing changes: the terminal prompt
  allows, Emacs and the phone can deny. The signer refuses (exit 4, the unit stays down) while a
  container could make input on the desktop, see the section above.
- The hook waits 60 s (`APPROVE_TIMEOUT`), and the ask and its popup live exactly as long.
- The doctor row `neomoon.allow` ("Allow verifier") checks it from inside the manager's
  container: `ok` when askd answers and its verdicts are read-only there, `fail` when the
  verdicts are writable (a read-write mount over them makes the hook refuse every allow, without
  a word anywhere else) or are not the launcher's read-only mount at its own path, `warn` when askd does not answer or the mounts are missing. Without
  the host config key `allow` it reads `off` (`unknown`) instead of warning.

## Roles

Built-in roles are neutral role words, one table each in `roles/roles.toml` (described in
`manager/ROLES.md`; `container/roles.json` is built from it with
`bin/claude-roles build`, never edited by hand): `manager`, `mechanic`, `digest`, `auditor`, `coach`, and the planned
`intake`. `neom role show` lists them. A manifest also says what the role's
container is built from (`seat`, `session`, `access`, `health`, `restart`; the fields are described
at the top of `lib/roles.nu`): the launcher and the host supervisor read every container from
there. The mechanic has its own container (`claude-mechanic`,
`neom mechanic start|stop|restart|attach|show|enable|disable`, or `neom role <verb> mechanic`).
The default preset is not a role; its container has `neom editor start|stop|restart|attach|tty|show`.
Neomacs slot b has a container of its own beside it, `claude-emacs-b` (`neom container plan editor-b`; the
same mounts, Wayland and notify, `NEOMOON_SLOT=b`, and only the `claude-neomacs-b` service): `neom editor
start|stop|restart|show` and `container restart only editor` cover both, and it is not created while the
`claude-neomacs-b` service has its `disabled` marker (it follows slot a's, set by slot a's container at its start).
After changing a manifest or the plan code, compare `neom container plan <role>` before and
after: a changed plan recreates that container at the next restart.

One launcher starts every role's session: `container/start.sh`, which names no role. What
differs between roles is in the manifest and read inside the container from the registry
(`container/role-manifest.sh`): `session` (plate name, model, settings, identity, first prompt,
relay, rotation, recycle, boot record), `wake` (the channel plugin and the watcher script) and
two `access` fields, `services` (this container runs the service supervisor) and `update` (its
exit 75 asks for a recreate). A role without those fields starts as a safe worker: its key as
its name, its guide from `container/<key>/` if there is one, no services, no update rights, no
wake channel, no `access` beyond `~/claude` and its own state, its own workspace `~/claude/<key>`,
and a first prompt that says to wait. Exactly one role is primary: the one `roles/roles.toml`
marks `primary = true` (`bin/claude-roles build` and `roles load` check it, and the doctor row
`roles.primary` fails on none or two); a host-local file cannot change that. A role whose
`seat` is `{"kind": "pane", "in": "<role>"}` has no container: `neom role attach <key>` starts
its session with the same launcher inside the container of the role it names (no built-in
role uses one now). Hooks that belong to the session Neomoon opens on ask
`container/is-role.sh primary`, never a role key. After editing a manifest run
`bin/claude-roles build`; the change applies at that role's next start.

## Session mode (experimental)

A role's session runs as `terminal` (the default: Claude Code's own interface in its tab) or
`headless` (`claude -p` on stream-json behind `container/session-broker`; Neomoon shows the
transcript with the turn in progress, the tab a read-only view of the stream). The mode is the
first line of `~/claude/.services/<key>/session-mode`, else `session.mode` of the role's
host-local file, else of its manifest.

```nu
neom role mode <key>             # the mode asked for and the one running
neom role mode <key> headless    # flip live: the same session resumes behind the broker
neom role mode <key> terminal    # and back: the same session in Claude Code's interface
```

A flip needs no recreate: the role's `start.sh` ends its claude and resumes the same session id
in the other mode within a few seconds (the turn in progress is interrupted). A container
started before its `start.sh` knew the modes needs one restart first (`neom role restart <key>`,
for the manager `neom container restart only manager`); `neom role mode <key>` then prints
the running mode instead of `unknown`. If a headless session will not start, flip back to
`terminal`; if the container itself is down, set the file and start it:
`"terminal\n" | save -f ~/claude/.services/<key>/session-mode`. The stream, the turn index, the
task list and the broker's log are in `~/claude/.services/<key>/stream/`. Details: the skill's `reference/bus.md`.

To reach a headless role: `session-view <key>` (its tab shows it). RET sends a line as the
user's words, C-g interrupts the turn, C-d on an empty line leaves, and ESC c
switches the role back to `terminal` (the container restarts). A bare ^C is ignored. The
Neomoon's compose buffer sends to a headless role, the Manager included, through its stream
FIFO. The first prompt goes only to a new session, never on a resume.

## Neomoon's configuration

Neomoon's Emacs is built by `container/emacs/flake.nix` in one of two flavours, chosen by
the host config key `neomoon.config`, the directory of the user's own Emacs configuration (the old
key `cockpit.config` is still read; `neomoon` wins when both are set):

| `neomoon.config`                           | Neomoon is                                                                                    |
| ------------------------------------------ | --------------------------------------------------------------------------------------------- |
| unset                                      | plain: stock Emacs with `container/emacs/init.el`; an Emacs installed before this key is kept |
| a Doom directory (`init.el` with `(doom!`) | a Doom build of that directory, with Neomoon loaded from its `local.el` slot                  |
| another directory                          | plain, with that directory's `init.el` loaded last                                            |

```json
{ "neomoon": { "config": "/home/me/.config/doom" } }
```

Neomoon in Neomacs (below) never loads a Doom `init.el`: for a Doom directory its `claude-neomacs`
service uses `<config>/neomoon/init.el` (else `<config>/cockpit/init.el`, its old name) as the plain
configuration when that file exists, else none; for another directory it loads that `init.el` as
the GNU daemon does. The GNU daemon needs no such split, since a Doom directory selects the Doom
build there.

`"neomoon": {"neomacs": true}` runs Neomoon in Neomacs too: the shipped `claude-neomacs`
service (disabled otherwise) builds Neomacs and Mesa into its directory on its first start (long),
then `neom editor use a` points the entry points at it. A host's own `claude-neomacs` directory
is left alone. Features of services a host lacks are hidden or inert (`neomoon-has` in
`container/emacs/neomoon-host.el`: `ntfy` push without a topic goes to a desktop notification,
`phone` glance without a paired device, `mechanic` menu and compose entries without one).

The directory is mounted read-only into `claude-emacs` and `claude-emacs-b` at the same path. After changing the
key: `neom container restart only editor`; the service then builds the other flavour (minutes
for Doom; `claude-services logs emacs` inside shows it) and keeps the old build when that
fails. After changing the Doom directory itself, press Update Emacs in Neomoon, or remove
`~/claude/.services/emacs/flavour` and run `neom editor restart`. The transcript's evil keys
and anything else personal belong in that directory, not in this repository.

## Transcript renderers for Claude Code's own records

A record Claude Code stores with the user's role but that is XML-ish (`<local-command-stdout>`,
`<command-name>`, `<bash-input>`, ...) is drawn by `claude-transcript-tag-renderers` in
`container/emacs/claude-transcript.el`: an alist `(TAG . HOW)`, HOW being a function of the record's
text returning its one dim heading (the text folds as the body), `hidden` or `builtin` (drawn by
other code). To add one, write the function and add its entry; after loading the file, `gr`
(`claude-transcript-refresh`) redraws the placeholders. A tag with no entry is drawn as
`⋯ <tag> (unrendered)`; its name and a sample go once to
`~/claude/.services/transcript/unrendered.jsonl`, the manager gets a `transcript-unrendered` alarm,
and `claude -p --model haiku` (text only, at most `claude-transcript-quick-per-hour` calls an hour,
cached in `~/claude/.services/transcript/quick/`) gives a provisional one-line summary until a
renderer exists.

Every closed fenced code block in a transcript message gets a Copy button (plain click,
`kill-new`, so the phone's clipboard too). A closed ` ```elisp ` block in the manager's own reply also gets an Eval button
(app `code-buttons`, `apps/claude-transcript-eval.el`, through the point `md-fence-close`): hold to confirm, it evaluates the block on the device
pressed, shows the result under the button and sends `[eval HASH => RESULT]` or
`[eval HASH error: MSG]` through the widget sender. Not drawn for user text, tool
output or other sessions. The displayed code of a closed fence is formatted first (app `code-format`,
`apps/claude-transcript-format.el`, point `md-fence-code`): elisp with a line wider than the window is read and
printed again within the width, so Copy and Eval get that text; elisp with `;` comments is only re-indented; JSON
is pretty printed; anything unreadable or in another language stays as written. In the new tree these are the apps `nm-code-buttons` and `nm-code-format` (see [`docs/emacs-next.md`](emacs-next.md)).
A one-line `nu` or `sh` block of the manager's reply also gets Run on host (see [`docs/host-term.md`](host-term.md); in the new tree from `nm-term`).

## The local model

A model served on the host (llama-server, OpenAI-compatible, for example a Qwen mixture-of-experts model) can be a backend for roles and jobs. Declare it in the home-manager module:

```nix
programs.neomoon.localModel = {
  enable = true;
  # endpoint = "http://127.0.0.1:8081/v1";  # the defaults
  # port = 8081;
  # model = "qwen3-30b-a3b";                 # null takes the server's first model
  # keyFile = "/path/under/a/mount/key";     # read at each call, never copied or logged
};
```

The module writes the host config key `local_model` and adds the port to `ports` as a relay from the host, so every container reaches the server at `http://127.0.0.1:<port>/v1` on its own loopback (the same relay as any `from host` port). A `keyFile` must sit under a mounted path (`mounts`). Without the module, set the key and the relay by hand (`neom port add <port>:<port> from host`).

`neomoon-ask-local [--system TEXT] [--max-tokens N] [--timeout S] [--gpu-wait S] [--json] [PROMPT]` (`/opt/homun/cmd/`, prompt as the argument or on stdin) prints the answer, or with `--json` the reply object. It refuses with one line on stderr: exit 3 when the backend is not declared, is switched off or its key file cannot be read, 4 while the user games (`.services/locks/gaming` or `status/status.json` `game.running`), 5 when `locks/gpu.lock` is not free within `--gpu-wait` seconds (default 30; the GPU is one job at a time, and the command holds the lock for its request), 6 when the server is unreachable, too slow (`--timeout`, default 120 s) or answers an error. The Settings page switch "Local model" (`neomoon-local-model`) writes `.services/local-model/off`, which makes every call exit 3. The doctor row `neomoon.local-model` (none while undeclared) is ok when `/models` answers within 3 s and lists the configured model. The board has one row for it while it is declared and on (app `board-local-model`): up or down, idle or busy with the role asking (`neomoon-ask-local` records it in `.services/local-model/caller.json` while it holds the GPU lock), the loaded model and the last tok/s. The `local-model` service (`container/services/local-model`) feeds it: `neomoon-ask-local --status 5` writes `.services/local-model/status.json` every 5 s from llama-server's `/props`, `/slots` and `/metrics` (tok/s only when the server runs with `--metrics`) and removes it while the backend is undeclared or off; a file older than 30 s shows no row. No VRAM.

## Mounts and ports

```nu
neom mount add <path> [ro|rw] [for 7d|until 2026-12-31|forever]    # same path inside, read-only unless rw
neom mount del <path>
neom mount show
neom port add <host>:<container>[/udp] [from container|host] [scope host|lan]
neom port del <spec> [from container|host]
neom port show
```

They apply live to the manager's container. A mount is mounted again by each new container until it expires: `for <n>s|m|h|d|w`, `until <date>` or `forever`, 8 hours when none is given (expired ones are dropped at that start; `mount show` has the time left). A mount saved before expiries existed has none and is still forgotten at a recreate. Ports are forgotten at a recreate. Mounts and ports the host config declares (the module's options `mounts` and `ports`, keys of `config.json`) are permanent and never saved with the others: `show` marks them `(nix)`, `del` and `add` refuse them. Relays are per container, each in a transient unit `claude-port-<container>-<out|in>-<proto>-<host>-<container port>`: a relay `from host` runs for every live container (the manager's and a role's with live mounts), one `from container` holds a host port and runs for the manager's container only. A container's start (`reset`, `apply`) never touches another container's relays, and a relay that cannot start is logged while the others still open. Every relay is supervised: on each supervise tick the host service (`lib/ports.nu` `heal`, for each live container) starts again a relay whose unit died, whose host port has no listener (`/proc/net`) or that was started for an earlier start of the container (a `podman start` or `restart` gives it a new network namespace); `port show` has the `state` (`listening`, `active` for a relay from the host, `down: <why>`) and the doctor one row `ports.<spec>` per relay, from `host/status.json`. Mounts are supervised the same way (`lib/mounts.nu` `heal`): a declared or saved mount that has not expired and is not live in the manager's container (the start skipped it because its host path was not there yet, or a `podman start` lost it) is mounted again on the next tick, and the host service's journal says once why one keeps failing; the doctor has one row `mounts.<path>` per mount. Port 8080
(the in-container proxy) is opened again at every start. Semantics and when `scope lan` is
acceptable: the skill.

### A container engine for a role

A role has no container engine of its own and the sandbox is not widened for one. The recipe is a
host-run rootless engine whose socket the role mounts: a home-manager user unit runs `podman system
service` (or rootless `docker:dind`) with its socket in a directory of its own, for example
`$XDG_RUNTIME_DIR/engine/podman.sock`; the host config declares that directory in `programs.homun.mounts`
with mode `rw`, and the lab's ports in `programs.homun.ports` with `from = "host"`, so a role reaches
the containers it starts on the host's loopback. The role then points `DOCKER_HOST` or
`CONTAINER_HOST` at `unix://<dir>/podman.sock`. Neomoon does not supervise the engine: its unit is
the host's. The doctor has one row `engine.<socket>` for each `docker.sock` or `podman.sock` in a
live mount, `ok` when `GET /_ping` over the socket answers `OK` within 3 s and `fail` when it does
not (the unit is down or the socket is stale: `systemctl --user status` of the unit on the host).

## Snapshots

```nu
neom snap show                                  # ids, newest first; (legacy) = whole-~/claude ones
neom snap take [label]
neom snap prune [keep] [keep-pre] [legacy]      # keep 48 hourly and 10 pre-recreate by default
neom snap del <id>
neom snap restore <id> [dest]                   # copies to ~/claude-restore/<id>, never in place
```

Read-only bcachefs snapshots of `~/claude/.bare` and `~/claude/.services`, the justfile's `snap*`
recipes (details and the sudoers rule they need: `docs/development.md`). `prune legacy` also
deletes every legacy whole-`~/claude` snapshot: those predate `.build` being its own subvolume
and keep deleted build output on disk. bcachefs frees the space in the background, so `df`
catches up a little later; `prune` prints it at the end.

## `neom report`

```nu
neom report [file] <title> [with logs]
neom report show [<n>]
neom report reply <n> <text>
neom report check
```

Reports are issues in the private repository named by `report.repo` in the host config, over
`gh`; the token is `${XDG_CONFIG_HOME:-~/.config}/neomoon/report-token` (mode 600) and stays on
the host. `file` takes the body from stdin or `$EDITOR`; `with logs` appends redacted 50-line
tails of the start, update and supervisor logs. The issue numbers filed from a host are kept in
`~/.local/share/neomoon/reports.json`; `show` lists them with their state and closing comment,
`reply` comments, and `check` (also run by start and every 2 minutes by the host
service) prints and raises a scheduler alarm for each report that closed
or got a reply. Inside a container the same command goes through `bin/neom-report` and a
`report` request to the host service (5 filings or replies an hour). Without a
repository or token it fails and says what is missing: tell the user, do not work around it.
Never put secrets or private content in a report. Never put personal names, role names or identities, usernames or host-identifying details in a report or its comments: use role words (the manager, the mechanic, a custom role) and generic placeholders. The maintainer side is
`bin/claude-report-inbox` (list, show, reply, fixed, publish-close, close; an issue closes only once its fix is published) and the `report-inbox` service.
