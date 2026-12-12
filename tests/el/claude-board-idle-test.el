;;; claude-board-idle-test.el --- ERT: an unchanged board costs next to nothing -*- lexical-binding: t -*-
;; bin/neom-ert tests/el/claude-board-idle-test.el

(require 'ert)
(require 'cl-lib)
(require 'claude-board)

(defun claude-board-idle-test--tasks (n)
  (let ((i 0))
    (cl-loop repeat n
             collect (list :kind 'job :running t :desc (format "job %d" (cl-incf i)) :type "job"
                           :transcript (format "/x/%d" i) :started (+ 10 i)))))

(ert-deftest claude-board-idle-draw-is-cheap ()
  "A draw of 20 unchanged rows costs under a third of a forced draw."
  (let ((tasks (claude-board-idle-test--tasks 20)))
    (cl-letf (((symbol-function 'claude-board--mains) #'ignore)
              ((symbol-function 'claude-board--tasks) (lambda () tasks))
              ((symbol-function 'claude-board--meters) #'ignore)
              ((symbol-function 'claude-touch) #'ignore))
      (with-temp-buffer
        (claude-board-mode)
        (set-window-buffer (selected-window) (current-buffer))
        (unwind-protect
            (progn
              (claude-board--draw)
              ;; relative to a forced draw of the same rows, so load scales both sides
              (let* ((n 50)
                     (time (lambda (force)
                             (let ((t0 (float-time)))
                               (dotimes (_ n) (claude-board--draw force))
                               (/ (- (float-time) t0) n))))
                     (full (funcall time t))
                     (idle (funcall time nil)))
                (message "idle draw: %.2f ms, full draw %.2f ms" (* 1000 idle) (* 1000 full))
                (should (< idle (/ full 3)))))
          (neomoon-sched-cancel (cons 'board-resize (current-buffer))))))))
