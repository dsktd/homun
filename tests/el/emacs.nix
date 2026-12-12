# The Emacs of the ERT suite (tests/el/run.sh) and of the gate's Elisp checks (bin/homun-gate):
# the cockpit's plain Emacs (pgtk, for SVG) with the packages the phone's client set needs
# (clientDeps in container/neomoon-gateway/client.go) plus magit, evil (the evil state tests
# require it) and org-super-agenda (the Agenda page's grouping); no Doom.
(import (builtins.getFlake "nixpkgs") { }).emacs-pgtk.pkgs.withPackages (e: [
  e.consult
  e.markdown-mode
  e.timeout
  e.compat
  e.cond-let
  e.llama
  e.magit
  e.magit-section
  e.evil
  e.org-super-agenda
])
