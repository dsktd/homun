;;; neomoon-vibe.el --- Vibe: a calm ambient mode picked on the board -*- lexical-binding: t -*-

;; The board's top row "Vibe" (a `board-top-rows' row with an :action).  Selecting it: unpinned
;; panels other than the transcript, the compose box and the board dim softly, the wisps play
;; (`neomoon-wisp-play'), and the row shows what mpd is playing, read with `mpc current' (never
;; anything that starts or changes audio).  Selecting any other row ends it: the panels follow that
;; row through `claude-agent-view-focus-functions', and that call is what ends Vibe.  The transcript
;; and compose box stay on the manager and usable.  Idle cost: one timer every
;; `neomoon-vibe-poll' seconds while on, none otherwise.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'face-remap)
(require 'neomoon-sched)

(defvar claude-agent-view-focus-functions)
(declare-function claude-agent-view-leave "claude-agent-view")
(declare-function claude-agent-view-pinned-p "claude-agent-view")
(declare-function claude-transcript-buffer-p "claude-transcript-faces")
(declare-function claude-board--draw "claude-board")
(declare-function neomoon-wisp-play "neomoon-wisp")
(declare-function neomoon-region-fx-add "neomoon-region-fx")
(declare-function neomoon-region-fx-release "neomoon-region-fx")

(defcustom neomoon-vibe-dim 0.55
  "How far dimmed panels fade toward the background, from 0 (not at all) to 1."
  :type 'number :group 'neomoon)

(defcustom neomoon-vibe-mpc "mpc"
  "The mpc program whose `current' says what plays; Vibe shows nothing without it."
  :type 'string :group 'neomoon)

(defcustom neomoon-vibe-poll 20
  "Seconds between two looks at mpd while Vibe is on."
  :type 'number :group 'neomoon)

(defcustom neomoon-vibe-timeout nil
  "Minutes after which Vibe switches itself off; nil means no limit."
  :type '(choice (const :tag "No limit" nil) (number :tag "Minutes"))
  :group 'neomoon)

(defcustom neomoon-vibe-show nil
  "Non-nil shows the Vibe row on the board; the mode stays reachable by M-x."
  :type 'boolean :group 'neomoon)
(defvar neomoon-vibe--on nil "Non-nil while Vibe is on.")
(defvar neomoon-vibe--dimmed nil "Alist of (BUFFER . COOKIE) of the face remaps Vibe added.")
(defvar neomoon-vibe--now-playing nil "What mpd plays, one line, or nil.")
(defvar neomoon-vibe--process nil "The running `mpc current', if any.")

(defun neomoon-vibe-board-row ()
  "The board's Vibe row, nil unless `neomoon-vibe-show' or Vibe is on."
  (when (or neomoon-vibe-show neomoon-vibe--on)
    (list :kind 'container :running neomoon-vibe--on :action #'neomoon-vibe-on
          :desc (if (and neomoon-vibe--on neomoon-vibe--now-playing)
                    (format "Vibe  ♪ %s" neomoon-vibe--now-playing)
                  "Vibe"))))

;;; Dimming

(defun neomoon-vibe--keep-p (window)
  "Non-nil when WINDOW stays undimmed: transcript, compose, board, pinned."
  (let ((buffer (window-buffer window)))
    (or (window-minibuffer-p window)
        (claude-agent-view-pinned-p window)
        (claude-transcript-buffer-p buffer)
        (string-prefix-p "*claude-compose" (buffer-name buffer))
        (with-current-buffer buffer (derived-mode-p 'claude-board-mode)))))

(defun neomoon-vibe--blend (frac)
  "The default foreground FRAC of the way to the default background, as a colour."
  (let ((fg (color-values (face-attribute 'default :foreground nil 'default)))
        (bg (color-values (face-attribute 'default :background nil 'default))))
    (when (and fg bg)
      (apply #'format "#%04x%04x%04x"
             (cl-mapcar (lambda (a b) (round (+ (* (- 1 frac) a) (* frac b)))) fg bg)))))

(defvar neomoon-vibe--gpu nil
  "Panels dimmed on the GPU: a list of (WINDOW RECT HANDLE) of `neomoon-region-fx'.")

(defun neomoon-vibe--rect (window)
  "WINDOW's text area as (X Y W H) in frame pixels."
  (pcase-let ((`(,l ,top ,r ,b) (window-inside-pixel-edges window)))
    (list l top (- r l) (- b top))))

(defun neomoon-vibe--dim-gpu (rect)
  "Dim RECT with a GPU hold effect over the background; its handle, or nil."
  (when-let* (((require 'neomoon-region-fx nil t))
              (bg (or (ignore-errors (color-name-to-rgb (face-background 'default nil t)))
                      '(0.0 0.0 0.0))))
    (neomoon-region-fx-add 'hold rect (apply #'vector bg) :strength neomoon-vibe-dim)))

(defun neomoon-vibe--dim ()
  "Dim the unpinned panels: a GPU effect per window, else the buffer's faces.
Called again when the windows change; a window whose rect did not change
keeps its effect."
  (let ((colour (neomoon-vibe--blend neomoon-vibe-dim)) (kept nil))
    (dolist (window (window-list nil 'nomini))
      (unless (neomoon-vibe--keep-p window)
        (let* ((rect (neomoon-vibe--rect window)) (old (assq window neomoon-vibe--gpu))
               (handle (if (and old (equal (nth 1 old) rect)) (nth 2 old)
                         (neomoon-vibe--dim-gpu rect)))
               (buffer (window-buffer window)))
          (cond (handle (push (if (and old (equal (nth 1 old) rect)) old (list window rect handle)) kept))
                ((and colour (not (assq buffer neomoon-vibe--dimmed)))
                 (push (cons buffer (with-current-buffer buffer
                                      (face-remap-add-relative 'default :foreground colour)))
                       neomoon-vibe--dimmed))))))
    (dolist (old neomoon-vibe--gpu)
      (unless (memq old kept) (neomoon-region-fx-release (nth 2 old))))
    (setq neomoon-vibe--gpu kept)))

(defun neomoon-vibe--undim ()
  (pcase-dolist (`(,buffer . ,cookie) neomoon-vibe--dimmed)
    (when (buffer-live-p buffer)
      (with-current-buffer buffer (face-remap-remove-relative cookie))))
  (setq neomoon-vibe--dimmed nil)
  (dolist (old neomoon-vibe--gpu) (neomoon-region-fx-release (nth 2 old)))
  (setq neomoon-vibe--gpu nil))

;;; Now playing (read only)

(defun neomoon-vibe--redraw ()
  (when (and (get-buffer "*claude-board*") (fboundp 'claude-board--draw))
    (with-current-buffer "*claude-board*" (claude-board--draw))))

(defun neomoon-vibe--set-playing (text)
  (let ((text (and text (not (string-empty-p (string-trim text))) (string-trim text))))
    (unless (equal text neomoon-vibe--now-playing)
      (setq neomoon-vibe--now-playing text)
      (neomoon-vibe--redraw))))

(defun neomoon-vibe--poll ()
  "Ask mpd, through `mpc current' only, what plays; no audio is ever touched."
  (when (and neomoon-vibe--on (not (process-live-p neomoon-vibe--process))
             (executable-find neomoon-vibe-mpc))
    (let ((out ""))
      (setq neomoon-vibe--process
            (make-process
             :name "vibe-mpc" :noquery t :connection-type 'pipe :buffer nil
             :command (list neomoon-vibe-mpc "-f" "%artist% - %title%" "current")
             :filter (lambda (_ s) (setq out (concat out s)))
             :sentinel (lambda (p _)
                         (when (and (not (process-live-p p)) neomoon-vibe--on)
                           (neomoon-vibe--set-playing (and (zerop (process-exit-status p)) out)))))))))

;;; On and off

(defun neomoon-vibe-on ()
  "Switch Vibe on: the manager's panels back, panels dim, wisps play, mpd read."
  (interactive)
  (unless neomoon-vibe--on
    (when (fboundp 'claude-agent-view-leave) (claude-agent-view-leave))
    (setq neomoon-vibe--on t)
    (neomoon-vibe--dim)
    (add-hook 'window-configuration-change-hook #'neomoon-vibe--dim)
    (when (fboundp 'neomoon-wisp-play) (neomoon-wisp-play t))
    (neomoon-sched-every neomoon-vibe-poll #'neomoon-vibe--poll 'vibe-poll)
    (neomoon-vibe--poll)
    (when neomoon-vibe-timeout
      (neomoon-sched-after-idle 0 #'neomoon-vibe-off 'vibe-timeout
                                :always t :wait (* 60 neomoon-vibe-timeout)))
    (neomoon-vibe--redraw)))

(defun neomoon-vibe-off (&rest _)
  "Switch Vibe off, whatever the board selected instead."
  (interactive)
  (when neomoon-vibe--on
    (setq neomoon-vibe--on nil neomoon-vibe--now-playing nil)
    (neomoon-sched-cancel 'vibe-poll)
    (neomoon-sched-cancel 'vibe-timeout)
    (when (process-live-p neomoon-vibe--process) (delete-process neomoon-vibe--process))
    (remove-hook 'window-configuration-change-hook #'neomoon-vibe--dim)
    (neomoon-vibe--undim)
    (when (fboundp 'neomoon-wisp-play) (neomoon-wisp-play nil))
    (neomoon-vibe--redraw)))

(add-hook 'claude-agent-view-focus-functions #'neomoon-vibe-off)

(provide 'neomoon-vibe)
;;; neomoon-vibe.el ends here
