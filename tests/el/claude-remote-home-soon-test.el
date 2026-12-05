;;; claude-remote-home-soon-test.el --- ERT for the deferred Home draw -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/claude-remote-home-soon-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'claude-remote-home)

(ert-deftest claude-remote-home-soon-skips-a-hidden-home ()
  "The draw a record asked for is dropped when *homun* left the screen meanwhile."
  (let ((claude-remote-home--timer nil) (shown t) (draws 0) timer-fn)
    (cl-letf (((symbol-function 'get-buffer-window) (lambda (&rest _) shown))
              ((symbol-function 'run-at-time) (lambda (_s _r fn) (setq timer-fn fn) 'timer))
              ((symbol-function 'claude-remote-home-draw) (lambda () (cl-incf draws))))
      (claude-remote-home-soon)
      (setq shown nil)
      (funcall timer-fn)
      (should (= 0 draws))
      (should-not claude-remote-home--timer)
      (setq shown t)
      (claude-remote-home-soon)
      (funcall timer-fn)
      (should (= 1 draws)))))

;;; claude-remote-home-soon-test.el ends here
