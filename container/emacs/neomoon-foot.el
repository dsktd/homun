;;; neomoon-foot.el --- The foot: one status line at the bottom of the narrow and portrait layouts -*- lexical-binding: t -*-

;; The foot window (region `foot' of neomoon-layout.el, `neomoon-layout-foot-lines' tall) shows the
;; essentials on one line: the boarding train, usage (5h/7d), the open error count, the GPU and,
;; where `neomoon-foot-build-function' gives one, the active build.  It redraws only when that
;; text changed, and only on an event: a file watch (trains, the error watch's state, the lock
;; directory), the usage refresh and the error watch's record.  No timer.
;; The old 4 Hz status window (homun-status.el) is gone for good (518d1a2f); this one never polls.

;;; Code:

(require 'homun-obsolete)

(require 'cl-lib)
(require 'subr-x)
(require 'filenotify)
(eval-and-compile (mapc #'require '(neomoon-paths neomoon-apps neomoon-sched)))

(declare-function neomoon-usage-data "neomoon-usage")
(declare-function neomoon-usage-format-string "neomoon-usage")
(declare-function neomoon-work-parse-errors "neomoon-work")
(declare-function neomoon-layout-window "neomoon-layout")
(declare-function neomoon-layout-show "neomoon-layout")
(defvar neomoon-work-errors-file)

(defconst neomoon-foot-buffer "*homun: foot*")

(defvar neomoon-foot-gpu-lock (neomoon-service-file "locks/gpu.lock")
  "The lock file one GPU job at a time holds (`flock').")

(defvar neomoon-foot-build-function nil
  "Returns the active build as a short string, or nil.  Unset until the progress
view (feature/progress-v1) lands: the segment is then skipped.")

(defvar neomoon-foot-errors-function #'neomoon-foot--errors-count
  "Returns the number of open errors.")

(defvar neomoon-foot-gpu-function #'neomoon-foot--gpu-busy-p
  "Returns non-nil while a job holds the GPU lock.")

(defvar neomoon-foot--text nil "The text last drawn.")
(defvar neomoon-foot--watches nil "File watch descriptors.")

(define-derived-mode neomoon-foot-mode special-mode "Foot"
  "The status line of the foot window."
  (setq-local truncate-lines t cursor-type nil mode-line-format nil))

;;;; Segments

(defun neomoon-foot--apps ()
  "The segment an app gives the foot (the trains), or nil."
  (neomoon-apps-first 'foot-segment))

(defun neomoon-foot--usage ()
  (when (require 'neomoon-usage nil t)
    (neomoon-usage-format-string (neomoon-usage-data) 'compact)))

(defun neomoon-foot--errors-count ()
  (require 'neomoon-work)
  (if (file-readable-p neomoon-work-errors-file)
      (with-temp-buffer
        (insert-file-contents neomoon-work-errors-file)
        (seq-count (lambda (r) (not (plist-get r :resolved))) (neomoon-work-parse-errors)))
    0))

(defun neomoon-foot--errors ()
  (let ((n (funcall neomoon-foot-errors-function)))
    (propertize (format "%d err" n) 'face (if (> n 0) 'error 'shadow))))

(defun neomoon-foot--gpu-busy-p ()
  "Whether a process holds an flock on `neomoon-foot-gpu-lock'.
Read from /proc/locks."
  (when-let* ((inode (file-attribute-inode-number (file-attributes neomoon-foot-gpu-lock)))
              ((file-readable-p "/proc/locks")))
    (with-temp-buffer
      (insert-file-contents "/proc/locks")
      (re-search-forward (format ":%d " inode) nil t))))

(defun neomoon-foot--gpu ()
  (if (funcall neomoon-foot-gpu-function)
      (propertize "GPU busy" 'face 'warning)
    (propertize "GPU idle" 'face 'shadow)))

(defun neomoon-foot--build ()
  (and neomoon-foot-build-function (funcall neomoon-foot-build-function)))

(defvar neomoon-foot-segments
  '(neomoon-foot--apps neomoon-foot--usage neomoon-foot--errors neomoon-foot--gpu neomoon-foot--build)
  "Functions each returning a string or nil, in order.")

(defun neomoon-foot-text ()
  "The line: every segment that answers, joined.  A failing segment shows as `?'."
  (mapconcat #'identity
             (delq nil (mapcar (lambda (f)
                                 (condition-case nil
                                     (let ((s (funcall f))) (and (stringp s) (not (string-empty-p s)) s))
                                   (error (propertize "?" 'face 'shadow))))
                               neomoon-foot-segments))
             (propertize "  ·  " 'face 'shadow)))

;;;; Drawing

(defun neomoon-foot-update ()
  "Redraw the foot when its text changed.  Return non-nil when it did."
  (let ((text (neomoon-foot-text)))
    (unless (equal-including-properties text neomoon-foot--text)
      (setq neomoon-foot--text text)
      (with-current-buffer (get-buffer-create neomoon-foot-buffer)
        (unless (derived-mode-p 'neomoon-foot-mode) (neomoon-foot-mode))
        (let ((inhibit-read-only t))
          (erase-buffer)
          (insert text)))
      t)))

(defun neomoon-foot-show ()
  "Show the foot buffer in the foot window and start the watches."
  (neomoon-foot-update)
  (when-let* ((window (neomoon-layout-window 'foot)))
    (neomoon-layout-show (get-buffer-create neomoon-foot-buffer) window))
  (neomoon-foot-watch))

;;;; Events

(defun neomoon-foot--event (&rest _)
  (when (get-buffer neomoon-foot-buffer) (neomoon-sched-after-idle 0.5 (lambda () (when (get-buffer neomoon-foot-buffer) (neomoon-foot-update))) 'foot-update)))

(defun neomoon-foot-watch ()
  "Watch the directories of the trains, the errors and the GPU lock, once; hook the
usage refresh and the error watch."
  (require 'neomoon-work nil t)
  (dolist (file (append (neomoon-apps-collect 'foot-watch-files)
                        (list (and (boundp 'neomoon-work-errors-file) neomoon-work-errors-file)
                              neomoon-foot-gpu-lock)))
    (when-let* ((file)
                (dir (file-name-directory file))
                ((file-directory-p dir))
                ((not (assoc dir neomoon-foot--watches))))
      (push (cons dir (file-notify-add-watch dir '(change) #'neomoon-foot--event))
            neomoon-foot--watches)))
  (dolist (fn '(neomoon-usage-refresh claude-errwatch-record))
    (advice-add fn :after #'neomoon-foot--event)))

(defun neomoon-foot-unwatch ()
  (dolist (w neomoon-foot--watches) (ignore-errors (file-notify-rm-watch (cdr w))))
  (setq neomoon-foot--watches nil)
  (dolist (fn '(neomoon-usage-refresh claude-errwatch-record))
    (advice-remove fn #'neomoon-foot--event)))

(provide 'neomoon-foot)
;;; neomoon-foot.el ends here
