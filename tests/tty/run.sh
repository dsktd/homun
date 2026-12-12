#!/bin/sh
# Click and drag widgetry widgets in a 50x30 terminal Emacs under a pty, with xterm SGR mouse reports
# (tests/tty/mouse.py, tests/tty/widgets.el).  Prints "ok" or "FAIL" per gesture, then the screen;
# exits 1 on any FAIL.  Slow (a minute or more): a live run, not part of the gate.
# usage: tests/tty/run.sh [button toggle slider meter selector]...
set -eu
root=$(cd "$(dirname "$(readlink -f "$0")")/../.." && pwd)
emacs=$(nix build --impure --no-link --print-out-paths -f "$root/tests/el/emacs.nix")/bin/emacs
out=$(python3 -I "$root/tests/tty/mouse.py" "$emacs" "$root" "$@")
printf '%s\n' "$out"
! printf '%s\n' "$out" | grep -q '^FAIL'
