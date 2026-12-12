;;; claude-transcript-follow.el --- Following new entries in the transcript -*- coding: utf-8; lexical-binding: t -*-

;; SPDX-License-Identifier: Unlicense

;;; Commentary:

;; Following new entries: arrival (open and resume), scroll notes, the unseen count, the jump
;; pill and the windows that stick to the end.  Split from claude-transcript.el.  The state
;; variable `claude-transcript-follow' and the preference are defined there.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'neomoon-layout)
(require 'neomoon-button)
(require 'claude-outbox)
(require 'claude-transcript-faces)

(defvar claude-transcript-follow)
(defvar claude-transcript-phone)
(defvar widgetry-text--editing)
(declare-function claude-transcript-tail-start "claude-transcript-tail")
(declare-function widgetry-gesture-p "widgetry")

(defvar-local claude-transcript--unseen 0
  "Entries that arrived while a window showed the buffer scrolled up.")

(defun claude-transcript--follow-string ()
  "The mode line note of the follow state: nothing while it is off."
  (pcase claude-transcript-follow
    ('on " Follow")
    ('paused (propertize " Follow" 'face 'shadow))))

(defun claude-transcript--tail-start ()
  "Where the live tail of the buffer starts: the outbox or the streaming reply,
else the end."
  (min (point-max) (or (and (claude-transcript-buffer-p) (claude-transcript-tail-start))
                       (point-max))))

(defun claude-transcript--point-at-end-p ()
  "Whether point is at the bottom: on the last line with text before the live
tail (evil's normal state never reaches past its last character), or below it."
  (>= (point)
      (save-excursion
        (goto-char (claude-transcript--tail-start))
        (skip-chars-backward " \t\n")
        (line-beginning-position))))

(defun claude-transcript--follow-normalize (state)
  "STATE as `on', `paused' or `off'; an old t or nil (before the three states)
becomes `on' or `off'."
  (cond ((memq state '(on paused off)) state)
        (state 'on)
        (t 'off)))

(defvar claude-transcript-follow-resume-commands
  '(end-of-buffer evil-goto-line claude-transcript-goto-end)
  "Commands that resume following when they leave point at the bottom.
Any other way of reaching the bottom (a redraw, a motion that happens to land
near the end) leaves a paused buffer paused.")

;; Open and resume: the newest message, unless the user scrolled up this session
(defvar-local claude-transcript--arrived nil
  "Non-nil from an open or a resume of the frame until the user's first command in
the buffer: the entries that catch up meanwhile keep a focused window at the
end.")

(defconst claude-transcript--arrival-commands
  '(nil ignore handle-focus-in handle-focus-out handle-switch-frame)
  "Commands that are no act of the user's, so they leave `--arrived' set.")

(defun claude-transcript--follow-check ()
  "Pause following when a command left point away from the end; resume only
when one of `claude-transcript-follow-resume-commands' put it at the end."
  (unless (memq this-command claude-transcript--arrival-commands)
    (setq claude-transcript--arrived nil))
  (let* ((state (claude-transcript--follow-normalize claude-transcript-follow))
         ;; A paused buffer stays paused unless a resume command left point at the end,
         ;; so any other command skips the search for the end of the text
         (state (cond ((eq state 'off) 'off)
                      ((and (eq state 'paused)
                            (not (memq this-command claude-transcript-follow-resume-commands)))
                       'paused)
                      ((not (claude-transcript--point-at-end-p)) 'paused)
                      ((memq this-command claude-transcript-follow-resume-commands) 'on)
                      (t state))))
    (unless (eq state claude-transcript-follow)
      (setq claude-transcript-follow state)
      (force-mode-line-update))))

(defun claude-transcript--following-p (window)
  "Whether WINDOW sticks to the end of its transcript (the default)."
  (let ((state (window-parameter window 'claude-transcript-follow)))
    (or (null state) (car state))))

(defun claude-transcript--note-scroll (window _start)
  "Remember whether WINDOW shows the end after a scroll.
A change of the window height alone (compose box, keyboard) keeps the state."
  (when (and (window-live-p window)
             (claude-transcript-buffer-p (window-buffer window)))
    (let ((height (window-body-height window))
          (old (window-parameter window 'claude-transcript-follow)))
      (set-window-parameter
       window 'claude-transcript-follow
       (cons (if (and old (not (eql height (cdr old))))
                 (car old)
               (with-current-buffer (window-buffer window)
                 (and (pos-visible-in-window-p (point-max) window) t)))
             height))
      (claude-transcript--phone-jump window))))

(add-hook 'window-scroll-functions #'claude-transcript--note-scroll)

(defun claude-transcript--arrive (&optional frame)
  "Show the end in FRAME's transcript windows whose buffer still follows (the user
did not scroll up in this session), and keep it there while entries catch up."
  (dolist (window (window-list frame 'no-mini))
    (let ((buffer (window-buffer window)))
      (when (and (claude-transcript-buffer-p buffer)
                 (eq (buffer-local-value 'claude-transcript-follow buffer) 'on))
        (with-current-buffer buffer (setq claude-transcript--arrived t))
        (set-window-parameter window 'claude-transcript-follow
                              (cons t (window-body-height window)))
        (neomoon-layout-tail window)))))

(defvar claude-transcript--focused nil "Frames that had focus at the last focus change.")

(defun claude-transcript--focus-change ()
  "On a frame gaining focus (a resume), arrive in it."
  (let ((now (seq-filter (lambda (f) (eq (frame-focus-state f) t)) (frame-list))))
    (dolist (frame now)
      (unless (memq frame claude-transcript--focused)
        (claude-transcript--arrive frame)))
    (setq claude-transcript--focused now)))

(add-function :after after-focus-change-function #'claude-transcript--focus-change)
(add-hook 'neomoon-layout-restored-hook #'claude-transcript--arrive)

(defun claude-transcript--stuck-windows (&optional frame)
  "Windows of FRAME (default all) that stick to the end and may move now."
  (seq-filter
   (lambda (window)
     (and (claude-transcript--following-p window)
          (eq (buffer-local-value 'claude-transcript-follow (window-buffer window)) 'on)
          (not (bound-and-true-p widgetry-text--editing))
          ;; A press or hold in progress: nothing moves under the pointer, or the
          ;; release lands on another line and the click is lost
          (not (and (fboundp 'widgetry-gesture-p) (widgetry-gesture-p)))
          (not (and (eq window (selected-window)) (use-region-p)))
          ;; Focused with point away from the end: updates never move point or
          ;; scroll the window, except the catch-up that arrives before the user's
          ;; first command after an open.  Focused with point at the end keeps following.
          (not (and (eq window (selected-window)) (claude-outbox-focused-p)
                    (not claude-transcript--arrived)
                    (not (with-current-buffer (window-buffer window)
                           (claude-transcript--point-at-end-p)))))))
   (get-buffer-window-list nil nil (or frame t))))

(defun claude-transcript--resized (frame)
  "Keep the end in view in the transcript windows of FRAME after a resize."
  (dolist (window (window-list frame 'no-mini))
    (when (claude-transcript-buffer-p (window-buffer window))
      (widgetry-reflow (window-buffer window)))
    (when (and (claude-transcript-buffer-p (window-buffer window))
               (memq window (with-current-buffer (window-buffer window)
                              (claude-transcript--stuck-windows frame))))
      (neomoon-layout-tail window))))

(add-hook 'window-size-change-functions #'claude-transcript--resized)

(defun claude-transcript--hold (pos tail)
  "Hold POS across a redraw: a marker, or inside a live tail (from TAIL, which a
redraw erases and draws again) its distance from the end, so point inside a
streaming reply or the outbox stays there instead of falling to the tail's
start."
  (if (and (< tail (point-max)) (>= pos tail)) (- pos (point-max)) (copy-marker pos)))

(defun claude-transcript--held (held)
  "The position HELD by `claude-transcript--hold' now: a distance from the end
stays in the new tail."
  (if (markerp held)
      (marker-position held)
    (max (claude-transcript--tail-start) (point-min) (+ (point-max) held))))

(defun claude-transcript--keeping-windows (count thunk)
  "Call THUNK, which changes the end of the buffer by COUNT entries.
A window that sticks to the end (it showed it when last scrolled) scrolls to
the new end and moves its point there, wherever its point was, unless a region
is active in it.  Every other window keeps its point and start, and the
buffer keeps point and mark; a window scrolled up adds to the unseen count.
While a text field is edited nothing moves."
  (if (bound-and-true-p widgetry-text--editing)
      (funcall thunk)
    (let* ((windows (get-buffer-window-list nil nil t))
           (following (claude-transcript--stuck-windows))
           (tail (claude-transcript--tail-start))
           (points (mapcar (lambda (window) (claude-transcript--hold (window-point window) tail))
                           windows))
           (starts (mapcar (lambda (window) (copy-marker (window-start window)))
                           windows))
           (vscrolls (mapcar (lambda (window) (window-vscroll window t)) windows))
           (buffer-point (claude-transcript--hold (point) tail)))
      (unwind-protect
          (progn
            (funcall thunk)
            (goto-char (claude-transcript--held buffer-point))
            (cl-mapc (lambda (window held start vscroll)
                       (unless (memq window following)
                         (neomoon-layout-point window (claude-transcript--held held) start t vscroll)))
                     windows points starts vscrolls)
            (mapc #'neomoon-layout-tail following)
            (when (and following (eq (selected-window) (car following)))
              (goto-char (point-max))))
        (mapc (lambda (held) (when (markerp held) (set-marker held nil)))
              (append (list buffer-point) points starts)))
      (when (and (> count 0) (seq-difference windows following))
        (cl-incf claude-transcript--unseen count))
      (when following
        (setq claude-transcript--unseen 0))
      (force-mode-line-update))))

(defun claude-transcript-goto-end ()
  "Jump to the end of the transcript and follow new entries again."
  (interactive)
  (goto-char (point-max))
  (unless (eq claude-transcript-follow 'off)
    (setq claude-transcript-follow 'on))
  (setq claude-transcript--unseen 0)
  (dolist (window (get-buffer-window-list nil nil t))
    (set-window-parameter window 'claude-transcript-follow
                          (cons t (window-body-height window)))
    (claude-transcript--phone-jump window)
    (neomoon-layout-tail window))
  (force-mode-line-update))

(defun claude-transcript--jump-pill ()
  "The phone's mode line: a button on the right, \"↓ N new · end\", that jumps to the
end."
  (let ((button (neomoon-button (if (> claude-transcript--unseen 0)
                                  (format "↓ %d new · end" claude-transcript--unseen)
                                "↓ end")
                              'primary #'claude-transcript-goto-end t)))
    (concat (propertize " " 'display `(space :align-to (- right ,(+ 1 (string-width button)))))
            button)))

;; What the phone calls, on either engine: the names `claude-remote-home' uses.
(defalias 'claude-transcript-following-p #'claude-transcript--following-p)
(defalias 'claude-transcript-jump-pill #'claude-transcript--jump-pill)

(defun claude-transcript--phone-jump (window)
  "On the phone, WINDOW's mode line is the jump pill while it does not follow, else
none.
The layout's main window keeps its mode line: it holds the Talk, Board and
Status tabs."
  (when (and claude-transcript-phone (window-live-p window)
             (not (and (bound-and-true-p neomoon-layout-phone)
                       (eq (window-parameter window 'neomoon-region) 'transcript))))
    (set-window-parameter window 'mode-line-format
                          (if (claude-transcript--following-p window) 'none nil))))

(defun claude-transcript--unseen-string ()
  "The mode line note of entries below the window."
  (and (> claude-transcript--unseen 0)
       (propertize (format " ↓ %d new" claude-transcript--unseen) 'face 'warning)))

(provide 'claude-transcript-follow)
;;; claude-transcript-follow.el ends here
