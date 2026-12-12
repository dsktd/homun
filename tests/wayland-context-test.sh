#!/bin/sh
# core/neomoon-wayland against headless compositors (nothing is drawn on a desktop): through its
# socket a client still sees the compositor but none of the privileged globals; a compositor
# without wp_security_context_manager_v1 gets no socket and exit 3.
# Run it alone: sh tests/wayland-context-test.sh. $NEOMOON_WAYLAND names a built binary, else
# cargo builds the crate; sway, weston and wayland-info come from nixpkgs.
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d /tmp/nwl.XXXXXX)
pids=
trap 'kill $pids 2>/dev/null; rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok   $*"; }

bin=${NEOMOON_WAYLAND:-}
if [ -z "$bin" ]; then
	nix shell nixpkgs#cargo nixpkgs#rustc nixpkgs#gcc -c \
		cargo build --quiet --release --manifest-path "$here/core/neomoon-wayland/Cargo.toml" --target-dir "$tmp/target"
	bin=$tmp/target/release/neomoon-wayland
fi
tool() { nix build --no-link --print-out-paths "nixpkgs#$1" | head -n 1; }
sway=$(tool sway)/bin/sway
weston=$(tool weston)/bin/weston
info=$(tool wayland-utils)/bin/wayland-info

# Never a nested compositor on a real display: headless backends, a runtime directory of its own
unset DISPLAY WAYLAND_DISPLAY SWAYSOCK
export XDG_RUNTIME_DIR=$tmp/run
mkdir -m 700 "$XDG_RUNTIME_DIR" "$tmp/ctx"
await() { i=0; while [ ! -S "$1" ]; do i=$((i + 1)); [ $i -lt 100 ] || fail "no socket $1: $(cat "$tmp"/*.log)"; sleep 0.1; done; }
globals() { WAYLAND_DISPLAY=$1 "$info" 2>&1 | sed -n "s/^interface: '\([^']*\)'.*/\1/p" | sort -u; }

: > "$tmp/sway.conf"
WLR_BACKENDS=headless WLR_RENDERER=pixman WLR_LIBINPUT_NO_DEVICES=1 "$sway" -c "$tmp/sway.conf" > "$tmp/sway.log" 2>&1 &
sway_pid=$!; pids="$pids $sway_pid"
await "$XDG_RUNTIME_DIR/wayland-1"
export WAYLAND_DISPLAY=wayland-1

"$bin" probe || fail "probe: sway has the protocol"
ok "probe finds the protocol"

globals wayland-1 > "$tmp/raw"
grep -qx zwlr_virtual_pointer_manager_v1 "$tmp/raw" || fail "the raw socket should offer the virtual pointer: $(cat "$tmp/raw")"

sock=$tmp/ctx/wayland-0
"$bin" serve "$sock" > "$tmp/serve.log" 2>&1 &
serve_pid=$!; pids="$pids $serve_pid"
await "$sock"
globals "$sock" > "$tmp/filtered"
grep -qx wl_compositor "$tmp/filtered" || fail "the filtered socket does not answer: $(cat "$tmp/filtered")"
grep -qx xdg_wm_base "$tmp/filtered" || fail "no xdg_wm_base behind the filtered socket"
for g in zwlr_virtual_pointer_manager_v1 zwp_virtual_keyboard_manager_v1 zwlr_screencopy_manager_v1 \
	ext_image_copy_capture_manager_v1 zwlr_layer_shell_v1 zwp_input_method_manager_v2 \
	ext_session_lock_manager_v1 zwlr_foreign_toplevel_manager_v1 zwlr_output_manager_v1 wp_security_context_manager_v1; do
	if grep -qx "$g" "$tmp/filtered"; then fail "$g is offered behind the filtered socket"; fi
done
ok "the filtered socket hides the privileged globals"
# The doctor's reader (container/wayland-globals) sees what wayland-info sees
seen() { python3 -I "$here/container/wayland-globals" "$1" | sort -u; }
[ "$(seen "$sock")" = "$(cat "$tmp/filtered")" ] || fail "wayland-globals and wayland-info differ on the filtered socket"
[ "$(seen "$XDG_RUNTIME_DIR/wayland-1")" = "$(cat "$tmp/raw")" ] || fail "wayland-globals and wayland-info differ on the raw socket"
ok "wayland-globals lists the same globals as wayland-info"
[ "$(ls "$tmp/ctx")" = wayland-0 ] || fail "left more than the socket: $(ls "$tmp/ctx")"

# A second run replaces the socket in place and the first one's exit leaves the new one alone
"$bin" serve "$sock" > "$tmp/serve2.log" 2>&1 &
serve2_pid=$!; pids="$pids $serve2_pid"
i=0; while ! grep -q "security context" "$tmp/serve2.log"; do i=$((i + 1)); [ $i -lt 100 ] || fail "the second run did not take over"; sleep 0.1; done
kill "$serve_pid"; wait "$serve_pid" 2>/dev/null || true
globals "$sock" | grep -qx wl_compositor || fail "the replaced socket does not answer"
ok "a restart replaces the socket in place"

# The compositor goes away: the helper exits non-zero and takes its socket with it
kill "$sway_pid"; wait "$sway_pid" 2>/dev/null || true
rc=0; wait "$serve2_pid" || rc=$?
[ "$rc" = 1 ] || fail "exit $rc after the compositor went away: $(cat "$tmp/serve2.log")"
[ ! -e "$sock" ] || fail "the dead socket is still there"
ok "the compositor's exit ends the helper and removes the socket"

# No protocol: no socket (weston has no security context)
"$weston" --backend=headless --renderer=pixman --socket=plain > "$tmp/weston.log" 2>&1 &
pids="$pids $!"
await "$XDG_RUNTIME_DIR/plain"
export WAYLAND_DISPLAY=plain
if globals plain | grep -qx wp_security_context_manager_v1; then
	echo "skip weston now has the protocol: the fail-closed case needs another compositor"
else
	rc=0; "$bin" probe 2> /dev/null || rc=$?
	[ "$rc" = 3 ] || fail "probe exit $rc without the protocol"
	rc=0; "$bin" serve "$sock" 2> "$tmp/none.log" || rc=$?
	[ "$rc" = 3 ] || fail "serve exit $rc without the protocol: $(cat "$tmp/none.log")"
	[ -z "$(ls "$tmp/ctx")" ] || fail "a socket without the protocol: $(ls "$tmp/ctx")"
	ok "without the protocol: exit 3 and no socket"
fi
echo "wayland-context-test: all passed"
