# Setting Neomoon up

Host prerequisites, install and first start.

## Host prerequisites

| Needed                                             | For                                                                              |
| -------------------------------------------------- | -------------------------------------------------------------------------------- |
| Linux, a normal user (never root: `homun` refuses) | everything                                                                       |
| Podman, rootless                                   | the containers; never fetched for you                                            |
| Nushell (`nu`)                                     | `run.nu` and the scripts in `bin/`                                               |
| Nix with flakes                                    | fetching the other host tools on first use, and every tool inside the containers |
| systemd user session                               | optional: `neom host systemd add session`, the host service `neomoon-host`       |
| Wayland compositor and `emacsclient` on the host   | Neomoon frames with `neom emacs`; `neom editor tty` needs neither                |
| ... with `wp_security_context_v1` (niri, sway)     | the containers' filtered socket; without it they get no display                  |
| Network on first start                             | base images, the Claude Code installer, nixpkgs                                  |

xdg-dbus-proxy, just, git, gh and the small `claude-ns` helper are fetched lazily
(`lib/need.nu`): when one is missing, the flake's `deps` package is built once into
`${XDG_CACHE_HOME:-~/.cache}/neomoon/deps` and put on PATH for that run. Without Nix, install them
yourself (the list is `deps` in `flake.nix`). There is no X11 path.

## Install

**The one command** (a new host with Nix with flakes and rootless Podman, nothing else set up):

```nu
nix run github:dsktd/homun -- session attach
```

It runs the launcher from the Nix store with its tools, builds the image `claude` (minutes), starts
`claude-emacs` and `claude-manager` with only the primary role, and attaches this terminal to the
manager's Claude Code (log in when it asks; detach with C-p C-q). It needs no host config: every
key of `~/.config/claude/config.json` is optional and features of missing services are hidden
(`neomoon-has`). Then `nix run github:dsktd/homun -- emacs` opens Neomoon. To keep `neom` on PATH,
`nix profile install github:dsktd/homun`; to update, `nix run --refresh github:dsktd/homun --
container restart`. A store install has no pin, host service or auto-follow (those need a checkout,
below). The checklist that verifies it on a clean account is `design/m5/FRESH-INSTALL.md`, with
`nu tests/fresh-install/check.nu`.

For a host that keeps or works on the launcher, clone this repository to a place that stays (the launcher runs from the checkout and mounts its
`container/` directory into the containers live), then pick one:

**`just install`** (the usual way):

```nu
just install            # symlinks run.nu as ~/.local/bin/neom and ~/.local/bin/homun
just install hm ~/bin   # one other name or directory
```

An existing non-symlink at the target is moved to `<name>.bak`. Without `just`:
`ln -sfn <checkout>/run.nu ~/.local/bin/neom`. Make sure the directory is on PATH.

**Nix:**

```nu
nix run . -- help        # run the launcher from the flake, tools included
nix profile install .    # install the flake's default package
```

**home-manager:** the flake exports `homeManagerModules.default` (`nix/neomoon.nix`). Add the flake as
an input (with `inputs.nixpkgs.follows`), import the module and set options; that is the whole
integration:

```nix
{ imports = [ inputs.homun.homeManagerModules.default ];
  programs.neomoon = { enable = true; /* cpuset, kvm, gpu, roles, roleSettings, ports, mounts, reportRepo, settop,
                                          config, neomacs, dir, url, units, autoFollow.* */ }; }
```

The old `programs.homun.*` names still work for one release, each with a deprecation warning
([`docs/upgrading.md`](upgrading.md)). It links `~/.local/bin/neom` and `~/.local/bin/homun` to `programs.neomoon.dir` (default
`~/.local/share/neomoon`, cloned by the host service when missing, or the old `~/.local/share/homun`
until the launcher moves it; point it at a checkout to run live), writes `~/.config/claude/config.json`
(host config) and `~/.config/neomoon/pin` (the flake's own revision), and enables the user service
`neomoon-host` (`Conflicts=` on its old name `homun-host`, so a switch never runs both). Every option is documented in the module; the defaults name no host or person.
Without the module, `nix profile install .` installs the default package, whose command is
`neom` (see `name` under `default` in `flake.nix`) and which runs the launcher from the Nix
store, so edits to a checkout do not apply. Use `just install` on a host where the launcher itself
is worked on.

## First start

```nu
neom
```

On a new host this, in order: builds the image `claude` when it is missing (`podman build`, a
few minutes), creates `~/claude` and the state directories, seeds `~/claude/CLAUDE.md` from
`manager/CLAUDE.md` (an existing copy is never overwritten), starts `claude-emacs` and
`claude-manager` (`neom session attach` does this and attaches this terminal to Claude Code; the bare
`neom` shows the status and menu, choose 2 to attach). Inside the container the entrypoint installs
Claude Code with its official installer and the tools of `container/tools` into a Nix profile;
both persist in Podman volumes.

Then, once:

1. Log in to Claude Code in the `manager` tab when it asks. Later renewals: Sign in (I) in the
   Neomoon menu.
2. For GitHub access, run `gh auth login` in a container shell (`neom shell`) with a
   fine-grained token limited to the repositories the user chooses. Its state persists.
3. Add repositories on the host: `neom clone <url> [name]` (bare clones in `~/claude/.bare`).
4. Open Neomoon: `neom emacs`. Its first start installs Emacs into a Nix profile and takes
   a while; `claude-services logs emacs` in the `claude-emacs` container (`neom editor attach`)
   shows progress. A new host gets the plain configuration: stock Emacs, Neomoon menu on
   C-c c. See "Neomoon's configuration" in [`docs/operating.md`](operating.md) for the user's own.

Optional, host side:

```nu
neom host systemd add session  # neomoon.service: container and session without a graphical login
neom host systemd add  # neomoon-host.service: requests from the containers, supervision, the pin
neom host systemd add allow  # neomoon-ask and neomoon-sign: allow a permission request in a popup (the module installs them itself)
neom mechanic enable   # start the mechanic's container with the manager's
neom device gpu on     # pass /dev/dri at the next recreate
neom device kvm on     # pass /dev/kvm at the next recreate
```
