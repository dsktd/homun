;;; nm-detail-test.el --- the detail of an agent, a task and a queued entry -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-source)
(require 'nm-detail)
(require 'nm-test-util)

(defconst nm-detail-test--dir
  (expand-file-name "fixtures/board/" (file-name-directory (or load-file-name buffer-file-name))))

(defmacro nm-detail-test--with (&rest body)
  "Run BODY on a fresh replica holding the board fixtures: sessions and the three sources."
  `(let ((nm-root (concat nm-detail-test--dir "root")) (nm-state--docs (make-hash-table :test #'equal))
         (nm-state--dirty nil) (nm-state--subs nil) (nm-view--live nil))
     (dolist (kv (nm-test-json (concat nm-detail-test--dir "state.json")))
       (nm-state-load (symbol-name (car kv)) (cdr kv)))
     (dolist (s '("tasks" "queue" "usage")) (nm-source-read s))
     (unwind-protect (progn ,@body)
       (mapc #'kill-buffer (seq-filter (lambda (b) (string-prefix-p "*nm:detail" (buffer-name b)))
                                       (buffer-list))))))

(defun nm-detail-test--text (arg)
  "The plain text of the detail view of ARG."
  (with-current-buffer (nm-detail-open arg) (nm-test-visible (buffer-string))))

(ert-deftest nm-detail-agent-shows-goal-state-and-current-tool ()
  (nm-detail-test--with
   (let ((text (nm-detail-test--text "manager/toolu_a")))
     (should (string-match-p "^neomoon-next step 5: sources \\+ board" text))
     (should (string-match-p "Type +implementer" text))
     (should (string-match-p "State +running" text))
     (should (string-match-p "Model +sonnet-5.5" text))
     (should (string-match-p "Goal +Build step 5 of the plan" text))
     (should (string-match-p "Now +" text))
     (should (string-match-p "Last output +Reading the plan" text))
     (should (string-match-p "Tokens +–" text)))))

(ert-deftest nm-detail-finished-agent-shows-its-result-and-last-tool ()
  (nm-detail-test--with
   (let ((text (nm-detail-test--text "manager/toolu_c")))
     (should (string-match-p "State +done" text))
     (should (string-match-p "Back" text))
     (should-not (string-match-p "Stop" text))
     (should (string-match-p "Result +Report: two findings" text))
     (should (string-match-p "Model +claude-opus-5-5" text)))))

(ert-deftest nm-detail-task-and-queue-entry ()
  (nm-detail-test--with
   (let ((text (nm-detail-test--text "manager/cmd-behaviour-1")))
     (should (string-match-p "Kind +cmd" text))
     (should (string-match-p "State +running" text)))
   (let ((text (nm-detail-test--text "queue/102")))
     (should (string-match-p "^#102 Fix the retry loop" text))
     (should (string-match-p "Go now +yes" text)))
   (should (string-match-p "nope is gone" (nm-detail-test--text "manager/nope")))))

(ert-deftest nm-detail-stop-and-message-go-through-the-send-function ()
  (nm-detail-test--with
   (with-current-buffer (nm-detail-open "manager/toolu_a")
     (let (sent)
       (let ((nm-detail-send-function nil))
         (should-error (nm-detail--act 'stop) :type 'user-error))
       (let ((nm-detail-send-function (lambda (&rest args) (push args sent))))
         ;; the Stop button of a running agent arms on the first press
         (goto-char (point-min))
         (search-forward " Stop ")
         (backward-char 2)
         (nm-widget-press)
         (should-not sent)
         (nm-widget-press)
         (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "hello")))
           (nm-detail--act 'message)))
       (should (equal (nreverse sent) '((stop "manager" "toolu_a" nil) (message "manager" "toolu_a" "hello"))))))))

(ert-deftest nm-detail-back-focuses-the-whole-session ()
  (nm-detail-test--with
   (with-current-buffer (nm-detail-open "manager/toolu_a") (nm-detail-back))
   (should (equal (nm-get "ui/focus" 'role) "manager"))
   (should-not (nm-get "ui/focus" 'id))))

(ert-deftest nm-detail-tracked-command-shows-progress-last-line-time-and-exit ()
  (nm-detail-test--with
   (nm-state-load "tasks" (append (nm-get "tasks")
                                  '(((id . "cmd-cargo-1") (kind . "cmd") (title . "cargo build") (state . "failed")
                                     (where . "manager") (started . 1000) (ended . 1125) (note . "error: could not compile")
                                     (progress . ((done . 12) (total . 345) (current . "syn")))
                                     (result . ((exit . 101) (last . "error: could not compile")))))))
   (let ((text (nm-detail-test--text "manager/cmd-cargo-1")))
     (should (string-match-p "Progress +12/345 syn" text))
     (should (string-match-p "Note +error: could not compile" text))
     (should (string-match-p "Took +2m" text))
     (should (string-match-p "Exit +101" text)))
   ;; a running task has no time taken and no exit yet
   (let ((text (nm-detail-test--text "manager/cmd-behaviour-1")))
     (should-not (string-match-p "Took\\|Exit\\|Progress" text)))))

(provide 'nm-detail-test)
;;; nm-detail-test.el ends here
