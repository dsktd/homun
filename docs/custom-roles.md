# Host-local roles

The repository ships neutral role words only (`roles/roles.toml`, `manager/ROLES.md`). Names,
personalities and roles one host needs but others do not live outside it, one JSON file per role in

    ${XDG_CONFIG_HOME:-~/.config}/neomoon/roles/<key>.json

The launcher mounts that directory read-only into every container at `/run/homun-roles`.

With the home-manager module, declare them in its option `roleSettings` instead: each key
becomes that file, its value the JSON. A key you do not declare keeps any hand-written file.

```nix
roleSettings = {   # in the module's options
  manager = { name = "Ada"; pronouns = "she/her"; emoji = "🧮"; colour = [ 240 200 90 ]; };
  mechanic = { name = "Wren"; pronouns = "he/him"; emoji = "🔧"; colour = [ 245 145 95 ];
               identity = builtins.readFile ./roles/mechanic.md; };
  reviewer = { name = "Reviewer"; job = "Reviews open branches."; container = true; };
};
```

A file whose `<key>` is a built-in role overrides the fields it sets; any other key is a new role.
Exactly one role is primary, the one `roles/roles.toml` marks `primary = true` (`bin/claude-roles
build` refuses none or two): a file that sets `primary` to anything else is refused, with an error
naming it, by `neom role`, `bin/claude-roles` and the container's merge (which drops the field).
The fields are those of `container/roles.json` (`name`, `status`, `emoji`, `colour`, `job`,
`trigger`, `model`, `may`, `never`, `reports`), plus:

- `subagents`: how the wisps of the role's subagents look (also allowed in the identities file, and
  for a built-in role): `name` (what they are called in the wisp cards and labels), `size`
  (`"small"`, the default, or `"normal"`) and `thread` (`false` drops the faint thread to the parent
  wisp). They always take their parent's hue, lighter.
- `identity`: text put first in the role's session prompt (container/start.sh).
- `container`: `true` runs the role in a container of its own, `homun-<key>`, through the same path
  as the mechanic's: it starts with every `neom container restart`, the host supervisor keeps it up,
  and `CLAUDE_ROLE=<key>` makes `container/is-role.sh <key>` true inside it. Its guide, start-up and
  settings may still come from `container/<key>/` (`CLAUDE.md`, `start.sh`) like a built-in role's.
- `seat`, `session`, `access`, `health`, `restart`: what that container is built from, the same
  fields the shipped manifests use (described at the top of `lib/roles.nu`). All optional: without
  them the container gets `~/claude`, its own Claude state and nothing of the other roles'. For
  example `"access": {"notify": true}` gives it desktop notifications. Check the result with
  `neom container plan <key>`.
- `session` and `wake` also say how the session is launched (`container/start.sh` reads them
  through `container/role-manifest.sh`): `session.model`, `session.first_prompt`,
  `session.workdir`, `session.name` (the plate, default the key), `session.mode`, and
  `wake.channel` / `wake.watch` for a role that brings its own channel plugin and watcher under
  `container/`. A `CHANNEL_SOURCE` that names no server of the `homun` plugin's `.mcp.json` (a
  custom key) is read by its generic `role` server: `homun-msg send <key> ...` arrives as
  `<channel source="role">`. Without them the role's first prompt tells it to wait for the user, and it works
  in a workspace of its own, `~/claude/<key>`.

A role key with no manifest (no shipped table, no field beyond its looks) is a safe worker: its
container runs no service supervisor and has no update rights (`access.services` and
`access.update` off), reaches nothing beyond `~/claude` and its own Claude state (every other
`access` field off), gets no wake channel or watcher (so no channel carrying the user's words),
starts in `~/claude/<key>`, and its first prompt says it is such a worker and to wait for the user.
Each right is given by setting its field in the role's file.

- `"seat": {"kind": "pane", "in": "manager"}` instead of a container: the role's session runs
  inside that role's container, started with `neom role attach <key>`.

A new role, for example:

```json
{
  "name": "Reviewer",
  "emoji": "🔹",
  "colour": [128, 128, 128],
  "job": "Reviews open branches before they merge.",
  "model": "Sonnet, low effort.",
  "identity": "You are the reviewer role.",
  "container": true
}
```

## A box: one program in an isolated container

`"seat": {"kind": "box"}` (optionally `"name"`, the container's name) makes the role a box: a
container that runs one program and nothing of Neomoon's. It gets none of the role base: no
`~/claude`, Claude state, claude-code volumes, bus or inbox, roles directory, host config, GPU,
display or notifications, and no session or `CLAUDE_ROLE`. The root file system is read-only
(`/tmp` is a tmpfs), all capabilities are dropped, and it is limited to 256 processes and 512 MB.
It starts with `neom role start <key>` or `neom container restart`, and the manifest's `health`
and the supervisor keep it up as for any role. The `box` table says what it gets (paths start
with `@root`, `@home` or `@state`):

- `mounts`: `[{src, at, mode}]`, the only host paths it sees (`mode` `ro` by default; the source
  of an `rw` mount is created). `/nix` is the shared volume, read-only.
- `secrets`: `[{name, at}]`, podman secrets (`podman secret create <name> <file>`) mounted at `at`.
- `env`: `{KEY: value}`.
- `release`, `program`, `args`, `log`: the entry `container/box/run` runs `<release>/bin/<program>`
  with `args`, `release` being a path inside the box to a link to a Nix build (mount the
  directory holding the link). Every 30 s it reads the link, and when its target changed it
  stops the program (TERM, 10 s) and starts the new one: a deploy is a new build behind the link.
  A crash restarts after 10 s; 5 crashes in 5 minutes end the entry with 1, and podman's
  on-failure policy and the supervisor take over. Starts and exits are logged to `log` (inside
  the box, default `/tmp/box.log`, rotated at 5 MB: point it into an `rw` mount to read it).
- `egress`: the hosts it may reach, such as `example.com` or `*.example.com` (any subdomain).
  Its network is the internal `neomoon-box-<key>`, created when missing, with no route out.
  A proxy container `<name>-egress` (the same image, `container/box/egress`: a CONNECT proxy
  in Python's standard library, /nix read-only, port 443 only, every other host a 403, one log
  line per decision, also appended to `egress.log` in the box's log directory when that is a
  `rw` mount) sits on that network and the default one, resolving outside names itself
  over UDP with the host's upstream nameservers (`EGRESS_DNS`: /etc/resolv.conf's, or
  systemd-resolved's upstream list behind a loopback stub): the container's resolver is aardvark of
  the internal network, which answers container names only, and podman's `--dns` only feeds it,
  and starts and stops with the box. The box gets `HTTP_PROXY` and `HTTPS_PROXY` pointing at
  it, and `NO_PROXY=127.0.0.1,localhost`. Without `egress` the box has no way out.
- `host_ports`: ports of the box that reach the same port on the host (`from host` relays,
  `lib/ports.nu`): the box gets those relays and no others.
- `chat`: the host path of a control socket of the program (it is in a `rw` mount of the box)
  that speaks JSON lines: a request `{"cmd":"chat","session":"<client>","text":"<text>"}` in, one
  answer `{"ok":true,"lines":["<reply>"]}` or `{"ok":false,"error":"<why>"}` out, a reply taking
  up to two minutes. With it the role has a chat in Neomoon: it is in the role switcher and the
  phone's To list, its tab shows the conversation, and its compose box sends to the socket
  (`session` is the sending screen, `neomoon-desktop` or `neomoon-phone`, so each keeps its own).
  The conversation is logged as JSON lines `{ts, who: user|bot|error, text}` in
  `~/claude/.services/<key>-chat/<client>.jsonl`; a failure is an `error` turn and the text goes
  back into the compose box. On the phone the gateway asks the socket (`session` is the device's name) and
  streams the log back, so the chat works there too. It reaches the editors through the registry (`/dev/shm/homun/roles.json`).

```json
{
  "name": "Fetcher",
  "seat": { "kind": "box", "name": "claude-fetcher" },
  "box": {
    "release": "/run/box/app/release",
    "program": "fetcher",
    "args": ["-config", "/run/box/ctx/config.toml"],
    "log": "/run/box/state/fetcher.log",
    "env": { "STATE_DIRECTORY": "/run/box/state" },
    "mounts": [
      { "src": "@root/.services/fetcher/app", "at": "/run/box/app" },
      { "src": "@root/.services/fetcher/ctx", "at": "/run/box/ctx" },
      { "src": "@root/.services/fetcher/state", "at": "/run/box/state", "mode": "rw" }
    ],
    "secrets": [{ "name": "fetcher-token", "at": "/run/secrets/token" }],
    "egress": ["example.com", "*.example.com"],
    "host_ports": [8081],
    "chat": "@root/.services/fetcher/state/ctl.sock"
  },
  "health": "test -S /run/box/state/ctl.sock"
}
```

`neom container plan fetcher` shows the box's plan and `neom container plan fetcher-egress` its
proxy's.

Commands, on the host:

```nu
neom role show            # every role; `local` says override or new
neom role add reviewer    # write a file to edit (a built-in key gets an override stub)
neom role del reviewer    # remove the file, stopping its container
neom role start reviewer  # also stop, restart, attach (any role with a container)
```

`bin/claude-roles list|show` merge the same files; `bin/claude-roles doc` stays on the shipped
manifests, so `manager/ROLES.md` never carries a local name.

## In short

A host adds or changes roles without touching the repository: one JSON file per role in
`${XDG_CONFIG_HOME:-~/.config}/neomoon/roles/<key>.json`, mounted read-only into the containers at
`/run/homun-roles`. A built-in key overrides the fields it sets; another key is a new role;
`"container": true` gives it a container `homun-<key>`.

```nu
neom role add reviewer     # writes the file; edit it, then: neom container restart
neom role start reviewer   # also stop, restart, attach; any role with a container
neom role del reviewer
```

With the home-manager module, its option `roleSettings.<key>` writes those files (a key not
declared keeps its hand-written file).
Fields and an example: above. Names and personalities
belong in that directory or the host's home-manager config, never in the repository. Upgrade
steps for hosts: [`docs/upgrading.md`](upgrading.md).
