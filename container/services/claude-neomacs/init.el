;;; init.el --- claude-neomacs: Neomoon's Elisp in Neomacs, beside the GNU daemon -*- lexical-binding: t -*-
;; Loaded by run.  Everything this daemon writes stays in its service directory, so the GNU
;; daemon (service emacs) is never touched.
;; Slot b (claude-neomacs-b) loads this same file with NEOMOON_SLOT_DIR, its own directory:
;; its state, errors and settings stay there and it reads the bus as `b'.
(defconst neomoon-dir (or (and (getenv "NEOMOON_SLOT_DIR") (file-name-as-directory (getenv "NEOMOON_SLOT_DIR")))
                          (file-name-directory (or load-file-name default-directory))))
;; The plain configuration's packages (run's `neomoon' link)
(let ((default-directory (getenv "NEOMOON_SITE_LISP")))
  (when (and default-directory (file-directory-p default-directory))
    (add-to-list 'load-path default-directory)
    (normal-top-level-add-subdirs-to-load-path)
    ;; -q and a load-path added this late skip package activation: read each package's autoloads
    (dolist (f (file-expand-wildcards (expand-file-name "elpa/*/*-autoloads.el")))
      (load f t t))))
(defun neomoon-file (name) (expand-file-name name neomoon-dir))
;; Preset Neomoon's own paths (defvars keep a value set before they load)
(setq neomoon-elc-root (neomoon-file "elc/")
      claude-bus-reader (if (equal (getenv "NEOMOON_SLOT") "b") "b" "neomacs")
      claude-service-dir neomoon-dir
      claude-settings-file (neomoon-file "settings.eld")
      claude-errwatch-file (neomoon-file "errors.jsonl")
      neomoon-api-log-file (neomoon-file "api.log")
      neomoon-api-shot-dir (neomoon-file "shots/")
      neomoon-compile-dir (neomoon-file "compile/")
      neomoon-layout-state-file (neomoon-file "homun-layout-state.eld")
      neomoon-layout-saved-file (neomoon-file "homun-layout-saved.eld")
      claude-update-emacs-dir neomoon-dir
      neomoon-freeze-watch-log (neomoon-file "freeze-gaps.log"))
(load (expand-file-name "init" (or (getenv "NEOMOON_CONF") "/opt/homun/emacs")) nil t)
;; After a restart (not a deliberate quit) the frames come back: saved on exit, reopened here
(add-to-list 'load-path (or (getenv "NEOMOON_CONF") "/opt/homun/emacs"))
(when (require 'neomoon-frame-restore nil t)
  (neomoon-frame-restore-enable))
;; Record how this run ends, and tell the manager about the restart that led to it
(when (require 'neomoon-restart nil t)
  (neomoon-restart-enable))
;;; init.el ends here
