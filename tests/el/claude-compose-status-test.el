;;; claude-compose-status-test.el --- ERT for the compose box's working status -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L container/emacs/widgetry -l tests/el/claude-compose-status-test.el -f ert-run-tests-batch-and-exit
(require 'ert)
(require 'claude-compose-status)

(ert-deftest claude-compose-status-keeps-its-width ()
  "Neither the clock nor the call changes the width of the status."
  (let ((now 1000.0))
    (cl-letf (((symbol-function 'float-time) (lambda (&rest _) now)))
      (let ((widths (cl-loop for (start call) in `((995.0 nil) (400.0 ((name . "Bash") (input (command . "ls"))))
                                                   (-5000.0 ((name . "Agent") (input (description . ,(make-string 90 ?x))))))
                             collect (string-width (claude-compose--status-string (list :start start :call call))))))
        (should (= 1 (length (delete-dups widths))))))))

(ert-deftest claude-compose-status-dot-is-a-shader-glyph-in-neomacs ()
  (cl-letf (((symbol-function 'neomoon-apps-first)
             (lambda (_point kind &rest _) (and (eq kind 'pulse) (propertize " " 'display '(surface :id 1))))))
    (should (equal '(surface :id 1)
                   (get-text-property 1 'display (claude-compose--status-string (list :start (float-time))))))))
