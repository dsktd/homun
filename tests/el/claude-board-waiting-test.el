;;; claude-board-waiting-test.el --- ERT: the board's "Waiting on you" section -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L container/emacs/widgetry -l tests/el/claude-board-waiting-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'cl-lib)
(require 'claude-approve)
(require 'claude-board-waiting)

(defun claude-waiting-test--request (id since agent)
  `((id . ,id) (since . ,since) (agent_name . ,agent) (tool . "Bash")
    (input . ((command . "ls")))))

(defun claude-waiting-test--question ()
  (list :kind 'question :id "u1" :since 0.0 :text "Yes" :buttons '(("a" . "Yes"))))

(ert-deftest claude-waiting-buttons-skip-answered ()
  (should (equal '(("a" . "Yes") ("b" . "No"))
                 (claude-waiting--buttons "Ok? [Yes](neomoon:click/a) [No](neomoon:click/b) [Old](neomoon:click/c?state=done)")))
  (should-not (claude-waiting--buttons "plain text")))

(ert-deftest claude-waiting-items-merge-oldest-first ()
  (let ((question (list :kind 'question :id "u1" :since 50.0 :text "Yes / No" :buttons '(("a" . "Yes")))))
    (cl-letf (((symbol-function 'claude-waiting--questions) (lambda (_) (list question))))
      (let ((items (claude-waiting-items (list (claude-waiting-test--request "r1" 100.0 "bob")
                                               (claude-waiting-test--request "r2" 10.0 "amy"))
                                         nil "f" 200.0)))
        (should (equal '("r2" "u1" "r1") (mapcar (lambda (i) (plist-get i :id)) items)))
        (should (equal '(prompt question prompt) (mapcar (lambda (i) (plist-get i :kind)) items)))))))

(ert-deftest claude-waiting-empty-is-empty ()
  "Nothing waits: no items, so the board draws no section."
  (cl-letf (((symbol-function 'claude-waiting--questions) (lambda (_) nil)))
    (should-not (claude-waiting-items nil nil "f" 1.0))))

(ert-deftest claude-waiting-insert-rows-carry-their-item ()
  (let ((question (claude-waiting-test--question)))
    (with-temp-buffer
      (claude-waiting-insert (list question) '("quiet") 120.0)
      (goto-char (point-min))
      (should (looking-at "Waiting on you (1)"))
      (forward-line)
      (should (eq question (get-text-property (point) 'claude-waiting)))
      (should (string-match-p "2m +\\? Yes" (buffer-substring (point) (line-end-position)))))))

(ert-deftest claude-waiting-act-question-jumps ()
  (let ((question (claude-waiting-test--question)) jumped)
    (with-temp-buffer
      (claude-waiting-insert (list question) nil 1.0)
      (goto-char (point-min)) (forward-line)
      (cl-letf (((symbol-function 'claude-waiting--jump) (lambda (item) (setq jumped item))))
        (claude-waiting-act))
      (should (eq jumped question)))))

(ert-deftest claude-waiting-signature-changes-with-age-minutes ()
  (let ((item (list :kind 'question :id "u1" :since 0.0)))
    (should (equal (claude-waiting-signature (list item) nil 61.0)
                   (claude-waiting-signature (list item) nil 90.0)))
    (should-not (equal (claude-waiting-signature (list item) nil 61.0)
                       (claude-waiting-signature (list item) nil 130.0)))))

(ert-deftest claude-waiting-row-says-how-to-allow-for-the-role ()
  (let ((item (list :kind 'prompt :id "1-1" :since 0.0 :text "m: ls"
                    :request '((id . "1-1") (tool . "Bash")))))
    (cl-letf (((symbol-function 'neomoon-store-file) (lambda (&rest _) "headless")))
      (with-temp-buffer
        (claude-waiting-insert (list item) nil 60.0)
        (should-not (string-match-p "allow in the terminal" (buffer-string)))
        (should (string-match-p "neom role mode manager terminal" (buffer-string)))
        (should (string-match-p "Deny" (buffer-string)))))
    (cl-letf (((symbol-function 'neomoon-store-file) (lambda (&rest _) "terminal")))
      (with-temp-buffer
        (claude-waiting-insert (list item) nil 60.0)
        (should (string-match-p "allow in the terminal" (buffer-string)))))
    (with-temp-buffer
      (claude-waiting-insert (list (plist-put (copy-sequence item) :request '((id . "1-1") (ask . "a9")))) nil 60.0)
      (should (string-match-p "host popup (neom sign)" (buffer-string))))))

(provide 'claude-board-waiting-test)
;;; claude-board-waiting-test.el ends here
