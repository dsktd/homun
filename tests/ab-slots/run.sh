#!/bin/sh
# The A/B Neomacs slots end to end, on demand (about a minute; not in the fast gate):
#
#   sh tests/ab-slots/run.sh
#
# Two GNU Emacs daemons (tests/el/emacs.nix, with neomacs-shim.el so Neomoon takes them for
# Neomacs) stand in for slot a (claude-neomacs) and slot b (claude-neomacs-b), each started as
# its service's run does (container/services/claude-neomacs/init.el, NEOMOON_SLOT, NEOMOON_SLOT_DIR,
# its own socket) under a throwaway HOME, so the real ~/claude/.services and the user's
# editor are never touched. container/editor-socket writes editor/use and the links; calls go
# through the rpc router (built from core/), bin/neom-emacs and the MCP server's Daemon. Checks:
#   1 an agent's call (neom-emacs default and --target dev, emacs.py, rpc call --target dev)
#     reaches b, never a;
#   2 the dev guard refuses when both links name one slot, and says noserver while b is down;
#   3 a live reload of the active slot runs in dev twice, then its smoke test, then reaches a;
#   4 editor/use b swaps the links, b goes active (alarms, the user's words) and a quiet within
#     the slot poll, and the compose draft typed in a shows up in b;
#   5 the wisps follow: allowed on the active slot only.
# Exit 0 when all pass; FAIL lines and the daemons' logs otherwise. KEEP=1 keeps the temp dir.
set -u
here=$(cd "$(dirname "$0")/../.." && pwd)
tmp=$(mktemp -d /var/tmp/neomoon-ab-slots-XXXXXX)
pids=""
cleanup() {
	for p in $pids; do kill "$p" 2>/dev/null; done
	[ -n "${KEEP:-}" ] && echo "kept $tmp" || rm -rf "$tmp"
}
trap cleanup EXIT INT TERM
bad=0
fail() { echo "FAIL $*"; bad=1; }
ok() { echo "ok   $*"; }

echo "building the test Emacs and the rpc router..."
emacs=$(nix build --impure --no-link --print-out-paths -f "$here/tests/el/emacs.nix")/bin/emacs || exit 1
crate=$(echo "$here"/core/*/Cargo.toml)
nix shell nixpkgs#cargo nixpkgs#gcc -c cargo build -q --release --manifest-path "$crate" || exit 1
target=$(nix shell nixpkgs#cargo -c cargo metadata -q --format-version 1 --no-deps --manifest-path "$crate" |
	python3 -c 'import json,sys; print(json.load(sys.stdin)["target_directory"])')
daemon=$(basename "$(dirname "$crate")")
mkdir -p "$tmp/bin"
ln -s "$target/release/$daemon" "$tmp/bin/$daemon"
printf '#!/bin/sh\nexec %s rpc call "$@"\n' "$tmp/bin/$daemon" >"$tmp/bin/rpc"
chmod +x "$tmp/bin/rpc"
ln -s "$(dirname "$emacs")/emacsclient" "$tmp/bin/emacsclient"

export HOME="$tmp/home"
S=$HOME/claude/.services
mkdir -p "$S/claude-neomacs" "$S/claude-neomacs-b"
# ert smoke finds tests/el in the launcher tree: this checkout
export NEOMOON_LAUNCHER="$here" PATH="$tmp/bin:$PATH" NEOMOON_CONF="$here/container/emacs" CLAUDE_EMACS_CONF="$here/container/emacs"
unset CLAUDE_CODE_CHILD_SESSION NEOMOON_EMACS_TARGET NEOMOON_BUS_DIR NEOMOON_ROOT
BUS=$S/bus/editor/rpc

# slot NAME DIR: start the daemon as the service's run would (its exec line, our Emacs)
start() {
	dir=$S/$2
	mkdir -p "$dir/state/emacs" "$dir/state/run"
	chmod 700 "$dir/state/run" "$dir"
	printf '%s\n' "$emacs" >"$dir/bin"
	NEOMOON_SLOT=$1 NEOMOON_SLOT_DIR=$dir XDG_STATE_HOME=$dir/state XDG_RUNTIME_DIR=$dir/state/run \
		"$emacs" -q --init-directory="$dir/state/emacs" -l "$here/tests/ab-slots/neomacs-shim.el" \
		-l "$here/container/services/claude-neomacs/init.el" --fg-daemon="$dir/socket" \
		>>"$dir/log" 2>&1 &
	pids="$pids $!"
	eval "pid_$1=$!"
}
# wait_for SECONDS COMMAND...: poll until COMMAND succeeds
wait_for() {
	n=$(($1 * 5)); shift
	while [ "$n" -gt 0 ]; do "$@" >/dev/null 2>&1 && return 0; n=$((n - 1)); sleep 0.2; done
	return 1
}
# ev SLOTDIR FORM: evaluate in a test daemon (our own sockets only)
ev() { emacsclient -s "$S/$1/socket" --eval "$2" 2>&1; }
# Serving: the registry is written during init, the socket only after it
served() { [ -s "$BUS/registry-$1.json" ] && [ -S "$S/$2/socket" ]; }
sock() { python3 -I "$here/container/editor-socket" "$@"; }
logs() { for d in claude-neomacs claude-neomacs-b; do echo "--- $d/log"; tail -n 30 "$S/$d/log"; done; }

sock use a >/dev/null 2>&1
start a claude-neomacs
start b claude-neomacs-b
if ! wait_for 120 served neomacs claude-neomacs || ! wait_for 60 served b claude-neomacs-b; then
	echo "FAIL the daemons did not serve the bus"; logs; exit 1
fi
ok "both slots serve the bus (a pid $pid_a, b pid $pid_b)"

# The pid of the daemon a call reached, through `daemon get view ping`
pid_of() { sed -n 's/.* pid \([0-9]*\).*/\1/p'; }
# Calls answered by a, counted in the shared eval log
a_calls() { cat "$S/emacs/eval-log.jsonl" 2>/dev/null | grep -c '"daemon":"neomacs"'; }

# --- 1: agents reach b, never a ---
before=$(a_calls)
got=$(CLAUDE_CODE_CHILD_SESSION=1 nu "$here/bin/neom-emacs" daemon get view ping | pid_of)
[ "$got" = "$pid_b" ] && ok "1 neom-emacs from an agent reaches b" || fail "1 neom-emacs from an agent reached $got"
got=$(nu "$here/bin/neom-emacs" --target dev daemon get view ping | pid_of)
[ "$got" = "$pid_b" ] && ok "1 neom-emacs --target dev reaches b" || fail "1 neom-emacs --target dev reached $got"
got=$(rpc --target dev daemon get view ping | pid_of)
[ "$got" = "$pid_b" ] && ok "1 rpc --target dev reaches b" || fail "1 rpc --target dev reached $got"
got=$(NEOMOON_EMACS_TARGET=dev python3 -I -c '
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location("e", sys.argv[1]); e = importlib.util.module_from_spec(spec); spec.loader.exec_module(e)
ok, body = e.Daemon().call(["daemon", "get", "view", "ping"]); print(body if ok else "error " + body)' \
	"$here/container/channels/homun/servers/emacs.py" | pid_of)
[ "$got" = "$pid_b" ] && ok "1 emacs.py dev call reaches b" || fail "1 emacs.py dev call reached $got"
[ "$(a_calls)" = "$before" ] && ok "1 a answered none of them" || fail "1 a answered $(($(a_calls) - before)) dev calls"
got=$(rpc daemon get view ping | pid_of)
[ "$got" = "$pid_a" ] && ok "1 a live call reaches a" || fail "1 a live call reached $got"

# --- 2: the dev guard ---
before=$(a_calls)
ln -sfn ../claude-neomacs "$S/editor/dev"
for how in "rpc --target dev" "nu $here/bin/neom-emacs --target dev"; do
	out=$($how daemon get view ping 2>&1) && fail "2 same slot: $how answered: $out" ||
		{ echo "$out" | grep -q refused && ok "2 same slot refused ($how)" || fail "2 same slot: $how said $out"; }
done
[ "$(a_calls)" = "$before" ] && ok "2 nothing reached a" || fail "2 a answered a refused call"
sock >/dev/null 2>&1  # any read restores the links
[ "$(readlink "$S/editor/dev")" = ../claude-neomacs-b ] || fail "2 links not restored"
kill "$pid_b"; wait_for 20 sh -c "! kill -0 $pid_b"
out=$(rpc --target dev daemon get view ping 2>&1) && fail "2 b down: answered $out" ||
	{ echo "$out" | grep -q '^noserver' && ok "2 b down: noserver" || fail "2 b down said $out"; }
out=$(nu "$here/bin/neom-emacs" --target dev daemon get view ping 2>&1); rc=$?
[ "$rc" = 2 ] && ok "2 b down: neom-emacs exits 2" || fail "2 b down: neom-emacs exit $rc: $out"
[ "$(a_calls)" = "$before" ] && ok "2 b down: nothing reached a" || fail "2 b down: a answered"
start b claude-neomacs-b
wait_for 120 served b claude-neomacs-b || { fail "b did not come back"; logs; exit 1; }

# --- 3: a live reload of the active slot is a promotion ---
file=neomoon-draft.el
out=$(rpc live reload files "$file" 2>&1); rc=$?
echo "$out" | head -1 | grep -q '^promoted: dev slot clean after 2 reloads' && [ "$rc" = 0 ] &&
	ok "3 live reload promoted: $(echo "$out" | head -1)" || fail "3 live reload ($rc): $out"
wait_for 30 sh -c "rpc live result | grep -q '\"state\":\"done\"'"
res=$(rpc live result 2>&1)
echo "$res" | grep -q "$file" && ok "3 a ran the reload" || fail "3 a's live result: $res"
res=$(rpc --target dev live result 2>&1)
echo "$res" | grep -q "$file" && ok "3 b ran it first" || fail "3 b's live result: $res"
# The active slot never runs the smoke tests itself
out=$(rpc ert smoke files "$file" 2>&1) && fail "3 a ran smoke tests: $out" || ok "3 a refuses smoke tests"

# --- 4: switch to b ---
# The compose box as the user has it open in each slot (claude-compose loads on first use)
ev claude-neomacs '(progn (require (quote claude-compose)) (with-current-buffer (claude-compose--buffer) (insert "draft from a")) nil)' >/dev/null
ev claude-neomacs-b '(progn (require (quote claude-compose)) (claude-compose--buffer) nil)' >/dev/null
sock use b >/dev/null 2>&1
[ "$(readlink "$S/editor/active") $(readlink "$S/editor/dev")" = "../claude-neomacs-b ../claude-neomacs" ] &&
	ok "4 links swapped" || fail "4 links: $(readlink "$S/editor/active") $(readlink "$S/editor/dev")"
t0=$(date +%s)
wait_for 8 sh -c "emacsclient -s $S/claude-neomacs/socket --eval neomoon-slot--state | grep -qx idle" &&
	ok "4 a quiet after $(($(date +%s) - t0)) s" || fail "4 a still $(ev claude-neomacs neomoon-slot--state)"
wait_for 8 sh -c "emacsclient -s $S/claude-neomacs-b/socket --eval neomoon-slot--state | grep -qx active" &&
	ok "4 b active" || fail "4 b still $(ev claude-neomacs-b neomoon-slot--state)"
inbox=$S/bus/manager/inbox.jsonl
n0=$(cat "$inbox" 2>/dev/null | wc -l)
ev claude-neomacs '(claude-bus-send "manager" "ab-test" "from a")' >/dev/null
ev claude-neomacs-b '(claude-bus-send "manager" "ab-test" "from b")' >/dev/null
grep -q 'from b' "$inbox" 2>/dev/null && ok "4 b sends alarms" || fail "4 b's alarm missing"
grep -q 'from a' "$inbox" 2>/dev/null && fail "4 a sent an alarm while quiet" || ok "4 a sends none"
ev claude-neomacs '(claude-bus-user-write "manager" "hi")' | grep -q 'development slot' &&
	ok "4 a refuses the user's words" || fail "4 a took the user's words"
want='"draft from a"'
draft='(with-current-buffer (claude-compose--buffer) (buffer-substring-no-properties (point-min) (point-max)))'
wait_for 15 sh -c "emacsclient -s $S/claude-neomacs-b/socket --eval '$draft' | grep -qx '$want'" &&
	ok "4 the draft carried over to b" || fail "4 b's draft: $(ev claude-neomacs-b "$draft")"

# --- 5: wisps ---
[ "$(ev claude-neomacs-b '(and (require (quote neomoon-wisp)) (neomoon-wisp--slot-ok-p) t)')" = t ] &&
	ok "5 wisps allowed on b" || fail "5 wisps not allowed on active b"
[ "$(ev claude-neomacs '(and (require (quote neomoon-wisp)) (neomoon-wisp--slot-ok-p) t)')" = nil ] &&
	ok "5 no wisps on a" || fail "5 wisps allowed on idle a"
[ "$(ev claude-neomacs '(if (memq (quote neomoon-wisp--slot-change) neomoon-slot-change-hook) t nil)')" = t ] &&
	ok "5 wisps follow the slot hook" || fail "5 neomoon-wisp--slot-change not on the hook"

[ "$bad" = 0 ] && echo "all ok" || logs
exit "$bad"
