# Upgrading

Steps a host takes when an update changes how it is configured. Newest first.

## Permission requests can be allowed in a popup on the host

Off by default, and nothing to do while it stays off: the manager's container gets two empty
read-only mounts at its next restart, and the doctor row "Allow verifier" reads `off`.

To turn it on: two user units, `neomoon-ask` (askd, the verifier) and `neomoon-sign` (the
popup), reached through those mounts (`docs/ask-sign.md`, "Running it"). Do the Wayland step
below first: the popup refuses to run while a container holds the compositor's own socket. Set
the option in your home-manager config:

```nix
programs.neomoon.allow = true;
```

Then on the host:

```nu
home-manager switch                  # builds neomoon-sign with neomoon-askd, installs and starts both units
neom container restart               # the manager's container gets /run/neomoon and /run/neomoon/ask
systemctl --user status neomoon-ask neomoon-sign   # both active (running)
neom doctor                          # the row "Allow verifier" must read: askd answers, its verdicts are read-only here
```

Use your own switch command in place of `home-manager switch` (a NixOS host that carries
home-manager: `nixos-rebuild switch`). Without the module, put `"allow": true` in the host
config and run `neom host systemd add allow` in place of the switch (it builds the two programs
into the flake's `deps` once, a few minutes).
`neom container restart` ends the manager's session (it resumes), so run it when no work is
running; the plan of that container changed, so any later recreate does the same.

If `neomoon-sign` is `failed` with exit status 4, a container could still make input on the
desktop: the unit's log says which check failed (`journalctl --user -u neomoon-sign`); fix it
(the Wayland step), then `systemctl --user restart neomoon-sign`.

To turn it off again: remove the option (or `neom host systemd del allow` and the config key).
The mounts stay and are empty, the doctor row reads `off`, and requests are allowed at the
terminal prompt only, as before.

## The containers' Wayland socket is a filtered one

The containers no longer get the compositor's own Wayland socket but one the compositor listens on
as a security context (`docs/operating.md`, "The containers' Wayland socket"). On the host, after
the update:

```nu
neom emacs                           # writes and starts the user unit neomoon-wayland, swaps the socket
neom container restart with editor   # drops the connections made on the old socket
neom doctor                          # the row "Wayland socket" must read: filtered
```

The helper `neomoon-wayland` comes with the home-manager module after a `home-manager switch`;
without the module the first launch builds it into the flake's `deps` (once, a few minutes).
A compositor without `wp_security_context_v1` gets no socket: the launch says so, and
`waylandUnfiltered = true` (the host config key `wayland_unfiltered`) brings the old behaviour
back, with what that costs.

## Home-manager options and user units renamed to `neomoon`

The module's options are now `programs.neomoon.*` (the same names below it: `enable`, `dir`,
`roles`, `roleSettings`, `ports`, `mounts`, `config`, `neomacs`, `autoFollow.*` and the rest; the
flake still exports `homeManagerModules.default`). The user units it installs are
`neomoon-host.service` and `neom-follow.service`/`.timer`; `neom host systemd add [session]` installs
`neomoon-host.service` and `neomoon.service`. Each new unit has `Conflicts=` on its old name, so the
two never run together.

**If you do nothing**, everything keeps working: every old option name is an alias of the new one,
and each one you set prints a warning at every switch ("The option `programs.homun.<x>` ... has been
renamed to `programs.neomoon.<x>`"). The switch replaces the module's old units by the new ones. A
unit installed by hand with `neom host systemd add [session]` keeps running under its old name
until you run that command again.

The two Emacs options are now `programs.neomoon.config` and `programs.neomoon.neomacs`. The doubled
`programs.neomoon.neomoon.*`, `programs.homun.neomoon.*` and `programs.homun.cockpit.*` paths are
aliases of them, each warning once. Rename `cockpit.config` to `config` and `cockpit.neomacs` to
`neomacs` in your own host files (for example `hosts/*.nix`). The host `config.json` is unchanged.

**To migrate**, in your home-manager config rename the attribute and switch:

```nix
programs.neomoon = {   # was: programs.homun
  enable = true;
  # every option as before, unchanged
};
```

The warnings stop. On a host where the units were installed by hand, run `neom host systemd add`
(and `neom host systemd add session` if you used it) to install the new unit, then
`systemctl --user disable --now homun-host.service` (and `homun.service`) and delete the old file
from `~/.config/systemd/user`. Commands that named the old units now name the new ones: `journalctl --user -u neomoon-host`,
`systemctl --user restart neomoon-host`.

## Image published as `ghcr.io/dsktd/neomoon`

CI pushes the image as `ghcr.io/dsktd/neomoon:<rev>` only, and the host pulls only that name.

**Nothing to do.** A host that sets `NEOMOON_IMAGE_REGISTRY` (or the old `HOMUN_IMAGE_REGISTRY`)
keeps pulling exactly that registry, so point it at `ghcr.io/dsktd/neomoon`.

## State directories renamed to `neomoon`

The host's state moves from `homun` to `neomoon`: `~/.config/neomoon` (pin, `homun.toml`, roles,
report token), `~/.local/share/neomoon` (the module's default launcher clone, `live/`,
`reports.json`), `~/.local/state/neomoon` (`live.json`, `follow.json`, `host/`), `~/.cache/neomoon` (the `deps` link) and `~/claude/.services/neomoon` (merge queue,
live request). The XDG variables are honoured as before. The home-manager module now writes the pin,
the auto-follow marker and `roleSettings` under `~/.config/neomoon`, and the default
`programs.neomoon.dir` is `~/.local/share/neomoon`.

**Nothing to do.** The launcher moves the old directories itself (`lib/migrate.nu`): at a `neom`
launch and when the host service starts, as long as no `claude-*` container and no other host
unit that writes them (`neomoon-host`, `neom-follow`) runs. It leaves a link at each old path; when
both names exist, the old entries move in one by one and what both have stays in `<old>.left`
(look at it, keep what you need, delete it). While something runs it skips quietly and tries again
at the next launch, so the first start with the containers stopped (a reboot, or `neom container
stop` and the other roles' `stop` before `neom`) moves them. Until then every reader tries the new
path first, then the old one.

The legacy files `~/.config/claude/mounts.nuon`, `ports.nuon`, `gpu` and `kvm` are no longer
imported into `homun.toml`. `neom cockpit` (now `neom open`) and the `add|del|show` forms of
`neom service` (now `neom host systemd ... session`) are gone, and A unit installed under its old `homun`
name is no longer removed by `neom host systemd add` (see above).

## Permanent mounts and ports in home-manager (option `mounts`)

Mounts can now be declared in the host's home-manager config, like ports already could. Declared
mounts and ports come back at every start with no expiry; `neom mount show` and `neom port show`
mark them `(nix)`, and `neom mount del` and `neom port del` refuse them. `neom mount add` and
`neom port add` stay for temporary access. A declared port is no longer copied into the saved state.

**If you do nothing**, everything keeps working: mounts and ports added with `neom mount add` and
`neom port add` are kept as before.

**To migrate**, list what you have with `neom mount show` and `neom port show`, then move the ones
you want for good into the module's options:

```nix
mounts = [   # in the module's options
  { path = "/srv/data"; }                 # ro by default
  { path = "/srv/scratch"; mode = "rw"; }
];
ports = [
  { host = 8080; container = 8080; scope = "lan"; }
  { host = 5432; container = 5432; from = "host"; }
];
gpu = true;   # /dev/dri, and kvm = true for /dev/kvm, instead of `neom device gpu on`
```

Before switching, drop the imperative copies (`neom mount del <path>`, `neom port del <spec>`):
after the switch `del` refuses a declared path or relay. A saved copy left behind is harmless (the
declared entry wins) but stays saved. The new mounts apply
at the next start of the manager's container (`neom container restart`).

## Role identities in home-manager (option `roleSettings`)

Role names, pronouns, emoji, colours and identity text can now be declared in the host's
home-manager config, in the module's option `roleSettings`. Each key is written as that role's
host-local file ([custom-roles.md](custom-roles.md)), so the containers read it unchanged.

**If you do nothing**, everything keeps working: hand-written role files and the identity files
under `~/claude/.services/identities/` are still read.

**To migrate**, move each role file's fields into the option and delete the file before switching
(home-manager will not overwrite a file it does not own; or switch with `-b backup`):

```nix
roleSettings = {   # in the module's options
  manager = { name = "Ada"; pronouns = "she/her"; emoji = "🧮"; colour = [ 240 200 90 ]; };
  mechanic = { name = "Wren"; pronouns = "he/him"; emoji = "🔧"; };
  # a custom role: the same fields as its old JSON file
  reviewer = { name = "Reviewer"; job = "Reviews open branches."; container = true; };
};
```

An `identity` text is put before the role's identity file, so set it only for a role that has
none. Then switch and run `neom container restart`, so each session starts with its new identity.

## The edge domain is a host config key (option `edgeDomain`)

The edge service (`file.share.*`, `page.share.*`, `test.*`) no longer has a built-in domain. It
needs `edge.domain` in the host config, written by the module's option `edgeDomain` (default
null). With it unset the edge is off: `claude-services send|publish|share ... on test` and
`edge ...` refuse, and the manager's guide does not mention it. A host that used the edge must set
it before the switch, or sends and shares stop working:

```nix
programs.neomoon.edgeDomain = "example.net";   # file.share.example.net, page.share.example.net, test.example.net
```

Then switch and run `neom container restart`, so the containers get `NEOMOON_EDGE_DOMAIN`. A
`~/claude/.services/edge/names` file still overrides single names.

Stopgap or alternative: while the containers have no `NEOMOON_EDGE_DOMAIN` (before the switch and
restart), the edge commands, the send gateway and the manager's guide read the first line of
`~/claude/.services/edge/domain` instead. It is a per-host file outside the repository, the same
path in every container; the environment variable wins when both are set, and with neither the
edge is off. The send gateway reads it at start, so restart the `send` service after creating it.
