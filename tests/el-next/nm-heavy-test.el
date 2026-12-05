;;; nm-heavy-test.el --- x on a heavy job's board row writes its stop request -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'nm-heavy)

(defmacro nm-heavy-test--with (&rest body)
  "Run BODY in the board of a fresh replica with one heavy job and one agent task.
`on' puts point on the row of a key; `asked' collects the confirm prompts."
  `(let* ((nm-root (make-temp-file "nm-heavy" t)) (nm-state--docs (make-hash-table :test #'equal))
          (nm-state--dirty nil) (nm-state--subs nil) (nm-view--live nil) (nm-board-roles '("manager"))
          (asked nil) (answer t))
     (nm-state-load "tasks" '(((id . "heavy-7") (kind . "heavy") (title . "cargo: build") (state . "running")
                               (where . "manager") (started . 10))
                              ((id . "heavy-8") (kind . "heavy") (title . "nix: old") (state . "done")
                               (where . "manager") (started . 5))
                              ((id . "a1") (kind . "agent") (title . "Audit") (state . "running")
                               (where . "manager") (started . 20))))
     (nm-state-load "ui/folds" '((done/manager . t)))
     (cl-letf (((symbol-function 'y-or-n-p) (lambda (prompt) (push prompt asked) answer)))
       (cl-flet ((on (key) (goto-char (nm-view-pos key)))
                 (stops () (let ((dir (nm-service-file "heavy/stop")))
                             (and (file-directory-p dir) (directory-files dir nil "\\`[^.]")))))
         (unwind-protect (with-current-buffer (nm-view-open 'board) ,@body)
           (kill-buffer "*nm:board*")
           (delete-directory nm-root t))))))

(ert-deftest nm-heavy-x-is-a-key-of-the-board ()
  (nm-heavy-test--with
   (should (eq (key-binding "x") #'nm-board-row-key))
   (should (memq 'nm-heavy-key nm-board-row-functions))
   (on "task/heavy-7")
   (nm-board-row-key "x")
   (should (equal (stops) '("heavy-7")))
   ;; a row no app takes says so, and so does a key none of them knows
   (on "task/a1")
   (should-error (nm-board-row-key "x") :type 'user-error)
   (on "task/heavy-7")
   (should-error (nm-board-row-key "y") :type 'user-error)))

(ert-deftest nm-heavy-stop-asks-then-writes-the-request ()
  (nm-heavy-test--with
   (on "task/heavy-7")
   (nm-heavy-stop)
   (should (equal asked '("Stop cargo: build (SIGTERM)? ")))
   (should (equal (stops) '("heavy-7")))))

(ert-deftest nm-heavy-a-refused-confirm-writes-nothing ()
  (nm-heavy-test--with
   (setq answer nil)
   (on "task/heavy-7")
   (nm-heavy-stop)
   (should asked)
   (should-not (stops))))

(ert-deftest nm-heavy-other-rows-and-ended-jobs-are-refused ()
  (nm-heavy-test--with
   (on "task/a1")
   (should-error (nm-heavy-stop) :type 'user-error)
   (on "task/heavy-8")
   (should-error (nm-heavy-stop) :type 'user-error)
   (on "main/manager")
   (should-error (nm-heavy-stop) :type 'user-error)
   (should-not asked)
   (should-not (stops))))

;;; nm-heavy-test.el ends here
