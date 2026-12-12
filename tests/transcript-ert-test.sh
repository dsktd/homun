#!/bin/sh
# The transcript's ERT files (every tests/el/claude-transcript-*-test.el), the interface keys, the
# phone's file set and its glyphs, the approvals, the log box, the trains and the work page, in `emacs -Q --batch'. The Emacs is HOMUN_GATE_EMACS, else the
# one of tests/el/emacs.nix (the ERT suite's).
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
emacs=${HOMUN_GATE_EMACS:-$(nix build --impure --no-link --print-out-paths -f tests/el/emacs.nix)/bin/emacs}
loads=""
for f in tests/el/claude-transcript-*-test.el tests/el/neomoon-iface-test.el tests/el/neomoon-diagram-test.el \
    tests/el/claude-phone-set-test.el tests/el/claude-remote-fonts-test.el \
    tests/el/claude-approve-test.el tests/el/neomoon-log-box-test.el tests/el/neomoon-trains-test.el \
    tests/el/neomoon-work-test.el; do
    loads="$loads -l $root/$f"
done
HOMUN_REAL_HOME=$HOME
export HOMUN_REAL_HOME
HOME=$(mktemp -d /var/tmp/homun-test-home-XXXXXX)
export HOME
trap 'rm -rf "$HOME"' EXIT
# shellcheck disable=SC2086
"$emacs" -Q --batch -L container/emacs -L container/emacs/widgetry -L container/emacs/apps -L container/emacs/widgetry/test \
    -L tests/el --eval '(defvar neomoon-layout-short-height 0)' $loads \
    --eval '(ert-run-tests-batch-and-exit t)'
