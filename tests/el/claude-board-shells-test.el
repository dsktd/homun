;;; claude-board-shells-test.el --- ERT: background shells as marks on their parent -*- lexical-binding: t -*-
;; bin/neom-ert tests/el/claude-board-shells-test.el

(require 'ert)
(require 'claude-board)
(require 'claude-board-shells)

(defun claude-board-shells-test--cmds (row)
  (mapcar (lambda (s) (plist-get s :command)) (plist-get row :shells)))

(ert-deftest claude-board-shells-fold-into-their-parent ()
  "Shells are no rows: a spinner count on the parent, the error mark on failure."
  (let* ((agent (list :kind 'subagent :id "a1" :desc "Dig" :running t :started 1))
         (main (list :kind 'main :role 'manager :id "m" :started 0))
         (rows (claude-board-shells-fold
                (list main agent
                      (list :kind 'shell :parent-agent "a1" :running t :command "make")
                      (list :kind 'shell :parent-agent "a1" :status 'failed :command "bad")
                      (list :kind 'shell :parent-agent "a1" :status 'done :command "ok")
                      (list :kind 'shell :running t :command "orphan"))))
         (a (seq-find (lambda (r) (equal (plist-get r :id) "a1")) rows))
         (m (seq-find (lambda (r) (eq (plist-get r :kind) 'main)) rows)))
    (should (= 2 (length rows)))
    (should (equal '("make" "bad") (claude-board-shells-test--cmds a)))
    (should (equal '("orphan") (claude-board-shells-test--cmds m)))
    (should-not (plist-get agent :shells))
    (let ((mark (claude-board-shells-mark a)))
      (should (string-match-p "✗ 1" mark))
      (should (string-match-p "\\$ make\n✗ bad" (get-text-property 0 'help-echo mark))))))

(ert-deftest claude-board-shells-stay-rows-without-a-manager ()
  (should (= 1 (length (claude-board-shells-fold
                        (list (list :kind 'shell :running t)))))))
