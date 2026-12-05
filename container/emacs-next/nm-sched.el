;;; nm-sched.el --- The only file that makes timers -*- lexical-binding: t -*-

;; Two entries and nothing periodic (P9): `nm-idle' runs a job once the
;; editor has been idle a moment, `nm-defer' runs one after a delay.  A job
;; with a NAME is queued once: while it waits, asking again does nothing.
;; A job that signals is reported, never dropped silently (P4).
;; bin/neomoon-next-check fails the gate on a timer anywhere else.

;;; Code:

(defconst nm-sched-idle-delay 0.2 "Seconds of idleness before `nm-idle' jobs run.")

(defvar nm-sched--pending (make-hash-table :test #'equal)
  "The timer of every named job that has not run yet, by name.")

(defun nm-sched--run (name fn)
  "Run FN, the job NAME, now; report an error instead of losing it."
  (when name (remhash name nm-sched--pending))
  (condition-case err (funcall fn)
    (error (display-warning 'nm-sched (format "job %S failed: %s" name
                                              (error-message-string err))
                            :error))))

(defun nm-sched--arm (name fn make)
  "Start the timer MAKE builds for FN unless NAME is already queued."
  (unless (and name (gethash name nm-sched--pending))
    (let ((timer (funcall make (lambda () (nm-sched--run name fn)))))
      (when name (puthash name timer nm-sched--pending))
      timer)))

(defun nm-idle (fn &optional name)
  "Call FN once, when the editor has been idle for `nm-sched-idle-delay'.
A NAME keeps one job of that name queued."
  (nm-sched--arm name fn
                 (lambda (job)
                   (run-with-idle-timer nm-sched-idle-delay nil job))))

(defun nm-defer (fn &optional secs name)
  "Call FN once, SECS seconds from now (at once without SECS).
A NAME keeps one job of that name queued."
  (nm-sched--arm name fn
                 (lambda (job) (run-at-time (or secs 0) nil job))))

(defun nm-sched-cancel (name)
  "Drop the queued job NAME, if there is one."
  (let ((timer (gethash name nm-sched--pending)))
    (when timer (cancel-timer timer) (remhash name nm-sched--pending))))

(provide 'nm-sched)
;;; nm-sched.el ends here
