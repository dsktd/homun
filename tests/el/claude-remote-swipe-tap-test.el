;;; claude-remote-swipe-tap-test.el --- ERT: a button is pressed by a tap, not a scroll -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L container/emacs/apps -L container/emacs/widgetry -l tests/el/claude-remote-swipe-tap-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'cl-lib)
(require 'widgetry-button)
(require 'claude-remote-swipe)

(defvar touch-screen-events-received)

(defun claude-remote-swipe-tap-test--run (events &optional confirm hold)
  "Touch a button, EVENTS read after the touch; return how often it was pressed."
  (with-temp-buffer
    (let* ((count 0)
           (widget (widget-create 'widgetry-button :value " Go "
                                  :confirm (if hold 'hold confirm)
                                  :notify (lambda (&rest _) (cl-incf count))))
           (queue events)
           (touch-screen-events-received t)
           (win (selected-window))
           (down (list 'down-mouse-1 (list win 1 '(100 . 50) 0))))
      (widget-setup)
      (goto-char (widget-get widget :from))
      (claude-remote-swipe-setup)
      (unwind-protect
          (cl-letf (((symbol-function 'widgetry-read-event)
                     (lambda (&optional _t) (pop queue)))
                    ((symbol-function 'read-event)
                     (lambda (&rest _)
                       (let ((next (pop queue)))
                         (when (eq next 'wait) (sleep-for 0.05) (setq next nil))
                         next)))
                    ((symbol-function 'widgetry-button--over-p) #'always)
                    ((symbol-function 'widgetry-button--redraw) #'ignore))
            (if hold
                (widgetry-button-touch
                 (list 'touchscreen-begin (cons 1 (list win 1 '(100 . 50) 0)))
                 widget)
              (widgetry-button--drag-confirm down widget)))
        (advice-remove 'widgetry-button--drag-confirm #'claude-remote-tap--drag)
        (advice-remove 'widgetry-button-touch #'claude-remote-tap--touch)
        (dolist (press '(widgetry-button--press widgetry-button--do-press))
          (advice-remove press #'claude-remote-tap--press-guard))
        (advice-remove 'touch-screen-handle-touch #'claude-remote-swipe--advice))
      count)))

(defun claude-remote-swipe-tap-test--at (kind x y)
  "A KIND touch event at X, Y."
  (let ((posn (list (selected-window) 1 (cons x y) 0)))
    (if (eq kind 'touchscreen-update)
        (list kind (list (cons 1 posn)))
      (list kind (cons 1 posn)))))

(ert-deftest claude-remote-tap-presses ()
  (should (= 1 (claude-remote-swipe-tap-test--run
                (list (claude-remote-swipe-tap-test--at 'touchscreen-update 103 52)
                      (claude-remote-swipe-tap-test--at 'touchscreen-end 103 52))))))

(ert-deftest claude-remote-tap-drag-scrolls-instead ()
  (should (= 0 (claude-remote-swipe-tap-test--run
                (list (claude-remote-swipe-tap-test--at 'touchscreen-update 100 90)
                      (claude-remote-swipe-tap-test--at 'touchscreen-end 100 90))))))

(ert-deftest claude-remote-tap-long-touch-is-no-tap ()
  (let ((claude-remote-tap-time -1))
    (should (= 0 (claude-remote-swipe-tap-test--run
                  (list (claude-remote-swipe-tap-test--at 'touchscreen-end 100 50)))))))

(ert-deftest claude-remote-tap-hold-without-moving-confirms ()
  (let ((widgetry-button-hold-time 0.01))
    (should (= 1 (claude-remote-swipe-tap-test--run
                  (list 'wait nil
                        (claude-remote-swipe-tap-test--at 'touchscreen-end 100 50))
                  nil t)))))

(ert-deftest claude-remote-tap-hold-that-moves-never-confirms ()
  (let ((widgetry-button-hold-time 0.01))
    (should (= 0 (claude-remote-swipe-tap-test--run
                  (list 'wait
                        (claude-remote-swipe-tap-test--at 'touchscreen-update 100 90)
                        (claude-remote-swipe-tap-test--at 'touchscreen-end 100 90))
                  nil t)))))

(defun claude-remote-swipe-tap-test--chips (events)
  "Feed touch EVENTS, then click a chips widget; return how often it toggled."
  (let ((count 0) (touch-screen-events-received t) (claude-remote-tap--last nil))
    (unwind-protect
        (progn
          (claude-remote-swipe-setup)
          (cl-letf (((symbol-function 'widgetry-chips-toggle)
                     (lambda (&rest _) (cl-incf count))))
            ;; setup advised the real function: advise the stub the same way
            (advice-add 'widgetry-chips-toggle :around #'claude-remote-tap--click-guard)
            (dolist (event events) (claude-remote-tap--note event))
            (widgetry-chips-toggle nil)))
      (dolist (command claude-remote-tap-commands)
        (advice-remove command #'claude-remote-tap--click-guard))
      (advice-remove 'widgetry-button--drag-confirm #'claude-remote-tap--drag)
      (advice-remove 'widgetry-button-touch #'claude-remote-tap--touch)
      (dolist (press '(widgetry-button--press widgetry-button--do-press))
        (advice-remove press #'claude-remote-tap--press-guard))
      (advice-remove 'touch-screen-handle-touch #'claude-remote-swipe--advice))
    count))

(ert-deftest claude-remote-tap-click-command-ignores-scroll ()
  (require 'widgetry-chips)
  (should (= 1 (claude-remote-swipe-tap-test--chips
                (list (claude-remote-swipe-tap-test--at 'touchscreen-begin 100 50)
                      (claude-remote-swipe-tap-test--at 'touchscreen-update 102 52)))))
  (should (= 0 (claude-remote-swipe-tap-test--chips
                (list (claude-remote-swipe-tap-test--at 'touchscreen-begin 100 50)
                      (claude-remote-swipe-tap-test--at 'touchscreen-update 100 90)))))
  (should (= 0 (claude-remote-swipe-tap-test--chips
                (list (claude-remote-swipe-tap-test--at 'touchscreen-begin 100 50)
                      (list 'touchscreen-scroll (selected-window) 0 30))))))

;;; claude-remote-swipe-tap-test.el ends here
