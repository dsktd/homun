;;; neomoon-work-activity-test.el --- ERT for the Activity log box on the Work page -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L container/emacs/widgetry -l tests/el/neomoon-work-activity-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'neomoon-work)
(require 'neomoon-activity)
(require 'neomoon-stage-store)

(defvar neomoon-work-activity-test--time "12:03:04")

(defun neomoon-work-activity-test--use (id name input)
  `((type . "assistant") (timestamp . ,(format "2026-11-29T%s.000Z" neomoon-work-activity-test--time))
    (message (content ((type . "tool_use") (id . ,id) (name . ,name) (input ,@input))))))

(defun neomoon-work-activity-test--append (file &rest records)
  (let ((coding-system-for-write 'utf-8-unix))
    (write-region (mapconcat (lambda (r) (concat (json-encode r) "\n")) records "") nil file t 'quiet)))

(defmacro neomoon-work-activity-test--page (file &rest body)
  "Run BODY with the Work page open, its activity box following the agent
\"builder\" whose transcript FILE holds one Read."
  (declare (indent 1))
  `(let* ((,file (make-temp-file "work-activity" nil ".jsonl"))
          (neomoon-work-activity-follow-selected t)
          (neomoon-work-groups-file "/nowhere/groups.eld")
          (neomoon-work-tracker-file "/nowhere/tracker.org")
          (neomoon-work-queue-file "/nowhere/queue.jsonl"))
     (unwind-protect
         (progn
           (neomoon-work-activity-test--append
            ,file (neomoon-work-activity-test--use "1" "Read" '((file_path . "/x/a.el") (offset . 5) (limit . 2))))
           (neomoon-activity-buffer-get (list :name "builder" :file ,file))
           (with-current-buffer (neomoon-work-page) ,@body))
       (dolist (b (list neomoon-work-buffer neomoon-activity-buffer neomoon-activity-preview-buffer))
         (when (get-buffer b) (kill-buffer b)))
       (delete-file ,file))))

(ert-deftest neomoon-work-activity-box-for-the-selected-agent ()
  "Work holds a log box named for the followed agent, one row per tool call."
  (neomoon-work-activity-test--page file
    (goto-char (point-min))
    (should (re-search-forward "Activity · builder" nil t))
    (should (get-text-property (match-beginning 0) 'neomoon-log-box))
    (should (re-search-forward "Read .*a\\.el:5-6" nil t))
    (should (get-text-property (match-beginning 0) 'neomoon-activity))))

(ert-deftest neomoon-work-activity-box-folds-older-rows ()
  "Only the last `neomoon-work-activity-rows' rows show, behind a fold."
  (neomoon-work-activity-test--page file
    (let ((neomoon-work-activity-rows 2))
      (apply #'neomoon-work-activity-test--append file
             (mapcar (lambda (i) (neomoon-work-activity-test--use (format "n%d" i) "Bash" `((command . ,(format "cmd%d" i)))))
                     (number-sequence 1 4)))
      (neomoon-activity--read (get-buffer neomoon-activity-buffer))
      (should (string-match-p "3[  ]more[  ]lines" (buffer-string)))
      (should (string-match-p "cmd4" (buffer-string)))
      (should-not (string-match-p "cmd2" (buffer-string))))))

(ert-deftest neomoon-work-activity-box-appends-without-a-full-redraw ()
  "A new tool call lands in the box and leaves the rest of the page alone."
  (neomoon-work-activity-test--page file
    (let ((draws 0))
      (cl-letf* ((orig (symbol-function 'neomoon-work-draw))
                 ((symbol-function 'neomoon-work-draw) (lambda (&rest a) (cl-incf draws) (apply orig a))))
        (neomoon-work-activity-test--append
         file (neomoon-work-activity-test--use "2" "Bash" '((command . "make check"))))
        (neomoon-activity--read (get-buffer neomoon-activity-buffer))
        (should (string-match-p "make check" (buffer-string)))
        (should (= draws 0))))))

(ert-deftest neomoon-work-activity-enter-opens-the-call ()
  "RET on a row visits that tool call's file."
  (neomoon-work-activity-test--page file
    (goto-char (point-min))
    (re-search-forward "Read .*a\\.el")
    (let (opened)
      (cl-letf (((symbol-function 'neomoon-activity--visit) (lambda (e) (setq opened e))))
        (neomoon-work-open))
      (should (equal (plist-get opened :file) "/x/a.el")))))

(defmacro neomoon-work-activity-test--merged (&rest body)
  "Run BODY with the Work page open on the merged feed: the main session (a Bash at
12:00:01) and an agent \"builder\" (a Read at 12:00:05, a Bash at 12:00:03)."
  (declare (indent 0))
  `(let* ((main (make-temp-file "work-main" nil ".jsonl"))
          (agent (make-temp-file "work-agent" nil ".jsonl"))
          (neomoon-work-activity-follow-selected nil)
          (neomoon-work-groups-file "/nowhere/groups.eld")
          (neomoon-work-tracker-file "/nowhere/tracker.org")
          (neomoon-work-queue-file "/nowhere/queue.jsonl"))
     (unwind-protect
         (cl-letf (((symbol-function 'neomoon-work-activity--targets)
                    (lambda () (list (list :name "main" :file main) (list :name "builder" :file agent)))))
           (let ((neomoon-work-activity-test--time "12:00:01"))
             (neomoon-work-activity-test--append main (neomoon-work-activity-test--use "m1" "Bash" '((command . "from-main")))))
           (let ((neomoon-work-activity-test--time "12:00:03"))
             (neomoon-work-activity-test--append agent (neomoon-work-activity-test--use "a1" "Bash" '((command . "agent-first")))))
           (let ((neomoon-work-activity-test--time "12:00:05"))
             (neomoon-work-activity-test--append agent (neomoon-work-activity-test--use "a2" "Read" '((file_path . "/x/a.el")))))
           (with-current-buffer (neomoon-work-page) ,@body))
       (when (get-buffer neomoon-work-buffer) (kill-buffer neomoon-work-buffer))
       (delete-file main) (delete-file agent))))

(ert-deftest neomoon-work-activity-box-merges-every-agent-newest-first ()
  "By default the box holds Tally and every running agent, newest first, each row tagged."
  (neomoon-work-activity-test--merged
    (let ((text (buffer-string)))
      (should (string-match-p "Activity · all" text))
      (should (string-match-p "builder .*Read .*a\\.el" text))
      (should (string-match-p "main .*from-main" text))
      (should (< (string-match "a\\.el" text) (string-match "agent-first" text)
                 (string-match "from-main" text))))))

(ert-deftest neomoon-work-activity-box-ignores-the-board-selection ()
  "Selecting another agent on the board leaves the merged box as it is."
  (neomoon-work-activity-test--merged
    (let ((before (buffer-string)))
      (neomoon-activity-buffer-get (list :name "other" :file "/nowhere/t.jsonl"))
      (neomoon-work-activity-update)
      (should (equal before (buffer-string))))))

(ert-deftest neomoon-work-activity-toggle-follows-the-selected-agent ()
  "The header toggle switches to the selected agent's feed and back."
  (neomoon-work-activity-test--merged
    (neomoon-activity-buffer-get (list :name "picked" :file (make-temp-file "picked")))
    (goto-char (point-min))
    (re-search-forward "follow selected")
    (should (get-text-property (match-beginning 0) 'neomoon-work-activity-toggle))
    (neomoon-work-activity-toggle)
    (should neomoon-work-activity-follow-selected)
    (should (string-match-p "Activity · picked" (buffer-string)))
    (neomoon-work-activity-toggle)
    (should (string-match-p "Activity · all" (buffer-string)))))

(ert-deftest neomoon-stage-default-is-work ()
  "The stage opens on Work, and the activity feed is no tab by default."
  (should (eq 'work neomoon-stage-default))
  (should-not (memq 'activity (default-value 'neomoon-stage-tools))))

(provide 'neomoon-work-activity-test)
;;; neomoon-work-activity-test.el ends here
