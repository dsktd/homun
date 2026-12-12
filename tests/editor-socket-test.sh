#!/bin/sh
# container/editor-socket: the slots a (written neomacs) and b, gnu, and the default.
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
export HOME=$tmp/home
mkdir -p "$HOME/claude/.services/editor"
fail() { echo "FAIL: $*" >&2; exit 1; }
sock() { python3 -I "$here/container/editor-socket" 2>/dev/null; }
use() { python3 -I "$here/container/editor-socket" use "$1" >/dev/null 2>&1; }
[ "$(sock)" = "$HOME/claude/.services/claude-neomacs/socket" ] || fail "default is slot a"
use b
[ "$(cat "$HOME/claude/.services/editor/use")" = b ] || fail "use b writes b"
[ "$(sock)" = "$HOME/claude/.services/claude-neomacs-b/socket" ] || fail "b socket"
use a
[ "$(cat "$HOME/claude/.services/editor/use")" = neomacs ] || fail "use a writes neomacs"
[ "$(sock)" = "$HOME/claude/.services/claude-neomacs/socket" ] || fail "a socket"
use gnu
[ "$(sock)" = "$HOME/claude/.services/emacs/socket" ] || fail "gnu socket"
links() { echo "$(readlink "$HOME/claude/.services/editor/active") $(readlink "$HOME/claude/.services/editor/dev")"; }
[ "$(links)" = "../emacs ../claude-neomacs-b" ] || fail "gnu links: $(links)"
use b
[ "$(links)" = "../claude-neomacs-b ../claude-neomacs" ] || fail "b links: $(links)"
use a
[ "$(links)" = "../claude-neomacs ../claude-neomacs-b" ] || fail "a links: $(links)"
rm "$HOME/claude/.services/editor/dev"
sock >/dev/null
[ "$(links)" = "../claude-neomacs ../claude-neomacs-b" ] || fail "a read restores links"
if use c; then fail "use c accepted"; fi
echo ok
