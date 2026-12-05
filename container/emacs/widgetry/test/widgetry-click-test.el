;;; widgetry-click-test.el --- Tests for double and triple clicks -*- lexical-binding: t; -*-

(require 'ert)
(require 'cl-lib)
(require 'widgetry-button)
(require 'widgetry-toggle)
(require 'widgetry-chips)

(defun widgetry-click-test--event (type pos)
  "A mouse event of TYPE at POS in the selected window."
  (list type (list (selected-window) pos '(0 . 0) 0)))

(defun widgetry-click-test--press (map type pos)
  "Run what MAP binds to TYPE at POS, then release as a fast clicker would."
  (let* ((release (widgetry-click-test--event
                   (pcase type
                     ('double-down-mouse-1 'double-mouse-1)
                     ('triple-down-mouse-1 'triple-mouse-1)
                     (_ 'mouse-1))
                   pos))
         (unread-command-events (list release))
         (command (lookup-key map (vector type))))
    (should (commandp command))
    (funcall command (widgetry-click-test--event type pos))))

(defmacro widgetry-click-test--with-button (args count &rest body)
  (declare (indent 2))
  `(with-temp-buffer
     (set-window-buffer (selected-window) (current-buffer))
     (let* ((,count 0)
            (widget (apply #'widget-create 'widgetry-button
                           :notify (lambda (&rest _) (cl-incf ,count))
                           ,args)))
       (widget-setup)
       (goto-char (widget-get widget :from))
       (unwind-protect (progn ,@body)
         (cancel-function-timers #'widgetry-button--release)
         (widgetry-button--hint-end widget)))))

(ert-deftest widgetry-click-double-and-triple-press-a-button-once ()
  (dolist (type '(double-down-mouse-1 triple-down-mouse-1))
    (widgetry-click-test--with-button '(:value " Run ") count
      (widgetry-click-test--press widgetry-button-map type (point))
      (should (= count 1)))))

(ert-deftest widgetry-click-double-does-not-skip-a-hold ()
  (dolist (type '(double-down-mouse-1 triple-down-mouse-1))
    (widgetry-click-test--with-button '(:value " Run " :confirm hold) count
      (widgetry-click-test--press widgetry-button-map type (point))
      (should (= count 0)))))

(ert-deftest widgetry-click-double-does-not-skip-a-drag ()
  (dolist (type '(double-down-mouse-1 triple-down-mouse-1))
    (widgetry-click-test--with-button '(:value " Run " :confirm t) count
      (widgetry-click-test--press widgetry-button-map type (point))
      (should (= count 0)))))

(ert-deftest widgetry-click-two-quick-presses-notify-once ()
  (widgetry-click-test--with-button '(:value " Send ") count
    (widgetry-click-test--press widgetry-button-map 'down-mouse-1 (point))
    (widgetry-click-test--press widgetry-button-map 'double-down-mouse-1 (point))
    (should (= count 1))))

(ert-deftest widgetry-click-every-widget-map-takes-multi-clicks ()
  (dolist (map (list widgetry-button-map widgetry-toggle-map widgetry-chips-map))
    (dolist (type '(double-down-mouse-1 triple-down-mouse-1))
      (should (eq (lookup-key map (vector type))
                  (lookup-key map [down-mouse-1]))))))

(ert-deftest widgetry-click-bind-copies-clicks-and-presses ()
  (let ((map (make-sparse-keymap)) (area (make-sparse-keymap)))
    (define-key map [mouse-1] #'ignore)
    (define-key map [down-mouse-1] #'identity)
    (define-key area [mouse-1] #'car)
    (define-key map [mode-line] area)
    (define-key map [double-mouse-1] #'always)
    (widgetry-click-bind map)
    (should (eq (lookup-key map [triple-mouse-1]) #'ignore))
    (should (eq (lookup-key map [double-down-mouse-1]) #'identity))
    (should (eq (lookup-key map [triple-down-mouse-1]) #'identity))
    (should (eq (lookup-key map [mode-line double-mouse-1]) #'car))
    (should (eq (lookup-key map [double-mouse-1]) #'always))))

;;; widgetry-click-test.el ends here
