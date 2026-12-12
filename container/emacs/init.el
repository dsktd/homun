;;; init.el --- Neomoon's plain configuration: stock Emacs, no framework -*- lexical-binding: t -*-

;; What a host gets when its config names no flavour: the Emacs and packages of flake.nix's
;; default package, started by container/services/emacs/run with this file.  It sets up
;; Emacs just enough to be pleasant, then loads Neomoon (neomoon.el), then the
;; host's own init.el when the host config key neomoon.config names a directory that has one.

;;; Code:

;; Startup timing, off unless NEOMOON_STARTUP_TIMING names a file: one line per `load' of 10 ms
;; or more and one per milestone (init done, first frame), in ms since this line ran.
(when-let* ((file (getenv "NEOMOON_STARTUP_TIMING")))
  (let ((t0 (float-time)))
    (let ((note (lambda (what)
                  (write-region (format "%6.0f ms  %s\n" (* 1000 (- (float-time) t0)) what)
                                nil file t 'silent))))
      (write-region "" nil file nil 'silent)
      (advice-add 'load :around
                  (lambda (orig f &rest args)
                    (let ((start (float-time)))
                      (prog1 (apply orig f args)
                        (when (> (- (float-time) start) 0.01)
                          (funcall note (format "load %s took %.0f ms" f (* 1000 (- (float-time) start))))))))
                  '((name . neomoon-startup-timing)))
      (add-hook 'after-init-hook (lambda () (funcall note "init done")))
      (add-hook 'emacs-startup-hook (lambda () (funcall note "startup done")))
      (add-hook 'server-after-make-frame-hook (lambda () (funcall note "frame made"))))))

(setq inhibit-startup-screen t
      ring-bell-function #'ignore
      use-short-answers t
      make-backup-files nil
      create-lockfiles nil
      custom-file (locate-user-emacs-file "custom.el"))
(menu-bar-mode -1)
(when (fboundp 'tool-bar-mode) (tool-bar-mode -1))
(when (fboundp 'scroll-bar-mode) (scroll-bar-mode -1))
(load-theme 'modus-vivendi t)
;; A daemon loads the theme before it has a graphic frame; some display engines resolve the
;; faces against that frame-less state ("unspecified-bg"), so every colour is off.  Resolve
;; them again, once, when the first graphic frame exists.
(defun neomoon--retheme-first-frame (frame)
  "Re-resolve every face on FRAME, the first graphic one, then stop."
  (when (display-graphic-p frame)
    (remove-hook 'after-make-frame-functions #'neomoon--retheme-first-frame)
    (dolist (theme (reverse custom-enabled-themes)) (condition-case nil (load-theme theme t) (error (enable-theme theme))))
    (dolist (face (face-list)) (face-spec-recalc face frame))))
(add-hook 'after-make-frame-functions #'neomoon--retheme-first-frame)
(push '(font . "JetBrains Mono-11") default-frame-alist)
;; A new frame starts on the theme's colours instead of flashing white
(push '(background-color . "#000000") default-frame-alist)
(push '(foreground-color . "#ffffff") default-frame-alist)

;; Org's default link modules pull in Gnus and friends (0.3 s at start); Neomoon uses none
(defvar org-modules)
(setq org-modules '(ol-doi ol-info))

;; One completion UI: vertico, matching with orderless (both from the Nix-provided packages)
(declare-function vertico-mode "vertico")
(defvar completion-category-overrides)
(when (fboundp 'fido-vertical-mode) (fido-vertical-mode -1))
(when (fboundp 'icomplete-mode) (icomplete-mode -1))
(when (require 'vertico nil t) (vertico-mode 1))
(setq completion-styles (if (require 'orderless nil t) '(orderless basic) '(basic partial-completion emacs22))
      completion-category-overrides '((file (styles partial-completion))))
;; No word list ships with the image: Emacs 31's ispell completion in text modes would fail from
;; the background completions timer
(setq text-mode-ispell-word-completion nil)
(which-key-mode 1)
(savehist-mode 1)
(recentf-mode 1)
(global-auto-revert-mode 1)

(load (expand-file-name "neomoon" (file-name-directory load-file-name)) nil t)
;; The Doom flavour has evil from the user's Doom directory; this one from here
(load (expand-file-name "neomoon-evil" (file-name-directory load-file-name)) nil t)
;; No cursor box over widgets and images: the widget at point shows its own focus
(declare-function widgetry-focus-mode "widgetry-core")
(when (require 'widgetry-core nil t)
  (widgetry-focus-mode 1))
(when (fboundp (quote neomacs-surface-create)) (require (quote widgetry-gpu) nil t) (blink-cursor-mode -1)) ; GPU widgets on Neomacs; no 0.5 s blink wakeup

;; A client frame starts on the Manager's focus, else the dashboard
(declare-function claude-dashboard-initial-buffer "claude-focus")
(setq initial-buffer-choice #'claude-dashboard-initial-buffer)

;; The host's own configuration, over all of the above
(declare-function neomoon-user-config "neomoon-paths")
(when-let* ((dir (neomoon-user-config))
            (file (expand-file-name "init.el" dir))
            ((file-readable-p file)))
  (load file nil t))

;;; init.el ends here
