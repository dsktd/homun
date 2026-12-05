;;; neomoon-role-test.el --- ERT for neomoon-role -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/neomoon-role-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'neomoon-role)
(require 'claude-board)

(ert-deftest neomoon-role-next-cycles ()
  (let ((roles '("manager" "mechanic" "coach")))
    (should (equal "mechanic" (neomoon-role-next 1 roles "manager")))
    (should (equal "manager" (neomoon-role-next 1 roles "coach")))
    (should (equal "coach" (neomoon-role-next -1 roles "manager")))
    (should (equal "manager" (neomoon-role-next -1 roles "mechanic")))))

(ert-deftest neomoon-role-list-needs-a-live-or-recent-transcript ()
  (let ((old (make-temp-file "role"))
        (new (make-temp-file "role")))
    (set-file-times old (time-subtract nil (* 30 86400)))
    (cl-letf (((symbol-function 'neomoon-role--keys) (lambda () '("manager" "mechanic" "coach" "voice" "intake")))
              ((symbol-function 'neomoon-role--alive) (lambda () '("voice")))
              ((symbol-function 'claude-board--mains)
               (lambda ()
                 (list (list :role 'manager :transcript new) (list :role 'mechanic :transcript new)
                       (list :role 'coach :transcript old) (list :role 'voice :transcript old)))))
      (should (equal '("manager" "mechanic" "voice") (neomoon-role-list))))))

(ert-deftest neomoon-switch-role-composes-to-the-next-role ()
  (let (to)
    (cl-letf (((symbol-function 'neomoon-role-list) (lambda () '("manager" "mechanic")))
              ((symbol-function 'neomoon-role-current) (lambda () "manager"))
              ((symbol-function 'claude-compose-to) (lambda (role) (setq to role)))
              ((symbol-function 'claude-role-name) (lambda (role) role)))
      (neomoon-switch-role)
      (should (eq 'mechanic to))
      (neomoon-switch-role-previous)
      (should (eq 'mechanic to)))))

(provide 'neomoon-role-test)
;;; neomoon-role-test.el ends here
