;;; claude-remote-touch-dead-window-test.el --- ERT: a window deleted under the finger ends the touch quietly -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L container/emacs/widgetry -l tests/el/claude-remote-touch-dead-window-test.el -f ert-run-tests-batch-and-exit
;;
;; touch-screen.el keeps the window a touch began in (`touch-screen-current-tool').  A layout
;; rebuild that deletes it while the finger is down made every later move of that finger fail
;; with "#<window 11> is not a live window".  The events go through the real
;; `touch-screen-handle-touch'.

(require 'ert)
(require 'cl-lib)
(require 'touch-screen)
(require 'claude-remote)

(defun claude-remote-touch-dead-window-test--posn (window x y)
  "A touch position at pixel X, Y of WINDOW."
  (list window 1 (cons x y) 0 nil 1 '(0 . 0) nil (cons x y) '(10 . 20)))

(defmacro claude-remote-touch-dead-window-test--with-touch (window-var &rest body)
  "Run BODY with the phone's touch advice on and finger 0 down in a second window.
WINDOW-VAR is bound to that window; the touch state is put back afterwards,
`touch-screen-events-received' too: the real handler sets it, and left on it makes
every later widgetry gesture read with `read-key', which blocks a batch run."
  (declare (indent 1))
  `(let* ((touch-screen-current-tool nil) (touch-screen-aux-tool nil)
          (touch-screen-current-timer nil) (touch-screen-events-received nil)
          (,window-var (split-window))
          (start (claude-remote-touch-dead-window-test--posn ,window-var 50 50)))
     ;; No setup call: loading claude-remote.el is enough, as in a live reload on the phone.
     (unwind-protect
         (progn
           (setq touch-screen-current-tool
                 (list 0 ,window-var '(50 . 50) nil start nil nil nil nil '(50 . 50) '(50 . 50))
                 touch-screen-current-timer (run-at-time 60 nil #'ignore))
           ,@body)
       (when (timerp touch-screen-current-timer) (cancel-timer touch-screen-current-timer))
       (when (window-live-p ,window-var) (delete-window ,window-var)))))

(ert-deftest claude-remote-touch-move-after-its-window-was-deleted-is-dropped ()
  "The finger moves on over another window after its own was deleted: no error,
and the touch and its long-press timer are forgotten."
  (claude-remote-touch-dead-window-test--with-touch window
    (let ((timer touch-screen-current-timer)
          (move (claude-remote-touch-dead-window-test--posn (selected-window) 60 80)))
      (delete-window window)
      (should-not (catch 'input-event
                    (touch-screen-handle-touch `(touchscreen-update ((0 . ,move))) nil)
                    nil))
      (should-not touch-screen-current-tool)
      (should-not touch-screen-current-timer)
      (should-not (memq timer timer-list)))))

(ert-deftest claude-remote-touch-lift-after-its-window-was-deleted-is-dropped ()
  "The finger lifts after its window was deleted: no error, nothing is clicked."
  (claude-remote-touch-dead-window-test--with-touch window
    (let ((lift (claude-remote-touch-dead-window-test--posn (selected-window) 60 80)))
      (delete-window window)
      (should-not (catch 'input-event
                    (touch-screen-handle-touch `(touchscreen-end (0 . ,lift)) nil)
                    nil))
      (should-not touch-screen-current-tool))))

(ert-deftest claude-remote-touch-in-a-live-window-is-kept ()
  "A touch whose window is still there is left to touch-screen.el."
  (claude-remote-touch-dead-window-test--with-touch window
    (let ((tool touch-screen-current-tool) (timer touch-screen-current-timer))
      (claude-remote--touch-drop-dead)
      (should (eq tool touch-screen-current-tool))
      (should (eq timer touch-screen-current-timer))
      (should (memq timer timer-list)))))

(provide 'claude-remote-touch-dead-window-test)
;;; claude-remote-touch-dead-window-test.el ends here
