;;; widgetry-hold-cue-test.el --- cue and hint of hold and drag buttons  -*- lexical-binding: t; -*-
(require 'ert)
(require 'widgetry-button)

(defun hold-cue-test--label (confirm &optional hint)
  (with-temp-buffer
    (let ((w (widget-convert 'widgetry-button :value " Release now " :confirm confirm)))
      (when hint (widget-put w :hint t))
      (widgetry-button--label w))))

(ert-deftest widgetry-hold-cue-idle ()
  (should (equal (hold-cue-test--label 'hold) " ◉ Hold: Release now "))
  (should (equal (hold-cue-test--label t) " ▸ Drag: Release now "))
  (should (equal (hold-cue-test--label nil) " Release now ")))

(ert-deftest widgetry-hold-cue-hint ()
  (should (string-match-p "Hold to confirm" (hold-cue-test--label 'hold t)))
  (should (string-match-p "drag" (hold-cue-test--label t t))))

(ert-deftest widgetry-hold-cue-touch-bound ()
  (should (eq (lookup-key widgetry-button-hold-map [touchscreen-begin]) #'widgetry-button-touch))
  (should (eq (lookup-key widgetry-button-hold-map [down-mouse-1]) #'widgetry-button-drag)))

(require 'widgetry-buttons)

(defmacro hold-cue-test--group (&rest body)
  "Run BODY in a buffer with a group of a plain and a hold segment.
EV is a touch on the group; SEG the index of the segment that
`widgetry-buttons--event-segment' answers."
  `(with-temp-buffer
     (let* ((group (widget-create 'widgetry-buttons
                                  :buttons (list (list :label "Aa")
                                                 (list :label "Bb" :confirm 'hold))))
            (ev (list 'touchscreen-begin
                      (cons 0 (list (selected-window) (marker-position (widget-get group :from)) '(1 . 1) 0))))
            (seg nil))
       (widget-setup)
       (set-window-buffer (selected-window) (current-buffer))
       (cl-letf (((symbol-function 'widgetry-buttons--event-segment)
                  (lambda (&rest _) (nth seg (widget-get group :segments)))))
         ,@body))))

(ert-deftest widgetry-hold-cue-group-touch ()
  (hold-cue-test--group
   (setq seg 1)
   (let ((last-input-event ev))
     (should (eq (widgetry-buttons--touch-filter 'cmd) 'cmd)))
   (let ((called nil))
     (cl-letf (((symbol-function 'widgetry-button-touch)
                (lambda (_e s) (setq called s))))
       (widgetry-buttons-touch ev))
     (should (eq called (nth 1 (widget-get group :segments)))))))

(ert-deftest widgetry-hold-cue-group-plain-falls-through ()
  (hold-cue-test--group
   (setq seg 0)
   (let ((last-input-event ev))
     (should-not (widgetry-buttons--touch-filter 'cmd)))
   (should-not (widgetry-buttons--touch-segment ev))
   ;; the tap path is the group's unchanged mouse bindings
   (should (eq (lookup-key widgetry-buttons-map [down-mouse-1]) #'widgetry-buttons-drag))
   (should (eq (lookup-key widgetry-buttons-map (kbd "RET")) #'widgetry-buttons-press))))
