#!/bin/sh
# The render core's key index, re-entrancy, enter and check (tests/el/neomoon-view-core-test.el), in
# `emacs -Q --batch'. Fast (about a second); HOMUN_BENCH=1 adds the 5,000 node budget (release-check
# sets it). The Emacs is HOMUN_GATE_EMACS, else the one `homun-gate' uses.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
emacs=${HOMUN_GATE_EMACS:-}
if [ -z "$emacs" ]; then
    emacs=$(python3 -c '
import importlib.machinery, importlib.util, sys
l = importlib.machinery.SourceFileLoader("gate", sys.argv[1])
m = importlib.util.module_from_spec(importlib.util.spec_from_loader("gate", l)); l.exec_module(m)
from pathlib import Path
print(m.suite_emacs(Path(sys.argv[2])))' "$root/bin/homun-gate" "$root")
fi
cd "$root"
tmp=$(mktemp -d /var/tmp/neomoon-view-core-XXXXXX)
trap 'rm -rf "$tmp"' EXIT
# byte-compiled as in the cockpit (zero warnings), so the bench times code, not macroexpansion
cp container/emacs/neomoon-view.el "$tmp/"
HOME=$tmp "$emacs" -Q --batch -L container/emacs --eval '(setq byte-compile-error-on-warn t)' \
    -f batch-byte-compile "$tmp/neomoon-view.el"
HOME=$tmp HOMUN_BENCH=${HOMUN_BENCH-1} "$emacs" -Q --batch \
    -L "$tmp" -L container/emacs -L container/emacs/widgetry -L container/emacs/apps -L tests/el \
    -l tests/el/neomoon-view-core-test.el -f ert-run-tests-batch-and-exit
