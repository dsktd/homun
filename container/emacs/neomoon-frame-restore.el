;;; neomoon-frame-restore.el --- Bring Neomoon's frames back after a daemon restart  -*- lexical-binding: t; -*-

;;; Commentary:

;; On `kill-emacs-hook' the open graphical frames (count, text size, position when the display
;; exposes it, which one was selected) are written to `neomoon-frame-restore-file'.  A deliberate
;; quit (C-x C-c, or closing a frame through the UI) sets `neomoon-frame-restore--quit', which
;; leaves a quit marker beside it.  At the next start the frames are opened again, the way the
;; service's `open' script opens one (`make-frame-on-display' then `claude-frame-start'), but only
;; when the state is at most `neomoon-frame-restore-window' seconds old and no quit marker is there.
;; Both files are consumed by that start, so a later start reopens nothing.
;;; Code:
(require 'neomoon-sched)
(require 'cl-lib)
(declare-function claude-frame-start "claude-focus")
(defconst neomoon-frame-restore-title "Homun Neomacs" "Name and title of a frame.")
(defvar neomoon-frame-restore-dir (or (bound-and-true-p claude-service-dir) user-emacs-directory)
  "Directory of the state files.")
(defvar neomoon-frame-restore-display "/run/claude-wayland.d/wayland-0"
  "Display the frames are opened on, as in the service's `open'.")
(defvar neomoon-frame-restore-window 60 "Seconds after the last exit that a start counts as a restart.")
(defvar neomoon-frame-restore--quit nil "Non-nil once the user asked to quit or closed a frame.")

(defun neomoon-frame-restore--file (name)
  "The state file NAME."
  (expand-file-name name neomoon-frame-restore-dir))

(defun neomoon-frame-restore--snapshot (frames selected)
  "The saved description of FRAMES, SELECTED being the one that had focus."
  (mapcar (lambda (f)
            (let ((left (frame-parameter f 'left)) (top (frame-parameter f 'top)))
              `((width . ,(frame-text-width f)) (height . ,(frame-text-height f))
                ,@(and (integerp left) (integerp top) `((left . ,left) (top . ,top)))
                (selected . ,(eq f selected)))))
          frames))

(defun neomoon-frame-restore--decide (state now quit)
  "The frame specs to reopen from STATE saved as (TIME . SPECS), at time NOW.
Nil when QUIT is non-nil (a deliberate quit), STATE is missing or older
than the window."
  (and state (not quit)
       (<= 0 (- now (car state)) neomoon-frame-restore-window)
       (cdr state)))

(defun neomoon-frame-restore-save ()
  "On `kill-emacs-hook': write the graphical frames, or the quit marker."
  (neomoon-sched-guard "frame-restore-save"
    (if neomoon-frame-restore--quit
        (write-region "" nil (neomoon-frame-restore--file "frames-quit") nil 'silent)
      (let ((frames (cl-remove-if-not #'display-graphic-p (frame-list))))
        (with-temp-file (neomoon-frame-restore--file "frames.eld")
          (let ((print-circle nil))
            (prin1 (cons (float-time) (neomoon-frame-restore--snapshot frames (selected-frame)))
                   (current-buffer))))))))

(defun neomoon-frame-restore--note-quit ()
  "On `pre-command-hook': remember a command that quits or closes a frame."
  (when (memq this-command '(save-buffers-kill-terminal save-buffers-kill-emacs
                             kill-emacs delete-frame handle-delete-frame))
    (setq neomoon-frame-restore--quit t)))

(defun neomoon-frame-restore--open (spec)
  "Open one frame as SPEC describes and return it."
  (let ((f (make-frame-on-display
            neomoon-frame-restore-display
            `((name . ,neomoon-frame-restore-title) (title . ,neomoon-frame-restore-title)
              (width . (text-pixels . ,(alist-get 'width spec)))
              (height . (text-pixels . ,(alist-get 'height spec)))
              ,@(and (alist-get 'left spec)
                     `((left . ,(alist-get 'left spec)) (top . ,(alist-get 'top spec))))))))
    (select-frame f)
    (require 'claude-transcript)
    (claude-frame-start)
    f))

(defun neomoon-frame-restore ()
  "Reopen the frames of the last exit when it was a restart; consume the state."
  (let* ((file (neomoon-frame-restore--file "frames.eld"))
         (quit (neomoon-frame-restore--file "frames-quit"))
         (state (neomoon-sched-guard "frame-restore-read"
                  (and (file-exists-p file)
                       (with-temp-buffer (insert-file-contents file) (read (current-buffer))))))
         (specs (neomoon-frame-restore--decide state (float-time) (file-exists-p quit))))
    (ignore-errors (delete-file file))
    (ignore-errors (delete-file quit))
    (let (selected)
      (dolist (spec specs)
        (let ((f (neomoon-sched-guard "frame-restore-open" (neomoon-frame-restore--open spec))))
          (when (and f (alist-get 'selected spec)) (setq selected f))))
      (when (frame-live-p selected) (select-frame-set-input-focus selected)))))

(defun neomoon-frame-restore--name-client-frame ()
  "On `server-after-make-frame-hook': name a client's unnamed GUI frame."
  (let ((f (selected-frame)) (n neomoon-frame-restore-title))
    (when (and (display-graphic-p f) (not (frame-parameter f 'explicit-name)))
      (modify-frame-parameters f `((name . ,n) (title . ,n))))))

(defun neomoon-frame-restore-enable ()
  "Save on exit and reopen the saved frames shortly after the daemon is up."
  (add-hook 'kill-emacs-hook #'neomoon-frame-restore-save)
  (add-hook 'pre-command-hook #'neomoon-frame-restore--note-quit)
  (add-hook 'server-after-make-frame-hook #'neomoon-frame-restore--name-client-frame)
  (add-hook 'emacs-startup-hook
            (lambda () (neomoon-sched-after-idle 0 #'neomoon-frame-restore 'frame-restore :wait 3))))

(provide 'neomoon-frame-restore)
;;; neomoon-frame-restore.el ends here
