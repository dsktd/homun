# Troubleshooting

Start with `neom doctor`, then `neom container show`, `podman ps` and
`podman logs claude-manager`.

**`neom session attach` shows a shell or nothing, not Claude Code.** Check the container first:

1. `neom container show`, then `podman logs claude-manager`.
2. `neom session attach` attaches to the container's main process (`container/start.sh`, which
   runs `claude`); if this shows Claude Code, the container is fine.
3. If the container keeps exiting, read `podman logs claude-manager`: the entrypoint could not
   install Claude Code (network), or another session holds the role lock
   (`~/.claude/<role>.lock`, "a manager session is already running").

**A session does not resume.** `container/start.sh` picks the conversation in this order: the id
pinned in `~/.claude/<role>-session`, else the last prompt in `~/.claude/history.jsonl` whose
project is the start directory, else `claude --continue`, else a fresh session.
`~/claude/.services/manager/start.log` shows which was used (`start.sh: claude --resume`,
`refused ...`, `rotating ...`). Usual causes: the state directory `~/.local/share/claude/claude`
is missing, empty or was moved (transcripts are stored per absolute project path, so a changed
home or root path orphans them); the pin names a session pinned to another role, which is
refused; the marker `~/claude/.services/manager/session-rotate` exists and a large transcript
was rotated into a new session on purpose. Do not edit the pin or transcripts without the
user's say-so.

**A stale clone.** The launcher runs from the checkout its `neom` symlink points to, and the
containers mount _that_ checkout's `container/`. Pulling or editing another clone changes
nothing.

1. Find the checkout in use: `ls -l (which neom)`, then `git -C <checkout> log -1` and
   `git -C <checkout> status`.
2. The checkout follows the pin (`~/.config/neomoon/pin`, written by a home-manager switch) and is
   moved by the host service only while it has no uncommitted changes and no unpublished commits;
   `neom host show` prints the pin, the checked-out commit and why it was not moved.
   `neom host sync force` moves it over local commits: discarding them is the user's call, so
   ask first. On a `just install` host, `just update` pulls with `--ff-only` instead.
3. After the checkout moved, the host service builds and rolls (`journalctl --user -u
neomoon-host`, `~/claude/.services/update/stage.log`); `neom container restart` for
   a change of plan. Restarts requested from inside are only granted for a clean checkout at
   the pinned commit.
4. `neom image show` tells a staged image from the running one.
