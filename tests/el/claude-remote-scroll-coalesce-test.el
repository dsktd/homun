;;; claude-remote-scroll-coalesce-test.el --- ERT for drag scroll coalescing -*- lexical-binding: t -*-

(require 'ert)
(require 'claude-remote)

(defun claude-remote-test--flood (n pending)
  "Feed N unit drag events with input PENDING; return the inner scrolls' DYs."
  (let ((claude-remote--scroll-owed 0) (claude-remote--scroll-skips 0)
        (touch-screen-current-tool (list 1 nil nil nil nil 0 0 0 0)) calls)
    (cl-letf (((symbol-function 'input-pending-p) (lambda (&rest _) pending)))
      (dotimes (_ n)
        (claude-remote--scroll-coalesce
         (lambda (e) (push (nth 3 e) calls)) (list 'touchscreen-scroll 'w 0 1))))
    (nreverse calls)))

(ert-deftest claude-remote-scroll-coalesce-keeps-distance ()
  "A flood scrolls in fewer calls and the pixels sum to the finger's."
  (let ((calls (claude-remote-test--flood 100 t)))
    (should (< (length calls) 40))
    (should (<= (- 100 (apply #'+ calls)) claude-remote--scroll-max-skips))))

(ert-deftest claude-remote-scroll-coalesce-idle-scrolls-each ()
  (should (equal (make-list 5 1) (claude-remote-test--flood 5 nil))))

(ert-deftest claude-remote-scroll-coalesce-dead-tool-drops-owed ()
  "With the touch tool gone the original is not called and the debt is dropped."
  (let ((claude-remote--scroll-owed 7) (claude-remote--scroll-skips 2)
        (touch-screen-current-tool nil) called)
    (claude-remote--scroll-coalesce (lambda (_) (setq called t)) (list 'touchscreen-scroll 'w 0 1))
    (should-not called)
    (should (zerop claude-remote--scroll-owed))
    (should (zerop claude-remote--scroll-skips))))

(ert-deftest claude-remote-scroll-coalesce-reset-on-touch-end ()
  (let ((claude-remote--scroll-owed 7) (claude-remote--scroll-skips 2))
    (claude-remote--scroll-reset)
    (should (zerop claude-remote--scroll-owed))
    (should (zerop claude-remote--scroll-skips))))
