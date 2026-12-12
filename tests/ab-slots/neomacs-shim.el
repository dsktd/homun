;;; neomacs-shim.el --- GNU Emacs standing in for a Neomacs slot  -*- lexical-binding: t -*-
;; Loaded before container/services/claude-neomacs/init.el by tests/ab-slots/run.sh: Neomoon
;; tells Neomacs by `neomacs--effect-set' (`neomoon-has' `neomacs'), so with it defined a plain
;; GNU daemon takes the slot code paths (bus name, slot registry, quiet gates).  No GPU calls.
(defun neomacs--effect-set (&rest _) nil)
;;; neomacs-shim.el ends here
