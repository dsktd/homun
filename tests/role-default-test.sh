#!/bin/sh
# The safe worker default of a role key with no manifest (container/role-manifest.sh and the first
# prompt and working directory of container/start.sh), run alone with its paths in a temp dir:
# no services, no update rights, no wake channel or watcher, its own workspace, a prompt to wait.
# Run it alone: sh tests/role-default-test.sh
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d --suffix -role-default-test); trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok   $*"; }

role=scout
ROLES_FILE="$here/container/roles.json" NEOMOON_ROLES_DIR="$tmp/none" . "$here/container/role-manifest.sh"
[ "$m_services" = false ] && [ "$m_update" = false ] || fail "rights: services=$m_services update=$m_update"
[ -z "$m_chan_plugin$m_watch$m_workdir$m_prompt$m_settings" ] \
	|| fail "extras: chan=$m_chan_plugin watch=$m_watch workdir=$m_workdir prompt=$m_prompt"
ok "manifest defaults: no services, no update, no channel, watcher, workdir or prompt"

# the block of start.sh from the first prompt to the end of the working directory
sed -n '/^prompt=\$m_prompt/,/^fi$/p;/^# The working directory/,/^fi$/p' "$here/container/start.sh" >"$tmp/block.sh"
printf 'echo "$PWD"; echo "$prompt"\n' >>"$tmp/block.sh"
grep -q 'cd "\$wd"' "$tmp/block.sh" || fail "block not found in start.sh"
mkdir -p "$tmp/home/claude" "$tmp/opt"
out=$(cd / && HOME="$tmp/home" here="$tmp/opt" role=$role m_prompt='' m_workdir='' m_seat=container sh "$tmp/block.sh")
[ "$(echo "$out" | head -n1)" = "$tmp/home/claude/scout" ] || fail "workdir: $out"
ok "workdir: its own workspace ~/claude/<key>"
echo "$out" | grep -q "no services, no update rights, no channel of the user's words" \
	&& echo "$out" | grep -q "wait for the user" || fail "prompt: $out"
ok "first prompt: says it is a worker without rights and to wait"

mkdir -p "$tmp/opt/scout" && : >"$tmp/opt/scout/CLAUDE.md"
out=$(cd / && HOME="$tmp/home" here="$tmp/opt" role=$role m_prompt='' m_workdir='' m_seat=container sh "$tmp/block.sh")
echo "$out" | grep -q "read your guide's wake protocol" || fail "guided prompt: $out"
ok "a role with a guide of its own is pointed at it"
