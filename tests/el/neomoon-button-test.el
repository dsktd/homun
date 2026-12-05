;;; neomoon-button-test.el --- ERT for the button keymap -*- lexical-binding: t -*-

(require 'ert)
(require 'neomoon-button)

(ert-deftest neomoon-button-touch-binds-every-line ()
  "On the phone a tap in the header, tab or mode line runs the button itself."
  (let ((map (neomoon-button--keymap #'ignore t)))
    (dolist (line '(header-line tab-line mode-line))
      (should (commandp (lookup-key map (vector line 'touchscreen-begin)))))))

(ert-deftest neomoon-button-string-options ()
  "The string button: a role, an action on RET and a click, a tooltip; a disabled or
busy one, or one without an action, runs nothing."
  (with-temp-buffer
    (let* ((n 0)
           (live (neomoon-button "Go" 'primary (lambda () (setq n (1+ n))) nil :help "Go there")))
      (should (string-match-p "Go" live))
      (should (eq (get-text-property 0 'neomoon-button-role live) 'primary))
      (should (equal (get-text-property 0 'help-echo live) "Go there"))
      ;; Three separate presses, not a fast double click
      (dolist (key (list (kbd "RET") [mouse-1] [header-line mouse-1]))
        (let ((double-click-time 0))
          (funcall (lookup-key (get-text-property 0 'keymap live) key))))
      (should (= n 3))
      (dolist (dead (list (neomoon-button "Go" 'disabled #'ignore nil :help "Not now")
                          (neomoon-button "Go" 'busy #'ignore)
                          (neomoon-button "Go" 'secondary)))
        (should-not (get-text-property 0 'keymap dead)))
      (should (equal (get-text-property 0 'help-echo (neomoon-button "Go" 'disabled #'ignore nil :help "Not now"))
                     "Not now"))
      (should (string-match-p "Go…" (neomoon-button "Go" 'busy #'ignore))))))

(ert-deftest neomoon-button-insert-options ()
  "The live button: every role is its label face, a press runs the action, a tooltip,
hold and drag confirms that fill in the role's colour, and a disabled one ignores
the press."
  (with-temp-buffer
    (let* ((n 0) (act (lambda () (setq n (1+ n)))))
      (dolist (role neomoon-button-roles)
        (let ((w (neomoon-button-insert "Go" role act)))
          (should (equal (widget-value w) " Go "))
          (should (eq (widget-get w :label-face) (neomoon-button--face role)))
          (should (eq (and (widget-get w :disabled) t) (and (memq role '(disabled busy)) t)))))
      (let ((plain (neomoon-button-insert "Go" 'secondary act :help "Go there")))
        (should (equal (widget-get plain :help-echo) "Go there"))
        (should-not (widget-get plain :confirm))
        (should (widgetry-button--press plain))
        (should (= n 1)))
      (let ((off (neomoon-button-insert "Go" 'secondary act :disabled t)))
        (should-not (widgetry-button--press off))
        (should (= n 1)))
      (let ((hold (neomoon-button-insert "Stop" 'danger act :confirm 'hold))
            (drag (neomoon-button-insert "Wipe" 'danger act :confirm 'drag))
            (pick (neomoon-button-insert "Allow" 'primary act :confirm 'hold)))
        (should (eq (widgetry-button--kind hold) 'hold))
        (should (eq (widgetry-button--kind drag) 'drag))
        (should (eq (widget-get hold :fill-face) 'widgetry-button-fill))
        (should (eq (widget-get pick :fill-face) 'widgetry-button-fill-choice))
        ;; A first press of a confirm button only shows its hint
        (widgetry-button--press hold)
        (should (= n 1))
        ;; The confirmed press runs the action once
        (widgetry-button--do-press hold)
        (should (= n 2))))))

(provide 'neomoon-button-test)
