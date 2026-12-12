;;; hold-gesture-test.el --- a held button survives redraws  -*- lexical-binding: t -*-

(require 'ert)
(require 'neomoon-stage-store)
(require 'widgetry-buttons)

(ert-deftest hold-gesture-jitter-does-not-cancel ()
  (let* ((widgetry-button-hold-time 0.05) (n 0) (redraws 0)
         (w (widget-convert 'widgetry-button :value " Go " :confirm 'hold)))
    (cl-letf (((symbol-function 'widgetry-button--redraw) (lambda (_) (cl-incf redraws)))
              ((symbol-function 'widgetry-button--over-p) (lambda (e _) (eq (cadr e) 'on)))
              ;; a movement that names a buffer position, so leaving the button counts
              ((symbol-function 'widgetry-button--event-position) (lambda (_) 1))
              ((symbol-function 'widgetry-read-event)
               (lambda (&rest _)
                 (cl-incf n)
                 (cond ((= n 2) '(mouse-movement off))
                       ((= n 3) '(mouse-movement on))
                       ((< n 14) (sleep-for 0.01) nil)
                       (t '(mouse-1 x))))))
      (should (widgetry-button--hold w))
      (should (<= redraws 30)))))

(provide 'hold-gesture-test)

(ert-deftest hold-gesture-press-defers-until-release ()
  (let ((widgetry-mouse-down nil))
    (should-not (widgetry-gesture-p))
    (let ((last-command-event '(down-mouse-1 nil)))
      (widgetry--note-mouse))
    (should (widgetry-gesture-p))
    (let ((last-command-event '(mouse-1 nil)))
      (widgetry--note-mouse))
    (should-not (widgetry-gesture-p))))

(require 'claude-transcript)
(ert-deftest hold-gesture-press-on-a-link-opens-it ()
  (let (opened)
    (with-temp-buffer
      (insert (propertize "link" 'claude-transcript-url "https://example.org/"))
      (cl-letf (((symbol-function 'browse-url) (lambda (u &rest _) (setq opened u))))
        (let ((win (selected-window)))
          (set-window-buffer win (current-buffer))
          (claude-transcript-widget-mouse
           (list 'down-mouse-1 (list win 2 '(0 . 0) 0))))))
    (should (equal opened "https://example.org/"))))

(ert-deftest hold-gesture-theme-colour-bg-falls-back-dark ()
  (cl-letf (((symbol-function 'widgetry--face-attribute) (lambda (&rest _) "unspecified-bg")))
    (should (equal "#2F2F2F" (widgetry-theme-colour 'default :background)))
    (should (equal "#CBCBCB" (widgetry-theme-colour 'default)))))
