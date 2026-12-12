# Updates, the host service and live code

How new launcher code reaches a host, how containers are rolled onto it, the host service that
does it, and live container code. Upgrade steps for a host's configuration are in
[`docs/upgrading.md`](upgrading.md).

## Updates

New launcher code arrives with a home-manager switch, and only that way: the host's module writes
the commit its flake lock pins to `~/.config/neomoon/pin` (`{"rev", "url"}`) and restarts the host
service, so the switch never waits for a build. The service (`bin/neom-host`, see "The host
service" below) checks the clone out at that commit, starts itself again from the new code and
runs `bin/claude-update sync` in the background, which stages the image for that commit
(`claude:staged`: first `podman pull ghcr.io/dsktd/neomoon:<full rev>`, the image CI
(`.github/workflows/publish.yml`, `just ci-image`/`ci-nix`) published from main and signed keyless with cosign, staged only after
`cosign verify` by digest names that workflow on main as the signer, else a local build (a failed
check also raises an `update-unverified` alarm); `NEOMOON_IMAGE_REGISTRY=""` always builds (a set one is the only registry tried); progress in `~/claude/.services/update/stage-state` and `stage.log`, shown on
Neomoon's status line) and then recreates the containers from it. While
work is running, the image stays staged and the manager
gets an `update-ready` alarm; the next recreate takes it. A build or roll that failed is not
tried again by itself for the same commit (`~/.config/claude/sync-failed`):
`neom host sync` retries by hand, in the foreground. There is no `neom update`.

**`neom release [dry-run]`** (maintainer, the manager's container; `bin/neom-release` through the flake
app `release`, its tools pinned by Nix) does the whole chain: publish Neomoon (squash, origin and
tangled, under the lease), `just bump-homun` and the dotfiles squash-push, wait for the dotfiles CI
run (`gh run watch`), the conclusion of Neomoon's own publish workflow run (reported, never fatal),
`claude-report-inbox <inbox> publish-close`, one summary line; after the CI wait a non-fatal "warm
cache" step builds the host closures for the `cache` service (harmonia, `/cache/` behind the proxy;
the skill's `reference/services.md` has the host settings). A release that was killed is run
again: each step that is already done (origin has main's tree, the pin is the squash, desocketed
has the dotfiles tree) is skipped. `dry-run` prints the steps, marks the ones it would skip, and
pushes nothing. Before any push a guard fetches origin's main and desocketed's nixnixnix and refuses
(naming the differing paths) unless the remote's tree is one this history has (a tree of a commit
on local main or nixnixnix-history, or the commit of a Source-Rev trailer); `neom-release guard`
and `dry-run` print the verdicts. The same guard refuses when the tree to publish (Neomoon main, dotfiles nixnixnix-history) holds a path the checkout's `.gitignore` lists, the rule of the dotfiles `.githooks/pre-commit`.

**Auto-follow** (on once `autoFollow.dotfiles` is set) saves the switch for a Neomoon-only
update. The module (`nix/auto-follow.nix`, part of `homeManagerModules.default`) declares
`programs.neomoon.autoFollow.{enable,interval,dotfiles,branch}` and generates the marker
`~/.config/neomoon/autofollow` and the user timer `neom-follow.timer` (a minute after the session
starts, then every `interval`, 1h). Each run (`bin/neom-follow`, tools pinned by Nix) reads the
published main; when the dotfiles branch's head pins exactly that commit in `flake.lock` and a CI
run of that head has succeeded, it writes `~/.local/state/neomoon/follow.json` (`{rev, url, base}`).
`lib/pin.nu` then reads that commit as the pin, only while the marker exists and the switch's pin
is still `base`, and `neomoon-host` applies it through the usual path (held under local work, not
under a running update, a `pin-follow` alarm when the commit cannot be fetched). A newer switch
overrides it. Off switch: `programs.neomoon.autoFollow.enable = false;` and a switch (the marker
goes, the pin is the switch's again). `neom live on` is the other way to run new code, for a host
that develops Neomoon: it follows the dev checkout's main, never the published one, and is
independent of auto-follow; a host that only runs Neomoon needs live off.

`neom host pin [<rev>|off]` runs local code on the host without a publish: it writes
`~/.local/state/neomoon/pin-local.json` (`{rev, url}`, a commit of `~/claude/_tools/homun`, default
its main), which `lib/pin.nu` reads ahead of auto-follow and the switch's pin. The host service
fetches that commit from the checkout itself, so neither running nor updating needs GitHub, which
is only where Neomoon is shared. `neom host sync` applies it now; `off` goes back to the switch's
pin. A commit that is on no published image is built on the host.

A host installed with `just install` has no switch. There, in the checkout:

```nu
just update             # git pull --ff-only, then the same bin/claude-update sync, in the foreground
```

What is left on the command line acts on the images as they are:

```nu
neom image show              # staged and running image, each role's current and previous image
neom image retry <role>      # recreate one role's container on the current image, gated
neom image rollback <role>   # recreate one role's container on its previous image, gated
neom container restart       # recreate the containers on the current image, no gate
```

A recreate is a roll (`lib/roll.nu`): the manager first, then the editor's two containers (slot b's
`claude-emacs-b` and slot a's `claude-emacs`, keys `editor-b` and `editor-a`; the old key `editor` still names slot a for `claude-update retry|rollback`; its image record starts again under `editor-a`), idle one first: the one
`editor use` does not name is recreated every time and gated before the active one, which is recreated
only when its plan changed and otherwise stays on its old image (the user's flip of `editor use` makes
the other the idle one, so the next roll recreates it), then the other roles one at a time, the
mechanic last. Each must pass a health gate (its container runs and passes its own health check
three polls in a row within `update.gate_seconds`, 180 by default) before the next is touched. A
role that fails stops the roll: the roles after it keep running on the old image, its last log
lines and plan are written to `~/claude/.services/update/failed-<role>.log`, and the mechanic is
woken to repair it. The mechanic can ask the host to retry that role or to put it back on its
previous image (a `role` request to the host service, `bin/claude-role-on-request`: fixed
commands, role names checked, rate-limited, logged in `~/claude/.services/mechanic/role-request.log`). When the
mechanic itself fails, or there is none, the role goes back to its previous image automatically,
once. `bin/claude-supervise` hands a role it gave up on to the same path. Nothing loops: when the
attempts are used up the manager is told (`update-failed`), or the user by a desktop notification
when the manager is down. `neom image show` lists each role's current and previous image
(`~/.config/claude/images.json`; the previous image is tagged `claude:previous-<role>` so pruning
keeps it).

The gate is the container's podman health check only. The daemon's `roll` verb (`core/homund/src/roll.rs`)
is the same roll as a state machine, Staged → Recreating → Healthy, or RolledBack straight to the
previous image when the gate fails (no mechanic repair round); it is used when the host config has
`"update": {"roll": "homund"}`, else `lib/roll.nu` rolls. The host service (`neom host systemd add`, or the host's home-manager module)
must be running for any of the automatic repair to happen.

A restart of several roles (`neom container restart`, the roll) is staggered: preflight and the
snapshot once, then the manager alone until it passes the health gate (`roll gate`), then the rest;
a mechanic among them must pass its gate afterwards. Without a mechanic among them,
the roles go in one wave. A manager that fails the
gate leaves the others running and sends the mechanic a `repair` alarm.

## The host service

`neomoon-host.service` is the one long-running host process next to the containers
(`neom host run`, `bin/neom-host`). In one loop it:

- answers the containers' requests: one JSON file each in `~/claude/.services/host/requests/`,
  `{"id", "kind", "from", "ts", "args"}`, kinds `restart`, `role`, `recreate`, `report`,
  `sync`, `service`, `side` and `live`. Each kind is answered by its fixed script with the checks and limits it
  always had, one request at a time; the answer is `~/claude/.services/host/results/<id>.json`
  (`state`, `ok`, `text`). `recreate`, `service` (restart one service of the manager's
  container) and `side` (recreate one side role's container, never the manager's; the doctor page's buttons) are the user's own and are only taken from
  `requests/cockpit/`, which only Neomoon's container can write;
- starts a role container that is missing, stopped or unhealthy (`bin/claude-supervise`, every
  30 s), writes the status snapshot for `neom doctor` (`host/status.json`) and checks the filed
  reports (every 120 s);
- follows the pin: `~/.config/neomoon/pin` names the commit and the clone URL. The checkout is moved
  only while it has no uncommitted change to a tracked file and no commit that was never
  published (`lib/pin.nu`), and never while an update builds from it. A host without the file
  has no pin: its checkout is never moved and nothing is built by itself.

```nu
neom host show           # the unit, the pin against the checkout, the last 10 requests, failures
neom host sync [force]   # follow the pin and build and roll now; force moves over local commits
neom host systemd add    # install and start the unit (also del, show)
journalctl --user -u neomoon-host
```

## Live code

By default the containers' `/opt/homun` is the pinned checkout's `container/`, so container code
changes with a switch. `neom live on` (off by default, host only) makes it the `container/` of a
detached worktree of the main of `~/claude/_tools/homun` (`~/.local/share/neomoon/live`, written only by
the host service; state in `~/.local/state/neomoon/live.json` as `{state: on|off|held|broken, rev, prev,
why, at}`, copied to `~/claude/.services/host/live.json`). `/opt/homun-pin` is always the pinned
checkout's `container/`. The service (`lib/live.nu`, each tick and at once when `bin/neom-land`
touches `~/claude/.services/neomoon/live-request`) runs `bin/neom-gate` on a new main, advances the
worktree by `git checkout --detach` (files are replaced by rename) and runs `claude-services refresh`
in the manager's and the editor's container. A failing candidate leaves `held` (the last good rev
stays), no usable rev leaves `broken` (the pin is mounted); a mount source that does not exist is never
used. The worktree is locked (`git worktree lock`), so a `git worktree prune` in a container, where
its path does not exist, leaves it registered; one that lost its registration anyway is registered
again in place by the next advance (never replaced: the containers bind-mount the directory). `neom live show|on|off|to <rev>`; `on` and `off` recreate the containers, `to` does not. The phone's Status and the desktop's update view toggle it through the `live` request kind (cockpit spool, or the mechanic for `off` and `to-prev` only; args `on`, `off` or `to <40-hex>`, one change a minute; host code, so it works after the next switch). A role
with `code = "pin"` in its manifest (the mechanic) keeps the pin. The plan carries `HOMUN_CODE=live|pin`
(the live rev is not in the arguments, so an advance never recreates) and `neom container plan` prints
`code live <rev> (pin <rev>)`; `run.nu` and `core/homund/src/plan.rs` stay in parity
(`nix build .#checks.<system>.homund-parity`). Pinned always: `run.nu`, `lib/`, `homund`,
`bin/neom-host`, the units, the Containerfile with `managed-settings.json` (an added or removed hook
needs an image), `seccomp.json` and the tool profile. The doctor row `host.code` warns when live is
held, broken or more than 30 commits ahead of the pin.

A recreate ends everything in the container; the sessions
resume afterwards. Scripts under `container/` are mounted at `/opt/homun` (the pinned checkout's, or the live worktree's
while live is on), so most changes there need no image build. A session inside
asks for a recreate on the current image with `sh /opt/homun/request-update.sh`, and Neomoon's
Recreate button does the same from Emacs; neither brings new code (see the skill's `reference/operations.md`).
