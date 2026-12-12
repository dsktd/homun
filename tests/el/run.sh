#!/bin/sh
# The ERT suite (tests/el plus the widgetry tests, or only the test files named as arguments),
# headless, with the Emacs of tests/el/emacs.nix (also the one bin/homun-gate byte-compiles with);
# no Doom, no daemon, a temp HOME. SEL is the ERT selector (default t). Focused run, also
# bin/neom-ert:
#   SEL='"regexp"' tests/el/run.sh tests/el/claude-tasks-test.el [more-test.el...]
set -eu
root=$(cd "$(dirname "$(readlink -f "$0")")/../.." && pwd)
# Some tests read repo files by relative path: the same result from any directory
cd "$root"
emacs=$(nix build --impure --no-link --print-out-paths -f "$root/tests/el/emacs.nix")/bin/emacs
loads=""
# A leading `slot a|b` (else $NEOMOON_SLOT) names the tree the default set belongs to: b is the
# new tree (tests/el-next), a and anything else the old one. Test files named as arguments win.
if [ "${1:-}" = slot ]; then
    NEOMOON_SLOT=${2:?slot a or b}
    shift 2
fi
if [ $# -eq 0 ]; then
    case "${NEOMOON_SLOT:-a}" in
    b) set -- "$root"/tests/el-next/*-test.el ;;
    *) set -- "$root"/tests/el/*-test.el "$root"/container/emacs/widgetry/test/*-test.el ;;
    esac
fi
for f in "$@"; do
    loads="$loads -l $(realpath "$f")"
done
# No test reaches a live spool: ~/claude/.services is a scratch dir under a temp HOME
HOMUN_REAL_HOME=$HOME
export HOMUN_REAL_HOME
HOME=$(mktemp -d /var/tmp/homun-test-home-XXXXXX)
export HOME
trap 'rm -rf "$HOME"' EXIT
# shellcheck disable=SC2086
"$emacs" -Q --batch -L "$root/container/emacs" -L "$root/container/emacs/widgetry" -L "$root/container/emacs/apps" \
    -L "$root/container/emacs/widgetry/test" -L "$root/tests/el" \
    -L "$root/container/emacs-next" -L "$root/container/emacs-next/apps" -L "$root/container/emacs-next/phone" -L "$root/container/emacs-next/remote" -L "$root/tests/el-next" \
    --eval '(defvar neomoon-layout-short-height 0)' $loads \
    --eval "(ert-run-tests-batch-and-exit ${SEL:-t})"
