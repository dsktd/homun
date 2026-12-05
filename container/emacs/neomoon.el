;;; neomoon.el --- What every Neomoon configuration loads: the views and the container glue -*- lexical-binding: t -*-

;; Neomoon is one Emacs daemon in a container of its own (container/services/emacs/run):
;; its socket is ~/claude/.services/emacs/socket on both sides of the container and its pgtk
;; frames open on the host's Wayland display.  This file is the part of its configuration
;; that does not depend on how Emacs itself is set up: the plain configuration (init.el) and
;; the Doom flavour (doom/local.el) both end up here.  It is read from the live checkout
;; mount, so an edit applies on a restart of the daemon, without a build.

;;; Code:

(defconst neomoon-cockpit-directory
  (file-name-directory (or load-file-name buffer-file-name "/opt/homun/emacs/"))
  "Where Neomoon's Elisp lives.")

;;; Frames on the host's display

;; A client sends its own display, which from the host is the host's name
;; (e.g. wayland-1) and does not exist in here; a pgtk Emacs exits when it
;; cannot open a display. Put every frame on the mounted socket instead.
(define-advice server-create-window-system-frame
    (:filter-args (args) claude-display)
  (unless (or (not (fboundp (quote claude-display-reachable-p))) (claude-display-reachable-p))
    (error "No Wayland display at %s" (getenv "WAYLAND_DISPLAY")))
  (cons (getenv "WAYLAND_DISPLAY") (cdr args)))

;; The sources' directory, set before anything else: files find their siblings from it
(add-to-list 'load-path (directory-file-name neomoon-cockpit-directory))
(dolist (sub '("widgetry" "apps"))
  (add-to-list 'load-path (expand-file-name sub neomoon-cockpit-directory)))
(require 'neomoon-compat)
(require 'neomoon-paths)
(require 'neomoon-sched)
(require 'neomoon-dir)
(require 'claude-errwatch)
(require 'neomoon-freeze-watch)
(unless noninteractive (neomoon-freeze-watch-mode 1))
(require 'neomoon-role)

(defconst neomoon-cockpit-profile "/nix/var/nix/profiles/emacs"
  "The Nix profile Neomoon's Emacs, fonts and tools are installed
into (flake.nix).")

(defvar treebundel-workspace-root)
(defvar x-gtk-use-system-tooltips)
(defvar denote-directory)
(defvar org-babel-default-header-args:d2)
(declare-function org-link-preview-refresh "ol")

;; Compiled copies of the sources, ahead of them on `load-path'; a file that did not compile
;; has none there and loads from source.  Without Emacs able to build them, all load from source.
(defvar neomoon-elc-enabled t)
(require 'neomoon-elc)
(when neomoon-elc-enabled (neomoon-elc-enable))

(require 'claude-gc)
(require 'claude-livefix)
(require 'claude-settings)
(claude-settings-load)
(require 'neomoon-apps)
(neomoon-apps-load)
(require 'claude)
(require 'claude-focus)
(require 'neomoon-tools)
(require 'neomoon-facelift)
;; C-c c opens `neomoon-tools', the menu of every Neomoon command
(keymap-global-set "C-c c" #'neomoon-tools)
(require 'claude-events)
(require 'claude-attn)
(claude-attn-start)
(require 'claude-glance)
(claude-glance-start)
(require 'neomoon-for-you)
(neomoon-for-you-start)
(require 'neomoon-usage)
(neomoon-usage-start)
(neomoon-apps-start)
(autoload 'neomoon-updates "neomoon-updates" "The Updates page." t)
(require 'claude-links)
(claude-events-start)
(require 'claude-reload)
(require 'neomoon-scroll)
(claude-reload-start)
(require 'neomoon-live-reload)
(neomoon-live-reload-start)
(autoload 'claude-transcript "claude-transcript" "Open a session's transcript." t)

;; Clipboard: pgtk's own Wayland data transfer does not reach the host's clipboard through the
;; forwarded socket, but wl-copy and wl-paste do (checked 2026-11-23): use them for the system
;; selection, from Neomoon's own profile, never PATH.
(defun claude-wl--bin (name)
  (expand-file-name (concat "bin/" name) neomoon-cockpit-profile))

(defvar claude-wl--copying nil
  "The wl-copy process of the newest kill, until it hands the text over.")

(defun claude-wl-copy (text)
  "Make TEXT the clipboard through wl-copy on the forwarded socket."
  (when (and (stringp text) (file-executable-p (claude-wl--bin "wl-copy")))
    (let ((process-environment (cons (concat "WAYLAND_DISPLAY=" (getenv "WAYLAND_DISPLAY"))
                                     process-environment))
          (process (make-process :name "wl-copy" :buffer nil :noquery t
                                 :connection-type 'pipe
                                 :command (list (claude-wl--bin "wl-copy") "--type" "text/plain"))))
      (setq claude-wl--copying process)
      (process-send-string process text)
      (process-send-eof process))))

(defun claude-wl-paste ()
  "The clipboard text through wl-paste, or nil when it is empty or not text.
A wl-copy still taking the newest kill is waited for (half a second at most),
so a paste right after a yank does not bring back the old clipboard."
  (when (process-live-p claude-wl--copying)
    (with-timeout (0.5) (while (process-live-p claude-wl--copying)
                          (accept-process-output claude-wl--copying 0.05))))
  (when (file-executable-p (claude-wl--bin "wl-paste"))
    (with-temp-buffer
      (when (zerop (call-process (claude-wl--bin "wl-paste") nil '(t nil) nil
                                 "--no-newline" "--type" "text"))
        (and (> (buffer-size) 0) (buffer-string))))))

(when (file-executable-p (claude-wl--bin "wl-copy"))
  (setq interprogram-cut-function #'claude-wl-copy
        interprogram-paste-function #'claude-wl-paste))

(setq frame-title-format "claude-emacs")
(push '(width . 120) default-frame-alist)
(push '(height . 40) default-frame-alist)

;; pulse.el decides `pulse-flag' when it loads, and the daemon has no display
;; then, which would leave every pulse (claude-follow's included) off
(defvar pulse-flag)
(setq pulse-flag t)

;; Hover help is drawn by Emacs as a themed tooltip, never in the echo area (Doom turns
;; tooltip-mode off, which sends help-echo there; a terminal frame gets none at all)
(require 'color)
(declare-function recentf-save-list "recentf")
(declare-function savehist-autosave "savehist")

(defun claude-tooltips-show-help (help)
  "`show-help-function': a tooltip on a graphical frame, nothing in the echo area
elsewhere."
  (when (display-graphic-p) (tooltip-show-help help)))

(defun claude-tooltips-apply (&rest _)
  "Turn tooltips on and style them from the theme (run again after a theme change)."
  (setq x-gtk-use-system-tooltips nil
        tooltip-delay 0.6
        tooltip-short-delay 0.1)
  (when (boundp 'use-system-tooltips) (setq use-system-tooltips nil))
  (tooltip-mode 1)
  (setq show-help-function #'claude-tooltips-show-help)
  (when (and (display-graphic-p) (color-name-to-rgb (face-background 'default nil t)))
    (let* ((bg (face-background 'default nil t))
          (fg (face-foreground 'default nil t))
          (dark (< (apply #'+ (or (color-name-to-rgb bg) '(0 0 0))) 1.5))
          (box (color-name-to-rgb fg))
          (back (color-name-to-rgb bg))
          (border (apply #'color-rgb-to-hex
                         (append (cl-mapcar (lambda (f b) (+ (* 0.35 f) (* 0.65 b))) box back) '(2)))))
      (set-face-attribute 'tooltip nil :inherit 'default :family (face-attribute 'default :family nil t)
                          :height 0.9 :foreground fg
                          :background (if dark (color-lighten-name bg 7) (color-darken-name bg 5)))
      (setq tooltip-frame-parameters
            `((name . "tooltip") (internal-border-width . 6) (border-width . 1)
              (border-color . ,border) (no-special-glyphs . t))))))

(claude-tooltips-apply)
(add-hook 'enable-theme-functions #'claude-tooltips-apply)
;; The daemon has no display when this loads: style them when a frame opens
(add-hook 'server-after-make-frame-hook #'claude-tooltips-apply)

;; Dividers wide enough to drag, right and bottom: the transcript and compose windows have no
;; mode line to grab, so the bottom divider is what resizes them (neomoon-layout.el sets the same)
(setq window-divider-default-places t
      window-divider-default-right-width 6
      window-divider-default-bottom-width 6)
(window-divider-mode 1)

;; A terminal frame (`homun editor tty', from the phone) takes taps and drags
;; as mouse events. `tty-setup-hook' runs once per new tty terminal, never for
;; a pgtk frame, and the mode then reads mouse input on every tty terminal
(defun claude-tty-mouse-h ()
  "Read mouse events in the new terminal frame."
  (xterm-mouse-mode 1))
(add-hook 'tty-setup-hook #'claude-tty-mouse-h)

;;; The container's paths

(defvar browse-url-secondary-browser-function)
;; browse-url from any code asks the host (claude.el); eww still follows its own links
(setq browse-url-browser-function #'claude-browse-url
      browse-url-secondary-browser-function #'claude-browse-url)
;; The portal's watchdog and its mode-line marker "links: reconnecting…"
(require 'claude-portal)
(claude-portal-start)

;; treebundel, when the configuration has it, over ~/claude, the workspace root
;; (feature/ and .bare are its defaults already)
(setq treebundel-workspace-root (neomoon-root-dir))

;; Notes stay with the service, not in the user's ~/.org
(setq org-directory (neomoon-service-file "emacs/org/"))
;; D2 diagrams: C-c C-c on a d2 block writes the SVG and shows it inline under the block
(with-eval-after-load 'org
  (when (locate-library "ob-d2")
    (add-to-list 'org-babel-load-languages '(d2 . t))
    (org-babel-do-load-languages 'org-babel-load-languages org-babel-load-languages)
    (setq org-babel-default-header-args:d2 '((:file . "d2.svg") (:results . "file graphics"))
          org-startup-with-inline-images nil)
    (add-hook 'org-babel-after-execute-hook #'org-link-preview-refresh)))

(with-eval-after-load 'denote
  (setq denote-directory (neomoon-service-file "emacs/notes/")))

;; Grammars installed by flake.nix (libtree-sitter-<lang>.so in the profile)
(add-to-list 'treesit-extra-load-path (expand-file-name "lib" neomoon-cockpit-profile))

(defun claude-status ()
  "Open the status page in the host browser (this container's 127.0.0.1 is not the
Manager's)."
  (interactive)
  (claude-browse-url "http://127.0.0.1:8080/status/"))

;;; History: the container ends without a clean kill-emacs, so the hooks that
;;; save recentf and savehist never run; save both when idle instead

(neomoon-sched-every
 30 (lambda ()
      (let ((inhibit-message t))
        (when (bound-and-true-p recentf-mode) (recentf-save-list))
        (when (bound-and-true-p savehist-mode) (savehist-autosave))))
 'history-save)

(provide 'neomoon)
;;; neomoon.el ends here
