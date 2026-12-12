;;; claude-remote-touch-up-test.el --- ERT for the touch lift guard -*- lexical-binding: t -*-

(require 'ert)
(require 'claude-remote)

(ert-deftest claude-remote-touch-up-guard-drops-a-bad-lift ()
  "A wrong-type-argument from touch-screen.el ends the touch instead of signalling."
  (let ((touch-screen-current-tool '(1 w)) (touch-screen-aux-tool nil)
        (touch-screen-current-timer nil))
    (should-not (claude-remote--touch-up-guard
                 (lambda (&rest _) (signal 'wrong-type-argument '(number-or-marker-p nil)))))
    (should-not touch-screen-current-tool)
    (should (eq 'ok (claude-remote--touch-up-guard (lambda (&rest _) 'ok))))))

(ert-deftest claude-remote-touch-up-guard-leaves-other-errors ()
  (should-error (claude-remote--touch-up-guard (lambda (&rest _) (error "other")))))
