;;; nm-widget-test.el --- the click rule and the value state of widgets -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-widget)

(ert-deftest nm-widget-a-button-is-text-with-an-action-and-a-face ()
  (let ((b (nm-widget-button "Send" 'primary #'ignore :help "go")))
    (should (equal (substring-no-properties b) " Send "))
    (should (eq (get-text-property 1 'face b) 'nm-button-primary))
    (should (eq (get-text-property 1 'keymap b) nm-widget-map))
    (should (equal (get-text-property 1 'help-echo b) "go")))
  (dolist (b (list (nm-widget-button "Wait" 'disabled #'ignore) (nm-widget-button "Show" 'secondary nil)))
    (should-not (get-text-property 1 'nm-widget b))
    (should-not (get-text-property 1 'keymap b))))

(ert-deftest nm-widget-press-acts-only-on-a-widget ()
  (with-temp-buffer
    (let (pressed)
      (insert "plain text " (nm-widget-button "Go" 'primary (lambda () (push 'go pressed))))
      (goto-char 3)
      (nm-widget-press)
      (should-not pressed)                  ; the click rule: elsewhere nothing happens
      (should (= (point) 3))
      (goto-char (point-max))
      (goto-char (- (point) 2))
      (nm-widget-press)
      (should (equal pressed '(go))))))

(ert-deftest nm-widget-a-failing-or-running-press-is-not-silent ()
  (with-temp-buffer
    (let (warned msgs)
      (insert (nm-widget-button "Bad" 'primary (lambda () (error "boom"))))
      (goto-char 2)
      (cl-letf (((symbol-function 'display-warning) (lambda (_ text &rest _) (push text warned))))
        (nm-widget-press))
      (should (string-match-p "boom" (car warned)))
      ;; a press while another runs is refused out loud
      (cl-letf (((symbol-function 'message) (lambda (f &rest a) (push (apply #'format f a) msgs))))
        (let ((nm-widget--running t)) (nm-widget-press)))
      (should (equal msgs '("Already pressed"))))))

(ert-deftest nm-widget-confirm-arms-on-the-first-press ()
  (with-temp-buffer
    (let (n)
      (insert (nm-widget-button "Drop" 'danger (lambda () (push 1 n)) :confirm t))
      (goto-char 2)
      (nm-widget-press)
      (should-not n)
      (nm-widget-press)
      (should (equal n '(1)))
      (nm-widget-press)                     ; armed again, not acted
      (should (equal n '(1))))))

(ert-deftest nm-widget-values-are-state-and-an-answer-is-an-op ()
  (let ((nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil) (nm-state--subs nil) said)
    (should (eq (nm-widget-value "u1" "vol" 'none) 'none))
    (nm-widget-set "u1" "vol" 0.4)
    (nm-widget-set "u1" "vol" 0.6)
    (nm-widget-set "u2" "vol" 1)
    (should (= (nm-widget-value "u1" "vol") 0.6))
    (should (= (length (nm-get "ui/widgets")) 2))
    (cl-letf (((symbol-function 'nm-op-say) (lambda (role text) (push (list role text) said) "id")))
      (should (equal (nm-widget-answer "r" "[clicked yes on u1]") "id")))
    (should (equal said '(("r" "[clicked yes on u1]"))))))

(ert-deftest nm-widget-answers-are-read-from-the-users-blocks ()
  (let ((nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil) (nm-state--subs nil))
    (nm-state-load "session/r"
                   '((blocks ((type . "text") (text . "[clicked no on m1]"))
                             ((type . "user") (text . "[clicked yes on m1] neomoon:click/yes?state=done"))
                             ((type . "user") (text . "[set vol=0.4 mute=off on m1] x [clicked other on m2]")))))
    (should (equal (nm-widget-answers "r" "m1") '(("yes" . t) ("vol" . "0.4") ("mute" . "off"))))
    (should (equal (nm-widget-answers "r" "m2") '(("other" . t))))
    (should-not (nm-widget-answers "r" "m3"))))

(ert-deftest nm-widget-a-click-sends-once-and-an-answered-group-is-inert ()
  (let ((nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil) (nm-state--subs nil)
        (nm-widget-context '("r" . "m1")) sent)
    (cl-letf (((symbol-function 'nm-op-say) (lambda (role text) (push (list role text) sent) "id"))
              ((symbol-function 'nm-op-list) (lambda (&rest _) (and sent `(((text . ,(cadr (car sent)))))))))
      (with-temp-buffer
        (insert (nm-widget-click "Yes" "yes" '("yes" "no")))
        (goto-char 2)
        (nm-widget-press)
        (nm-widget-press)                   ; already waiting in ui/ops: no second op
        (should (equal sent '(("r" "[clicked yes on m1] neomoon:click/yes?state=done"))))))
    (nm-state-load "session/r" '((blocks ((type . "user") (text . "[clicked no on m1]")))))
    (should-not (get-text-property 1 'nm-widget (nm-widget-click "Yes" "yes" '("yes" "no"))))
    (should (string-match-p "✓ No" (nm-widget-click "No" "no" '("yes" "no"))))
    (let ((nm-widget-context nil))
      (should-not (get-text-property 1 'nm-widget (nm-widget-click "Yes" "yes"))))))

(provide 'nm-widget-test)
;;; nm-widget-test.el ends here
