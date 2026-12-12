#!/bin/sh
# Per-command cost of movement in Neomoon buffers (tests/bench/movement-bench.el), on a
# byte-compiled copy of container/emacs.  BENCH_N commands per buffer (default 400),
# BENCH_TRANSCRIPTS real sessions (default 40).  Output: a ranked table on stdout.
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
"$emacs" -Q --batch -L . -L widgetry -L "$root/tests/bench" -l movement-bench \
    --eval '(bench-main)' 2>&1
