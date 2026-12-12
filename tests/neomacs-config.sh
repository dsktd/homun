#!/bin/sh
# claude-neomacs run: which NEOMOON_USER_CONFIG the plain Neomoon gets (run on demand).
# Runs the lines of container/services/claude-neomacs/run between its `neomoon config` markers.
set -u
run=$(dirname "$0")/../container/services/claude-neomacs/run
snip=$(sed -n '/^# neomoon config: begin/,/^# neomoon config: end/p' "$run")
nl='
'
[ -n "$snip" ] || { echo "FAIL: no neomoon config markers in $run" >&2; exit 1; }
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fails=0
# check <name> <expected: path or "unset"> <dir> [<variable the host's container has: NEOMOON_USER_CONFIG>]
check() {
	got=$(env "${4:-NEOMOON_USER_CONFIG}=$3" sh -c "$snip$nl"'echo "${NEOMOON_USER_CONFIG-unset}"')
	[ "$got" = "$2" ] && echo "ok: $1" || { echo "FAIL: $1: want $2, got $got" >&2; fails=1; }
}
mkdir -p "$tmp/doom" "$tmp/doomsub/neomoon" "$tmp/doomold/cockpit" "$tmp/doomboth/neomoon" "$tmp/doomboth/cockpit" "$tmp/plain"
echo '(doom! :ui)' >"$tmp/doom/init.el"
echo '(doom! :ui)' >"$tmp/doomsub/init.el"
echo '(doom! :ui)' >"$tmp/doomold/init.el"
echo '(doom! :ui)' >"$tmp/doomboth/init.el"
echo ';; c' >"$tmp/doomsub/neomoon/init.el"
echo ';; old' >"$tmp/doomold/cockpit/init.el"
echo ';; new' >"$tmp/doomboth/neomoon/init.el"
echo ';; old' >"$tmp/doomboth/cockpit/init.el"
echo ';; plain' >"$tmp/plain/init.el"
check "Doom directory without neomoon/init.el is unset" unset "$tmp/doom"
check "Doom directory with neomoon/init.el uses it" "$tmp/doomsub/neomoon" "$tmp/doomsub"
check "Doom directory with only cockpit/init.el still uses it" "$tmp/doomold/cockpit" "$tmp/doomold"
check "neomoon/init.el wins over cockpit/init.el" "$tmp/doomboth/neomoon" "$tmp/doomboth"
check "plain directory is kept" "$tmp/plain" "$tmp/plain"
check "the variable of a container made before the rename is read" "$tmp/plain" "$tmp/plain" NEOMOON_COCKPIT_CONFIG
check "the oldest variable name is read" "$tmp/plain" "$tmp/plain" HOMUN_COCKPIT_CONFIG
got=$(env -u NEOMOON_USER_CONFIG -u NEOMOON_COCKPIT_CONFIG -u HOMUN_COCKPIT_CONFIG sh -c "$snip$nl"'echo "${NEOMOON_USER_CONFIG-unset}"')
[ "$got" = unset ] && echo "ok: unset stays unset" || { echo "FAIL: unset: got $got" >&2; fails=1; }
exit $fails
