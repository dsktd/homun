;;; neomoon-gc-concurrent.el --- One concurrent major collection once the user is idle -*- lexical-binding: t -*-

;; Under Neomacs an explicit `garbage-collect' is a full stop of 0.3 to 7 s (claude-gc.el), so it
;; is never called here.  Neomacs forks with `neomacs-garbage-collect-concurrent' start a major
;; that runs beside the editor (it returns t when one started, nil when one is already running
;; or cannot start; finalizers run a few safe points later).  Where that function is missing,
;; and on GNU Emacs, this does nothing.  After `neomoon-gc-concurrent-after' seconds idle it is
;; called once per idle period, and a nil answer is not retried.

;;; Code:

(require 'neomoon-sched)

(declare-function neomacs-garbage-collect-concurrent "neomacs")

(defcustom neomoon-gc-concurrent-after 30
  "Seconds idle before one concurrent major collection is started."
  :type 'number :group 'claude)

(defvar neomoon-gc-concurrent--start nil "When the idle period last tried one began.")

(defun neomoon-gc-concurrent-tick ()
  "Try one concurrent major per idle period, `neomoon-gc-concurrent-after' in."
  (when-let* (((fboundp 'neomacs-garbage-collect-concurrent))
              (idle (current-idle-time))
              ((>= (float-time idle) neomoon-gc-concurrent-after))
              (start (- (float-time) (float-time idle)))
              ((> start (+ 1 (or neomoon-gc-concurrent--start -2)))))
    (setq neomoon-gc-concurrent--start start)
    (neomacs-garbage-collect-concurrent)))

(when (and (not noninteractive) (fboundp 'neomacs-garbage-collect-concurrent))
  (neomoon-sched-every 5 #'neomoon-gc-concurrent-tick 'gc-concurrent))
(neomoon-sched-retime 'gc-concurrent 5)

(provide 'neomoon-gc-concurrent)
;;; neomoon-gc-concurrent.el ends here
