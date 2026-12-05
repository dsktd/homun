;;; claude-remote-report-upgrade-test.el --- ERT: an upgrade event never blocks the filter -*- lexical-binding: t -*-

(require 'ert)
(require 'claude-remote-report)

(ert-deftest claude-remote-report-upgrade-is-deferred ()
  "The upgrade command returns at once and starts the fetch from a timer."
  (let (started timers)
    (cl-letf (((symbol-function 'neomoon-update-async)
               (lambda (_done) (setq started t) (sleep-for 1)))
              ((symbol-function 'run-at-time)
               (lambda (&rest args) (push args timers) nil)))
      (let ((t0 (float-time)))
        (claude-remote-report--command "device" nil '(:cmd "upgrade"))
        (should (< (- (float-time) t0) 0.1)))
      (should-not started)
      (should (= 1 (length timers)))
      (funcall (nth 2 (car timers)))
      (should started))))
