;;; neomoon-evil.el --- Evil in Neomoon, as the Doom flavour has it -*- lexical-binding: t -*-

;; The Doom flavour gets evil from the user's Doom directory (`(evil +everywhere)' and its
;; transcript keys in config.el).  A daemon without that directory (the plain flavour, so
;; Neomacs, which cannot run Doom) loads this instead: evil, evil-collection, and the
;; transcript's normal-state keys.  Does nothing when evil is not installed.

;;; Code:

(require 'homun-obsolete)

(defvar evil-want-keybinding)
(defvar evil-want-integration)
(defvar evil-undo-system)
(defvar evil-want-C-u-scroll)
(defvar claude-transcript-mode-map)
(declare-function claude-transcript-view-toggle "claude-transcript-view")
(declare-function claude-transcript-view-cycle "claude-transcript-view")
(declare-function claude-transcript-view-node-next "claude-transcript-view")
(declare-function claude-transcript-view-node-prev "claude-transcript-view")
(declare-function claude-transcript-view-node-up "claude-transcript-view")
(declare-function neomoon-leader-install "neomoon-leader")
(declare-function evil-mode "evil-core")
(declare-function evil-define-key* "evil-core")
(declare-function evil-collection-init "evil-collection")
(declare-function claude-transcript-visit "claude-transcript")
(declare-function claude-transcript-copy "claude-transcript")
(declare-function claude-transcript-refresh "claude-transcript")
(declare-function claude-transcript-focus-compose "claude-transcript")

(defun neomoon-evil-transcript-keys ()
  "Normal-state keys of the transcript: plain g stays evil's prefix, refresh is gr."
  (evil-define-key* 'normal claude-transcript-mode-map
    (kbd "TAB") #'claude-transcript-view-toggle
    (kbd "<backtab>") #'claude-transcript-view-cycle
    ;; n and N stay evil's search-next/previous; nodes move on ]] and [[
    (kbd "]]") #'claude-transcript-view-node-next
    (kbd "[[") #'claude-transcript-view-node-prev
    "^" #'claude-transcript-view-node-up
    ;; The transcript is read-only: every insert key types in the compose box instead
    "i" #'claude-transcript-focus-compose
    "a" #'claude-transcript-focus-compose
    "I" #'claude-transcript-focus-compose
    "A" #'claude-transcript-focus-compose
    "o" #'claude-transcript-focus-compose
    "O" #'claude-transcript-focus-compose
    (kbd "RET") #'claude-transcript-visit
    "w" #'claude-transcript-copy
    "gr" #'claude-transcript-refresh
    "q" #'quit-window))

(defun neomoon-evil-start ()
  "Turn evil on globally with evil-collection, as Doom's evil module does."
  (setq evil-want-keybinding nil
        evil-want-integration t
        evil-undo-system 'undo-redo
        evil-want-C-u-scroll t)
  ;; Cal's config may switch to undo-fu, which `locate-library' finds but
  ;; nothing loads; with it loaded the switch works, without it undo-redo stays.
  (require 'undo-fu nil t)
  (require 'evil)
  (evil-mode 1)
  (when (require 'evil-collection nil t)
    (evil-collection-init))
  ;; SPC, Doom's leader, as transients (no Doom here, so no leader of its own)
  (require 'neomoon-leader)
  (neomoon-leader-install)
  (with-eval-after-load 'claude-transcript
    (neomoon-evil-transcript-keys)))

;; A press on a frame (child frame, tab bar) names no window: drag only for a window.
(defun neomoon-evil--drag-window-only (drag event &rest args)
  "Call DRAG with EVENT and ARGS only when EVENT was pressed in a window."
  (when (windowp (posn-window (event-start event)))
    (apply drag event args)))

(dolist (fn '(mouse-drag-region evil-mouse-drag-region))
  (advice-add fn :around #'neomoon-evil--drag-window-only))

(when (locate-library "evil")
  (neomoon-evil-start))

(provide 'neomoon-evil)

;;; neomoon-evil.el ends here
