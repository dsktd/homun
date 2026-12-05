#!/bin/sh
# Redisplay while holding scroll through a 500-message transcript (tests/bench/transcript-scroll.el),
# on a byte-compiled copy of container/emacs.  A batch Emacs lays out nothing, so this runs a
# terminal Emacs under a pty.  Output: the bench's lines on stdout.
set -eu
root=$(cd "$(dirname "$(readlink -f "$0")")/../.." && pwd)
emacs=$(nix build --impure --no-link --print-out-paths -f "$root/tests/el/emacs.nix")/bin/emacs
work=$(mktemp -d /var/tmp/homun-bench-XXXXXX)
trap 'rm -rf "$work"' EXIT
cp -r "$root/container/emacs" "$work/el"
cd "$work/el"
"$emacs" -Q --batch -L . -L widgetry --eval '(setq byte-compile-warnings nil)' \
    -f batch-byte-compile ./*.el widgetry/*.el >/dev/null 2>&1 || true
HOME=$work/home
mkdir -p "$HOME"
export HOME TERM=xterm-256color
out=$work/out.txt
script -qec "stty rows 50 cols 160; $emacs -Q -nw -L . -L widgetry -l $root/tests/bench/transcript-scroll.el \
    --eval '(progn (transcript-scroll-bench \"$out\") (kill-emacs))'" /dev/null >/dev/null 2>&1 || true
cat "$out"
