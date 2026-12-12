#!/bin/sh
# The in-container role registry the entrypoint writes (container/entrypoint.sh, the merge into
# /dev/shm/homun/roles.json), run alone with its paths in a temp dir: identities and host-local
# files rename built-in roles, and a host-local file with a new key adds a role like a built-in one.
# Run it alone: sh tests/roles-merge-test.sh
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d --suffix -roles-merge-test); trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok   $*"; }

# the merge block of the entrypoint, from the identities path to the ROLES_FILE export
sed -n '/^ids="\$HOME\/claude\/.services\/identities\/roles.json"/,/export ROLES_FILE=/p' "$here/container/entrypoint.sh" \
	| sed -e "s#/opt/homun/#$tmp/opt/#g" -e "s#/dev/shm/homun#$tmp/shm#g" -e "s#/tmp/roles\.#$tmp/roles.#g" >"$tmp/merge.sh"
[ -s "$tmp/merge.sh" ] || fail "merge block not found in entrypoint.sh"

mkdir -p "$tmp/opt" "$tmp/home/claude/.services/identities" "$tmp/local"
echo '{"manager": {"name": "Manager", "status": "active", "emoji": "", "colour": [1, 2, 3], "job": "j"}}' >"$tmp/opt/roles.json"
echo '{"manager": {"name": "Boss", "job": "ignored"}}' >"$tmp/home/claude/.services/identities/roles.json"
echo '{"emoji": "B", "model": "local", "subagents": {"name": "bits"}}' >"$tmp/local/manager.json"
echo '{"emoji": "S", "job": "looks", "container": true, "primary": true}' >"$tmp/local/scout.json"

HOME="$tmp/home" HOMUN_ROLES_DIR="$tmp/local" sh "$tmp/merge.sh" 2>"$tmp/err" || true
[ -s "$tmp/shm/roles.json" ] || fail "no merged registry written"
q() { jq -c "$1" "$tmp/shm/roles.json"; }

[ "$(q '.manager')" = '{"name":"Boss","status":"active","emoji":"B","colour":[1,2,3],"job":"j","subagents":{"name":"bits"}}' ] \
	|| fail "built-in: $(q .manager)"
ok "built-in: identities and host-local files lay name, emoji, colour and subagents only"

[ "$(q '.scout.name')" = '"scout"' ] && [ "$(q '.scout.job')" = '"looks"' ] \
	&& [ "$(q '.scout.seat')" = '{"kind":"container","name":"homun-scout"}' ] \
	|| fail "new role: $(q .scout)"
ok "new key: added with its fields, its key as name, container true as its seat"

[ "$(q '.scout.primary')" = null ] && grep -q "scout.json: refused its \`primary\`" "$tmp/err" \
	|| fail "second primary: $(q .scout) $(cat "$tmp/err")"
ok "a host file's primary is refused with a message and dropped"
