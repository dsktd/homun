#!/bin/sh
# The live worktree (lib/live.nu) against a throwaway source repository and HOME: a `git worktree
# prune` run where the worktree's path is not visible (a container) must not unregister it, and a
# worktree that did lose its registration is registered again in place by the next sync instead of
# staying held. Nothing real is touched. Run it alone: sh tests/live-test.sh
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d --suffix -homun-live-test); trap 'rm -rf "$tmp"' EXIT
bad=0
fail() { echo "FAIL: $*" >&2; bad=1; }
ok() { echo "ok   $*"; }

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
unset XDG_STATE_HOME XDG_DATA_HOME
# No podman in a container: the fake answers the editor health check
mkdir "$tmp/bin" "$tmp/state"; ln -s "$here/tests/fake" "$tmp/bin/podman"
export PATH="$tmp/bin:$PATH" FAKE_LOG=$tmp/log FAKE_STATE=$tmp/state
export HOME=$tmp/home HOMUN_LIVE_SRC=$tmp/src
src=$tmp/src; live=$HOME/.local/share/neomoon/live

# The smallest tree the gates (bin/homun-gate) pass: the sync is under test here, not the gates
# As on a host: the source is itself a worktree of a bare clone, which holds every registration
git init -q --bare "$tmp/bare.git"
git -C "$tmp/bare.git" worktree add -q --orphan -b main "$src"
mkdir -p "$src/container" "$src/bin" "$src/lib" "$HOME"
for f in container/entrypoint.sh container/start.sh bin/tool.sh lib/part.sh; do echo ': ok' > "$src/$f"; done
commit() { git -C "$src" add -A; git -C "$src" commit -q -m "$1"; git -C "$src" rev-parse HEAD; }
echo one > "$src/container/changes"; echo x > "$src/container/goes"
A=$(commit a)

live() { nu -c "use $here/lib/live.nu; live $1"; }
state() { live "sync | get state"; }
# What a container does: the same repository, but the worktree's path does not exist there
prune_blind() { mv "$live" "$live.away"; git -C "$src" worktree prune; mv "$live.away" "$live"; }
at() { git -C "$live" rev-parse HEAD 2>&1 || true; }

live "set true"
[ "$(state)" = on ] || fail "the first sync left $(live 'read | to json -r')"
[ "$(at)" = "$A" ] || fail "the worktree is not at the first commit: $(at)"

# --- a prune that cannot see the worktree leaves it registered ---
prune_blind
[ "$(at)" = "$A" ] && ok "a new live worktree survives git worktree prune" || fail "git worktree prune unregistered the new live worktree: $(at)"

# --- the incident: the registration is gone, main moves on ---
rm -rf "$tmp/bare.git/worktrees/live"
git -C "$live" rev-parse HEAD >/dev/null 2>&1 && fail "the test did not unregister the worktree"
inode=$(stat -c %i "$live/container")
echo two > "$src/container/changes"; rm "$src/container/goes"; echo y > "$src/container/comes"
B=$(commit b)
[ "$(state)" = on ] || fail "an unregistered worktree stays $(live 'read | to json -r')"
[ "$(at)" = "$B" ] || fail "the unregistered worktree did not advance: $(at)"
[ "$(cat "$live/container/changes")" = two ] && [ -e "$live/container/comes" ] && [ ! -e "$live/container/goes" ] \
	|| fail "the healed worktree does not hold the new tree"
[ -z "$(git -C "$live" status --porcelain 2>&1)" ] || fail "the healed worktree is not clean: $(git -C "$live" status --porcelain 2>&1 | head -3)"
# The containers bind-mount <live>/container: the directory itself must stay, not a renamed copy
[ "$(stat -c %i "$live/container")" = "$inode" ] || fail "the mounted directory was replaced"
[ "$bad" = 0 ] && ok "an unregistered live worktree is registered again in place and advances"

# --- and it is protected again, also through the next ordinary advance ---
prune_blind
[ "$(at)" = "$B" ] || fail "git worktree prune unregistered the healed worktree: $(at)"
echo three > "$src/container/changes"
C=$(commit c)
[ "$(state)" = on ] && [ "$(at)" = "$C" ] || fail "the healed worktree did not advance again: $(at)"
prune_blind
[ "$(at)" = "$C" ] && ok "a healed and an advanced worktree survive git worktree prune" || fail "git worktree prune unregistered the advanced worktree: $(at)"

exit "$bad"
