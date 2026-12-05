;;; claude-pending-echo-test.el --- ERT: a sent message survives a pending permission prompt -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/claude-pending-echo-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'claude-transcript)
(require 'claude-transcript-view)
(require 'claude-compose)

(defun claude-pending-echo-test--sent (text)
  (let ((m (claude-compose--add "1" text 'sending)))
    (claude-compose--set m 'sent)
    m))

(ert-deftest claude-pending-echo-stays-while-approval-pends ()
  (let ((claude-compose--outbox nil) (claude-compose-outbox-functions nil)
        (claude-approve--pending '(((id . "r1")))))
    (claude-pending-echo-test--sent "hello there")
    (let ((text (claude-transcript-tail-outbox-string claude-compose--outbox)))
      (should (string-match-p "hello there" text))
      (should (string-match-p "waiting on approval" text)))
    ;; a transcript re-render that does not contain the message leaves it in the outbox
    (claude-compose-seen "something else")
    (should (= 1 (length claude-compose--outbox)))
    ;; the prompt is answered: the plain sent tick
    (let ((claude-approve--pending nil))
      (should-not (string-match-p "waiting on approval"
                                  (claude-transcript-tail-outbox-string claude-compose--outbox))))))

(ert-deftest claude-pending-echo-settled-send-is-not-removed ()
  (let ((claude-compose--outbox nil) (claude-compose-outbox-functions nil)
        (claude-compose-spin-min 0) (claude-compose-tick-keep 0))
    (let ((m (claude-compose--add "2" "kept" 'sending)))
      ;; the settle timer runs now: no wait on a busy machine
      (cl-letf (((symbol-function 'run-at-time) (lambda (_time _rep fn &rest args) (apply fn args) nil)))
        (claude-compose--settle m nil))
      (should (memq m claude-compose--outbox))
      (should (eq 'sent (plist-get m :state))))))

(ert-deftest claude-pending-echo-turn-end-marks-not-confirmed ()
  (let ((claude-compose--outbox nil) (claude-compose-outbox-functions nil)
        (claude-compose-stop-grace 0))
    (let ((m (claude-pending-echo-test--sent "lost")))
      (claude-compose-turn-ended (+ (float-time) 1))
      (should (eq 'failed (plist-get m :state)))
      (should (string-match-p "not confirmed" (plist-get m :error)))
      (should (string-match-p "retry" (claude-transcript-tail-outbox-string claude-compose--outbox))))))

(ert-deftest claude-pending-echo-seen-clears-it ()
  (let ((claude-compose--outbox nil) (claude-compose-outbox-functions nil))
    (claude-pending-echo-test--sent "hi")
    (should (claude-compose-seen "hi"))
    (should-not claude-compose--outbox)))

(ert-deftest claude-pending-echo-failed-entry-draws-without-a-reason ()
  "A failed entry with no error text, or text that looks like the buttons, still draws."
  (dolist (err '(nil "" "(retry, drop) (retry" "x\n(C-c C-r retry, drop)"))
    (let ((claude-compose--outbox nil) (claude-compose-outbox-functions nil))
      (claude-compose--add "1" "big" 'failed err)
      (should (stringp (claude-transcript-tail-outbox-string claude-compose--outbox))))))

(ert-deftest claude-pending-echo-retry-button-survives-plain-text ()
  (should (equal "nothing" (claude-transcript--retry-button "nothing"))))

(ert-deftest claude-pending-echo-bus-failure-shows-the-logged-reason ()
  (let ((claude-compose--outbox nil) (claude-compose-outbox-functions nil))
    (cl-letf (((symbol-function 'claude-bus-user-where) (lambda (&rest _) 'failed))
              ((symbol-function 'claude-bus-user-error) (lambda (&rest _) "too big, 1024 KB")))
      (let ((m (claude-compose--add "1" "x" 'sending)))
        (plist-put m :bus 'manager)
        (claude-compose--bus-sync)
        (should (eq 'failed (plist-get m :state)))
        (should (equal "too big, 1024 KB" (plist-get m :error)))
        (should (string-match-p "too big" (claude-transcript-tail-outbox-string claude-compose--outbox)))))))

;;; claude-pending-echo-test.el ends here
