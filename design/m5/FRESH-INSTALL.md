# M5: the fresh-install test

The check for the MVP sentence: a stranger with Nix and Podman runs one documented command and gets
Neomoon with one primary agent. Run it on a clean user account or VM, twice: the second time across
an update and a restart. Every step is Nushell on the host.

## Before

- A new Linux user (not root) with rootless Podman (`podman info` answers, `podman run --rm
docker.io/library/alpine true` works), Nix with flakes, Nushell, a Wayland session for step 5.
- Nothing from the maintainer's account: no `~/.config/claude`, `~/.config/neomoon`, `~/claude`,
  no home-manager module, no Doom directory. Check: `ls ~/.config/claude ~/.config/neomoon ~/claude`
  lists nothing.
- A Claude account to log in with. GitHub is not needed.

## Steps

| #   | Do                                                                                                                                                                                              | Look for                                                                                                                                                                                       |
| --- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 1   | `nix run github:dsktd/homun -- session attach`                                                                                                                                                  | `image claude does not exist yet; building it`, a podman build (minutes), then Claude Code in this terminal. No prompt for a host name, path, token or config file.                            |
| 2   | Log in to Claude Code when it asks.                                                                                                                                                             | It reaches the prompt; the first turn arms the scheduler monitor without errors.                                                                                                               |
| 3   | Detach with C-p C-q. `podman ps --format '{{.Names}}'`                                                                                                                                          | `claude-manager` and `claude-emacs` only: no `claude-mechanic` or other role.                                                                                                                  |
| 4   | `nix run github:dsktd/homun --` (bare: status and menu)                                                                                                                                         | `containers: manager running, editor running`; doctor counts with `0 fail`. Press nothing, or `3` for the doctor table.                                                                        |
| 5   | `nix run github:dsktd/homun -- emacs`                                                                                                                                                           | A frame; the first start builds Emacs (`podman exec claude-emacs claude-services logs emacs`). Plain Emacs with the Neomoon menu on C-c c; no Doom errors, no mechanic, phone or ntfy entries. |
| 6   | In the frame: open the manager's transcript, type a message in compose, send.                                                                                                                   | The message reaches the manager (its reply shows in the transcript).                                                                                                                           |
| 7   | Ask the manager to spawn a small background agent.                                                                                                                                              | A row on the board under `claude-manager`; it finishes.                                                                                                                                        |
| 8   | Ask for something that needs a permission prompt; answer it.                                                                                                                                    | The prompt in the terminal or Neomoon; denying from Neomoon works.                                                                                                                             |
| 9   | `nu <checkout>/tests/fresh-install/check.nu "nix run github:dsktd/homun --"` (fetch the file with `nix shell nixpkgs#git -c git clone https://github.com/dsktd/homun /tmp/neomoon-check` first) | Every row `pass`, `0 failed`.                                                                                                                                                                  |

## Second run: update and restart

| #   | Do                                                                         | Look for                                                                       |
| --- | -------------------------------------------------------------------------- | ------------------------------------------------------------------------------ |
| 10  | `nix run --refresh github:dsktd/homun -- container restart`                | The containers recreate; the manager resumes the same session.                 |
| 11  | Reboot (or log out and in). `nix run github:dsktd/homun -- session attach` | The same session resumes; no stale Wayland socket warning that does not clear. |
| 12  | Step 9 again.                                                              | All `pass`.                                                                    |

## Record

For each failed step: the step number, what showed, `nix run github:dsktd/homun -- doctor` output and
`podman logs claude-manager | last 50`. File it with `neom report` only if a report repo is set;
else paste it to the manager.
