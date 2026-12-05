;;; claude-transcript-toolrows-test.el --- ERT for the SendMessage row -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/claude-transcript-toolrows-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'claude-transcript)
(require 'claude-transcript-toolrows)

(defun claude-transcript-toolrows-test--with (fn)
  (let ((claude-transcript--tools (make-hash-table :test #'equal))
        (claude-transcript--results (make-hash-table :test #'equal)))
    (puthash "t1" '("Agent" . ((description . "Fix the gate"))) claude-transcript--tools)
    (puthash "t1" '((content . "agentId: abc123def")) claude-transcript--results)
    (funcall fn)))

(ert-deftest claude-transcript-toolrows-agent-description ()
  (claude-transcript-toolrows-test--with
   (lambda ()
     (should (equal (claude-transcript--agent-description "abc123def") "Fix the gate"))
     (should-not (claude-transcript--agent-description "zzz")))))

(ert-deftest claude-transcript-toolrows-message-row ()
  (claude-transcript-toolrows-test--with
   (lambda ()
     (should (equal (claude-transcript--row-message
                     "SendMessage" '((to . "abc123def") (summary . "go")) nil)
                    "Fix the gate · go"))
     (should (equal (claude-transcript--row-message "SendMessage" '((to . "mech")) nil)
                    "mech"))
     (should (equal (substring-no-properties (claude-transcript--status-message "m1")) "queued")))))
