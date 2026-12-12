;;; 00-bus-guard-test.el --- ERT: no test writes to the real ~/claude/.services -*- lexical-binding: t -*-
;; Loaded first (the name sorts first).  A test that sends an alarm (claude-bus-send, the dashboard ask
;; path, homun-msg) must go to a bus of its own, never the live manager's.  This file makes every write under the real
;; ~/claude/.services signal an error, so a test that reaches it fails instead of waking the manager.

(require 'ert)

(defconst bus-guard-test--real
  (file-name-as-directory (expand-file-name ".services" (expand-file-name "claude" (or (getenv "HOMUN_REAL_HOME") (getenv "HOME") "~"))))
  "The live services directory, tests/el/run.sh exports the real HOME as HOMUN_REAL_HOME before it replaces HOME.")

(defun bus-guard-test--check (file)
  "Signal an error when FILE is under the real services directory."
  (when (and (stringp file) (string-prefix-p bus-guard-test--real (expand-file-name file)))
    (error "Test wrote to the live services directory: %s" file)))

(when noninteractive
(dolist (spec '((write-region . 2) (rename-file . 1) (copy-file . 1) (make-directory . 0)
                 (delete-file . 0) (make-symbolic-link . 1)))
  (let ((n (cdr spec)))
    (advice-add (car spec) :before (lambda (&rest args) (bus-guard-test--check (nth n args)))
                '((name . bus-guard-test))))))

(ert-deftest bus-guard-test-blocks-live-services ()
  "A write to the real services directory signals.  Batch only: the guard is not installed in a running daemon."
  (skip-unless noninteractive)
  (should-error (write-region "x" nil (expand-file-name "bus/manager/inbox.jsonl" bus-guard-test--real))))

;;; 00-bus-guard-test.el ends here
