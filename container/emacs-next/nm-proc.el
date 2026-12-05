;;; nm-proc.el --- Bounded external commands -*- lexical-binding: t -*-

;; Every command the editor runs has a time limit (P4: a command that never
;; answers is reported, not waited for).  `nm-proc-run' is asynchronous: its
;; callback gets (CODE OUTPUT), CODE being the exit status, or `timeout' or
;; `failed' (it could not start).  The limit is an `nm-defer' job, never a
;; timer of its own (P9).  `nm-proc-sync' waits for a short command with a
;; deadline and returns the same as (CODE . OUTPUT).

;;; Code:

(require 'nm-sched)

(defcustom nm-proc-timeout 30 "Seconds a command may run."
  :type 'number :group 'nm)

(defun nm-proc-run (argv callback &optional timeout)
  "Run ARGV and call CALLBACK with (CODE OUTPUT) when it ends.
It is killed after TIMEOUT seconds (default `nm-proc-timeout')."
  (let* ((buf (generate-new-buffer " *nm-proc*"))
         (name (list 'nm-proc buf)) done
         (finish (lambda (code)
                   (unless done
                     (setq done t)
                     (nm-sched-cancel name)
                     (let ((out (with-current-buffer buf (buffer-string))))
                       (kill-buffer buf)
                       (funcall callback code out)))))
         (proc (condition-case nil
                   (make-process :name "nm-proc" :buffer buf :command argv :noquery t
                                 :connection-type 'pipe
                                 :sentinel (lambda (p _)
                                             (unless (process-live-p p)
                                               (funcall finish (process-exit-status p)))))
                 (error nil))))
    (if (not proc) (funcall finish 'failed)
      (nm-defer (lambda () (when (process-live-p proc) (delete-process proc) (funcall finish 'timeout)))
                (or timeout nm-proc-timeout) name))
    proc))

(defun nm-proc-sync (argv &optional timeout)
  "Run ARGV and wait at most TIMEOUT seconds (default 5); (CODE . OUTPUT)."
  (let* ((buf (generate-new-buffer " *nm-proc*"))
         (end (+ (float-time) (or timeout 5)))
         (proc (condition-case nil
                   (make-process :name "nm-proc" :buffer buf :command argv :noquery t
                                 :connection-type 'pipe :sentinel #'ignore)
                 (error nil))))
    (while (and proc (process-live-p proc) (< (float-time) end))
      (accept-process-output proc 0.05))
    (while (and proc (not (process-live-p proc)) (accept-process-output proc 0.02)))
    (let ((code (cond ((null proc) 'failed)
                      ((process-live-p proc) (delete-process proc) 'timeout)
                      (t (process-exit-status proc)))))
      (prog1 (cons code (with-current-buffer buf (buffer-string))) (kill-buffer buf)))))

(provide 'nm-proc)
;;; nm-proc.el ends here
