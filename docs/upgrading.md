# Upgrading

Steps a host takes when an update changes how it is configured. Newest first.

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
(and `neom host systemd add session` if you used it): it installs the new unit and removes the old
one. Commands that named the old units now name the new ones: `journalctl --user -u neomoon-host`,
`systemctl --user restart neomoon-host`.

## Image published as `ghcr.io/dsktd/neomoon`

CI now pushes the image as `ghcr.io/dsktd/neomoon:<rev>` and, for one release cycle, also under the
old name, both signed keyless by the same publish workflow. The host's pull tries `neomoon` first,
then the old name, and the signature check accepts the workflow of the repository under either name.

**Nothing to do.** A host that sets `NEOMOON_IMAGE_REGISTRY` (or the old `HOMUN_IMAGE_REGISTRY`)
keeps pulling exactly that registry, so point it at `ghcr.io/dsktd/neomoon`. The old name stops
being published after the cycle.

## State directories renamed to `neomoon` (`neom migrate`)

The host's state moves from `homun` to `neomoon`: `~/.config/neomoon` (pin, `homun.toml`, roles,
report token), `~/.local/share/neomoon` (the module's default launcher clone, `live/`,
`reports.json`), `~/.local/state/neomoon` (`live.json`, `follow.json`, `host/`), `~/.cache/neomoon` (the `deps` link) and `~/claude/.services/neomoon` (merge queue,
live request). The XDG variables are honoured as before. The home-manager module now writes the pin,
the auto-follow marker and `roleSettings` under `~/.config/neomoon`, and the default
`programs.neomoon.dir` is `~/.local/share/neomoon`.

**If you do nothing**, everything keeps working: every reader tries the new path first, then the
old one, and the host service and `neom` run from the old clone while only that exists. A file a
switch wrote under the new name (the pin) wins over its old copy. Host-local roles are read from
both `roles/` directories, the new one winning per key, so hand-written roles in the old one keep
working next to ones `roleSettings` writes in the new one.

**To migrate**, after the switch that brings this version, on the host, in Nushell:

```nu
systemctl --user stop neomoon-host.service neom-follow.timer neomoon.service   # or whatever `neom migrate dry-run` names
neom mechanic stop; neom editor stop; neom container stop   # and `neom role stop <key>` for any other role container
neom migrate dry-run      # prints what it would move, and what still runs
neom migrate              # moves each old directory, leaving a link at the old path
systemctl --user start neomoon-host.service neom-follow.timer neomoon.service
neom container start; neom editor start; neom mechanic start
```

`neom migrate` refuses while any of those units or a `claude-*` container runs, and names them. It is
safe to run again: an old path that is already a link is skipped. When both names exist, the old
entries move in one by one; an entry both have stays in the old directory, which is then left a
directory and named in the output (look at it, keep what you need, delete it, run again). A
`stop` that refuses because work runs needs that work to finish first, or `force`.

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
