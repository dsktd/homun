#!/bin/sh
# Cost of opening a transcript and loading older turns (tests/bench/transcript-open-bench.el),
# on a byte-compiled copy of container/emacs.  BENCH_SESSION: a session file to cut (default:
# the first big real one).  Output: times on stdout.
set -eu
root=$(cd "$(dirname "$(readlink -f "$0")")/../.." && pwd)
emacs=$(nix build --impure --no-link --print-out-paths -f "$root/tests/el/emacs.nix")/bin/emacs
work=$(mktemp -d /var/tmp/homun-bench-XXXXXX)
NEOMOON_BENCH_HOME=$HOME
export NEOMOON_BENCH_HOME
trap 'rm -rf "$work"' EXIT
cp -r "$root/container/emacs" "$work/el"
cd "$work/el"
"$emacs" -Q --batch -L . -L widgetry --eval '(setq byte-compile-warnings nil)' \
    -f batch-byte-compile ./*.el widgetry/*.el >/dev/null 2>&1 || true
HOME=$work/home
mkdir -p "$HOME"
export HOME
"$emacs" -Q --batch -L . -L widgetry -L "$root/tests/bench" -l transcript-open-bench \
    --eval '(bench-open-main)' 2>&1
