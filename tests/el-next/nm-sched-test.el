;;; nm-sched-test.el --- nm-sched and nm-paths -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'nm-sched)
(require 'nm-paths)

(defun nm-sched-test--wait (pred)
  "Let timers run until PRED is non-nil or two seconds pass."
  (let ((end (+ (float-time) 2)))
    (while (and (not (funcall pred)) (< (float-time) end))
      (accept-process-output nil 0.05))))

(ert-deftest nm-sched-defer-runs-once ()
  (let ((n 0))
    (nm-defer (lambda () (cl-incf n)))
    (nm-sched-test--wait (lambda () (> n 0)))
    (should (= n 1))))

(ert-deftest nm-sched-named-job-queues-once ()
  (let ((n 0))
    (nm-defer (lambda () (cl-incf n)) 0.05 'once)
    (nm-defer (lambda () (cl-incf n)) 0.05 'once)
    (nm-sched-test--wait (lambda () (> n 0)))
    (accept-process-output nil 0.2)
    (should (= n 1))
    (should-not (gethash 'once nm-sched--pending))))

(ert-deftest nm-sched-cancel-drops-the-job ()
  (let ((n 0))
    (nm-defer (lambda () (cl-incf n)) 0.05 'gone)
    (nm-sched-cancel 'gone)
    (accept-process-output nil 0.3)
    (should (= n 0))))

(ert-deftest nm-sched-idle-runs-once-after-idle ()
  (let ((n 0))
    (nm-idle (lambda () (cl-incf n)) 'idle)
    ;; a batch Emacs never idles: fire the queued idle timer by hand
    (should (timer--idle-delay (gethash 'idle nm-sched--pending)))
    (timer-event-handler (gethash 'idle nm-sched--pending))
    (should (= n 1))))

(ert-deftest nm-sched-failing-job-is-reported ()
  (let (warned)
    (cl-letf (((symbol-function 'display-warning)
               (lambda (type msg &rest _) (setq warned (list type msg)))))
      (nm-defer (lambda () (error "boom")))
      (nm-sched-test--wait (lambda () warned)))
    (should (eq (car warned) 'nm-sched))
    (should (string-match-p "boom" (cadr warned)))))

(ert-deftest nm-paths-hang-off-the-root ()
  (let ((nm-root "/r"))
    (should (equal (nm-service-file "x/y") "/r/.services/x/y"))
    (should (equal (nm-shim-socket "manager")
                   "/r/.services/manager/stream/shim.sock"))))

(provide 'nm-sched-test)
;;; nm-sched-test.el ends here
