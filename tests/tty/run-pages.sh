#!/bin/sh
# Open the real pages (board, transcript, compose, for-you, updates) with fixture data in a 50x30
# terminal Emacs under a pty and check them (tests/tty/pages.py).  A live run, not part of the gate.
# usage: tests/tty/run-pages.sh [board transcript compose for-you updates]...
set -eu
root=$(cd "$(dirname "$(readlink -f "$0")")/../.." && pwd)
emacs=$(nix build --impure --no-link --print-out-paths -f "$root/tests/el/emacs.nix")/bin/emacs
# pyte, a terminal emulator, reads back what the frame really shows
exec nix shell --impure --expr 'with import (builtins.getFlake "nixpkgs") {}; python3.withPackages (p: [p.pyte])' -c python3 -I "$root/tests/tty/pages.py" "$emacs" "$root" "$@"
