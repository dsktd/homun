;;; claude-compose-emoji-test.el --- ERT for the compose emoji picker -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/claude-compose-emoji-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'neomoon-apps)
(neomoon-apps-load)
(require 'claude-compose-emoji)
(require 'neomoon-test-helper)

(defmacro claude-compose-emoji-test--in (text &rest body)
  "Run BODY in a temp buffer holding TEXT, point at its end, with an empty recent list."
  (declare (indent 1))
  `(neomoon-test-with-temp-dir (dir "emoji")
     (let ((claude-compose-emoji-recent-file (expand-file-name "recent" dir))
           (claude-compose-emoji--recent 'unread)
           (claude-compose-emoji-enabled t))
       (with-temp-buffer (insert ,text) ,@body))))

(ert-deftest claude-compose-emoji-trigger-rules ()
  (dolist (case '(("19:30" . nil) ("note:" . nil) ("see https://x.org/:ab" . nil)
                  ("a:sal" . nil) (":s" . nil)
                  (":sal" . t) ("hi :sal" . t) ("(:sal" . t) ("x\n:sal" . t)))
    (claude-compose-emoji-test--in (car case)
      (should (eq (and (claude-compose-emoji--bounds) t) (cdr case))))))

(ert-deftest claude-compose-emoji-candidates ()
  (claude-compose-emoji-test--in "ok :sal"
    (let* ((capf (claude-compose-emoji-capf))
           (all (all-completions "sal" (nth 2 capf))))
      (should (= (nth 0 capf) 5))
      (should (member "saluting_face" all))
      (should (equal (funcall (plist-get (nthcdr 3 capf) :annotation-function) "saluting_face")
                     " 🫡")))))

(ert-deftest claude-compose-emoji-insert-replaces-query ()
  (claude-compose-emoji-test--in "ok :sal"
    (let ((capf (claude-compose-emoji-capf)))
      (delete-region (nth 0 capf) (nth 1 capf))
      (insert "saluting_face")
      (funcall (plist-get (nthcdr 3 capf) :exit-function) "saluting_face" 'finished)
      (should (equal (buffer-string) "ok 🫡")))))

(ert-deftest claude-compose-emoji-alias ()
  (claude-compose-emoji-test--in ":tada"
    (should (equal (gethash "tada" (claude-compose-emoji--names)) "🎉"))))

(ert-deftest claude-compose-emoji-recent-first ()
  (claude-compose-emoji-test--in ":sal"
    (should (equal (car (claude-compose-emoji--sort '("salute" "saluting_face" "salad")))
                   "salad"))
    (claude-compose-emoji--remember "saluting_face")
    (should (equal (car (claude-compose-emoji--sort '("salute" "saluting_face" "salad")))
                   "saluting_face"))
    ;; persisted
    (setq claude-compose-emoji--recent 'unread)
    (should (equal (claude-compose-emoji--recent) '("saluting_face")))))

(ert-deftest claude-compose-emoji-off-switch ()
  (claude-compose-emoji-test--in ":sal"
    (let ((claude-compose-emoji-enabled nil))
      (should-not (claude-compose-emoji-capf)))))

(ert-deftest claude-compose-emoji-table-is-full ()
  (should (> (hash-table-count (claude-compose-emoji--names)) 500)))

(ert-deftest claude-compose-emoji-typed-completes-at-point ()
  (claude-compose-emoji-test--in "hi :sm"
    (let (called)
      (cl-letf (((symbol-function 'completion-at-point) (lambda () (setq called t))))
        (claude-compose-emoji--typed)
        (should called))))
  (claude-compose-emoji-test--in "19:30"
    (let (called)
      (cl-letf (((symbol-function 'completion-at-point) (lambda () (setq called t))))
        (claude-compose-emoji--typed)
        (should-not called)))))

(provide 'claude-compose-emoji-test)
;;; claude-compose-emoji-test.el ends here
