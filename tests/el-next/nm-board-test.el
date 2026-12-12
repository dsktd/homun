;;; nm-board-test.el --- the board's rows, focus and pin, on the fixtures -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-source)
(require 'nm-board)
(require 'nm-compose)
(require 'nm-region)
(require 'nm-test-util)

(defconst nm-board-test--dir
  (expand-file-name "fixtures/board/" (file-name-directory (or load-file-name buffer-file-name))))

(defmacro nm-board-test--with (&rest body)
  "Run BODY on a fresh replica with the board fixtures and the roles manager and mechanic."
  `(let ((nm-root (concat nm-board-test--dir "root")) (nm-state--docs (make-hash-table :test #'equal))
         (nm-state--dirty nil) (nm-state--subs nil) (nm-view--live nil) (nm-region--defaults nil)
         (nm-board-roles '("manager" "mechanic")))
     (dolist (kv (nm-test-json (concat nm-board-test--dir "state.json")))
       (nm-state-load (symbol-name (car kv)) (cdr kv)))
     (dolist (s '("tasks" "queue" "usage")) (nm-source-read s))
     (unwind-protect (progn ,@body)
       (mapc #'kill-buffer (seq-filter (lambda (b) (string-prefix-p "*nm:" (buffer-name b))) (buffer-list))))))

(defun nm-board-test--labels ()
  "The label and kind of every row."
  (mapcar (lambda (r) (cons (string-trim (plist-get r :label)) (plist-get r :kind))) (nm-board-rows)))

(ert-deftest nm-board-lists-the-tree-in-order ()
  (nm-board-test--with
   (should (equal (nm-board-test--labels)
                  '(("manager" . container) ("manager" . main)
                    ("neomoon-next step 5: sources + board" . agent) ("neomoon-next step 4: input" . agent)
                    ("Behaviour agent · no pick yet, 0/6 an hour, next 09:47" . cmd)
                    ("mechanic" . container) ("mechanic" . main)
                    ("other" . container) ("Audit the docs" . agent)
                    ("QUEUED (3)" . divider) ("#102 Fix the retry loop" . queued)
                    ("#101 Port the examples page" . queued) ("#104 Unordered entry" . queued))))))

(ert-deftest nm-board-reads-the-owners-task-map-like-the-list ()
  ;; a device follows the `tasks' document, {tasks: {id: record}}, not the files
  (nm-board-test--with
   (let ((labels (nm-board-test--labels)))
     (nm-state-load "tasks" `((tasks . ,(mapcar (lambda (tk) (cons (intern (alist-get 'id tk)) tk))
                                                (reverse (nm-get "tasks"))))))
     (should (equal (nm-board-test--labels) labels)))))

(ert-deftest nm-board-cells-are-the-old-boards-columns ()
  (nm-board-test--with
   (let ((main (nth 1 (nm-board-rows))) (agent (nth 2 (nm-board-rows))))
     (should (= 10 (length (nm-board-cells main))))
     (should (equal (nth 2 (nm-board-cells main)) "opus 5.5"))
     (should (equal (nth 4 (nm-board-cells main)) "36%"))
     (should (equal (nth 8 (nm-board-cells main)) "● main"))
     (should (equal (nth 1 (nm-board-cells agent)) "implementer"))
     (should (equal (nth 2 (nm-board-cells agent)) "sonnet 5.5"))
     (should (equal (nth 9 (nm-board-cells agent)) "text"))
     (should (equal (nth 9 (nm-board-cells (nth 3 (nm-board-rows)))) "edit")))))

(ert-deftest nm-board-has-no-done-row-and-hides-the-finished ()
  (nm-board-test--with
   (let ((labels (mapcar #'car (nm-board-test--labels))))
     (should-not (seq-find (lambda (l) (string-match-p "[0-9]+ done" l)) labels))
     (should-not (member "Audit stage 2" labels))
     (should-not (member "neomacs build 60b5bd8" labels)))
   (should-not (seq-find (lambda (r) (eq 'done (plist-get r :kind))) (nm-board-rows)))))

(ert-deftest nm-board-a-subagent-nests-under-the-agent-that-started-it ()
  (nm-board-test--with
   (let ((doc (nm-get "session/manager")))
     (nm-state-load "session/manager"
                    `(,@(assq-delete-all 'agents (copy-sequence doc))
                      (agents ,@(nm-get "session/manager" 'agents)
                              ((id . "toolu_d") (parent_block . "a1:0") (type . "explorer") (state . "running") (task_id . ""))))))
   (should (equal (mapcar (lambda (r) (plist-get r :depth)) (seq-filter (lambda (r) (eq (plist-get r :kind) 'agent)) (nm-board-rows)))
                  '(2 3 2 1)))))

(ert-deftest nm-board-focus-pin-and-follow ()
  (nm-board-test--with
   (save-window-excursion
     (nm-region-apply 'wide)
     (nm-board-start '("manager" "mechanic"))
     (nm-region-update)
     (let ((main (lambda () (buffer-name (window-buffer (nm-region-window 'main))))))
       (should (equal (funcall main) "*nm:transcript manager*"))
       (nm-board-focus "manager" "toolu_a")
       (should (equal (funcall main) "*nm:detail manager/toolu_a*"))
       (nm-board-pin)
       (should (nm-get "ui/focus" 'pinned))
       (nm-board-focus "mechanic")
       (should (equal (funcall main) "*nm:detail manager/toolu_a*"))
       (nm-board-pin)
       (nm-board-focus "mechanic")
       (should (equal (funcall main) "*nm:transcript mechanic*"))))))

(ert-deftest nm-board-the-foot-talks-to-the-role-in-focus ()
  ;; The phone could never leave the manager: a pick changed the transcript, not the recipient.
  (nm-board-test--with
   (save-window-excursion
     (nm-region-apply 'wide)
     (nm-board-start '("manager" "mechanic"))
     (nm-region-update)
     (let ((foot (lambda () (buffer-name (window-buffer (nm-region-window 'foot))))))
       (should (equal (funcall foot) "*nm:compose manager*"))
       (nm-board-focus "mechanic" "toolu_a")
       (should (equal (funcall foot) "*nm:compose mechanic*"))))))

(ert-deftest nm-board-tab-opens-and-closes-a-peek-under-an-agent-row ()
  (nm-board-test--with
   (with-current-buffer (nm-view-open 'board)
     (goto-char (point-min))
     (while (not (equal (nm-view-key-at) "manager/toolu_b")) (forward-line 1))
     (should-not (string-match-p "no output yet\\|⚙" (buffer-string)))
     (nm-board-peek)
     (nm-view-render)
     (should (string-match-p "no output yet\\|⚙\\|^  " (buffer-string)))
     (should (alist-get 'manager/toolu_b (nm-get "ui/peeks")))
     (goto-char (point-min))
     (while (not (equal (nm-view-key-at) "manager/toolu_b")) (forward-line 1))
     (nm-board-peek)
     (should-not (nm-get "ui/peeks" 'manager/toolu_b))
     (goto-char (point-min))
     (should-error (nm-board-peek) :type 'user-error))))

(ert-deftest nm-board-select-on-a-row-focuses-it ()
  (nm-board-test--with
   (with-current-buffer (nm-view-open 'board)
     (goto-char (point-min))
     (while (not (equal (nm-view-key-at) "manager/toolu_b")) (forward-line 1))
     (nm-board-select)
     (should (equal (nm-get "ui/focus" 'id) "toolu_b"))
     (nm-view-render)
     (goto-char (point-min))
     (while (not (equal (nm-view-key-at) "manager/toolu_b")) (forward-line 1))
     (should (equal (buffer-substring (line-beginning-position) (1+ (line-beginning-position))) "▶")))))

(ert-deftest nm-board-narrow-rows-are-two-lines-and-a-tap-brings-the-detail-forward ()
  (nm-board-test--with
   (save-window-excursion
     (nm-state-load "tasks" (append (nm-get "tasks")
                                    '(((id . "tr1") (kind . "cmd") (title . "t") (state . "running")
                                       (where . "manager") (train . "Now")))))
     (nm-board-start '("manager"))
     (nm-region-apply 'wide)
     (let ((text (with-current-buffer (nm-view-open 'board)
                   (nm-view-render) (substring-no-properties (buffer-string)))))
       (should (string-match-p "^ TRAINS\n Now  1 running, 0 of 1 done" text))
       (should-not (string-match-p "\n   ●" text)))
     (nm-region-apply 'narrow)
     (nm-region-show 'work)
     (with-current-buffer (window-buffer (nm-region-window 'work))
       (should (string-match-p "\n   ● implementer" (substring-no-properties (buffer-string))))
       (goto-char (point-min))
       (while (not (equal (nm-view-key-at) "manager/toolu_b")) (forward-line 1))
       ;; moving does not leave the list; RET or a tap opens the detail's tab
       (nm-board-select)
       (should (nm-region-window 'work))
       (nm-board-select nil t))
     (should (equal (buffer-name (window-buffer (nm-region-window 'main))) "*nm:detail manager/toolu_b*")))))

(ert-deftest nm-board-a-row-never-shows-a-raw-tool-use-id ()
  (nm-board-test--with
   (should (equal (plist-get (nm-board--agent-row "manager" '((id . "toolu_zz") (type . "reviewer")) 1) :label)
                  "reviewer"))
   (should (equal (plist-get (nm-board--agent-row "manager" '((id . "toolu_zz")) 1) :label) "agent"))
   (should (equal (plist-get (nm-board--task-row "manager" '((id . "toolu_t") (kind . "agent")) 1) :label)
                  "agent"))))

(ert-deftest nm-board-finished-agents-get-no-row ()
  (let ((blocks '(((id . "p1") (type . "tool_use") (use_id . "toolu_x"))
                  ((id . "r1") (type . "tool_result") (tool_use . "toolu_x"))
                  ((id . "p2") (type . "tool_use") (use_id . "toolu_y")))))
    (should-not (nm-board--agent-live-p '((state . "running") (parent_block . "p1")) blocks))
    (should-not (nm-board--agent-live-p '((state . "lost") (parent_block . "p2")) blocks))
    (should (nm-board--agent-live-p '((state . "running") (parent_block . "p2")) blocks))))

(ert-deftest nm-board-train-items-agree-with-neom-trains-show-tasks ()
  ;; the fixture of tests/neom-trains-test.sh: the same entries, tasks, plan and gates
  (let ((nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil) (nm-state--subs nil)
        (file (make-temp-file "nm-tracker" nil ".org")))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert "* r\n"
                    (mapconcat (lambda (e) (format "%s\n   :PROPERTIES:\n   :ID:       %d\n   :MILESTONE: R9\n   :END:\n"
                                                   (string-trim (format "** %s [#B] %s %s" (nth 1 e) (nth 2 e) (nth 3 e)))
                                                   (nth 0 e)))
                               '((901 "DOING" "Lost one" ":agent:") (902 "DONE" "Landed one" "")
                                 (903 "DOING" "Running one" "") (904 "TODO" "Failed one" "")
                                 (905 "TODO" "Queued one" "") (906 "DONE" "Landed beats running" "")
                                 (907 "DROP" "Dropped" ""))
                               "")))
          (nm-state-load "tracker" (nm-source--tracker file))
          (nm-state-load "trains" '((trains . (((id . "R9") (name . "Drill") (state . "open") (eta . ""))))
                                    (plan . ((\905 . ((must . t) (order . 1)))))
                                    (gates . (((train . "R9") (t . "g2") (state . "queued"))))))
          (nm-state-load "tasks" '(((id . "a") (kind . "agent") (state . "lost") (item . 901) (started . 1))
                                   ((id . "b") (kind . "agent") (state . "running") (item . 903) (started . 1))
                                   ((id . "c") (kind . "agent") (state . "failed") (item . 904) (started . 5))
                                   ((id . "c2") (kind . "agent") (state . "done") (item . 904) (started . 2))
                                   ((id . "e") (kind . "agent") (state . "running") (item . 906) (started . 2))
                                   ((id . "d") (kind . "cmd") (title . "loose") (state . "queued") (train . "R9") (started . 2))))
          (should (equal (mapcar (lambda (i) (format "[%s] %s" (alist-get 'state i) (alist-get 't i)))
                                 (nm-board--train-items (car (nm-get "trains" 'trains))))
                         '("[queued] #905 Queued one" "[lost] #901 Lost one" "[landed] #902 Landed one"
                           "[working] #903 Running one" "[failed] #904 Failed one"
                           "[landed] #906 Landed beats running" "[queued] g2" "[queued] loose"))))
      (delete-file file))))

(ert-deftest nm-board-task-row-shows-progress-before-the-last-line ()
  (nm-board-test--with
   (nm-state-load "tasks" (append (nm-get "tasks")
                                  '(((id . "cmd-cargo-1") (kind . "cmd") (title . "cargo build") (state . "running")
                                     (where . "manager") (started . 1000) (note . "Compiling syn v2.0.0")
                                     (progress . ((done . 12) (total . 345) (current . "syn"))))
                                    ((id . "cmd-pv-1") (kind . "cmd") (title . "pv image") (state . "running")
                                     (where . "manager") (started . 1001) (progress . ((done . 45) (total . 100)))))))
   (let ((latest (lambda (label) (nth 9 (nm-board-cells (seq-find (lambda (r) (equal (plist-get r :label) label))
                                                                  (nm-board-rows)))))))
     (should (equal (funcall latest "cargo build") "12/345 syn · Compiling syn v2.0.0"))
     (should (equal (funcall latest "pv image") "45/100"))
     (should (equal (funcall latest "Behaviour agent · no pick yet, 0/6 an hour, next 09:47") "")))))

(ert-deftest nm-board-an-ended-task-lingers-ten-minutes-with-its-exit ()
  (nm-board-test--with
   (let ((now (float-time)))
     (nm-state-load "tasks" (append (nm-get "tasks")
                                    `(((id . "cmd-a") (kind . "cmd") (title . "just failed") (state . "failed")
                                       (where . "manager") (started . ,(- now 100)) (ended . ,(- now 60))
                                       (note . "error: boom") (result . ((exit . 2))))
                                      ((id . "cmd-b") (kind . "cmd") (title . "just done") (state . "done")
                                       (where . "manager") (started . ,(- now 100)) (ended . ,(- now 599)))
                                      ((id . "cmd-c") (kind . "cmd") (title . "long done") (state . "done")
                                       (where . "manager") (started . ,(- now 900)) (ended . ,(- now 601)))))))
   (let* ((rows (nm-board-rows)) (labels (mapcar (lambda (r) (plist-get r :label)) rows))
          (failed (nm-board-cells (seq-find (lambda (r) (equal (plist-get r :label) "just failed")) rows))))
     (should (member "just done" labels))
     (should-not (member "long done" labels))
     (should (equal (nth 8 failed) "✗ cmd"))
     (should (equal (nth 9 failed) "exit 2 · error: boom")))))

(ert-deftest nm-board-toggle-column-hides-and-shows-a-column ()
  (nm-board-test--with
   (let ((nm-board-hidden-columns nil) (row (car (nm-board-rows))))
     (cl-letf (((symbol-function 'nm-settings-set)
                (lambda (_var value) (setq nm-board-hidden-columns value)))
               ((symbol-function 'nm-view-render) #'ignore))
       (should (string-match-p (regexp-quote (nth 8 (nm-board-cells row)))
                               (nm-board--draw row nil)))
       (nm-board-toggle-column 'status)
       (should (equal nm-board-hidden-columns '(status)))
       (should-not (string-match-p (regexp-quote (nth 8 (nm-board-cells row)))
                                   (nm-board--draw row nil)))
       (nm-board-toggle-column 'status)
       (should-not nm-board-hidden-columns)
       (should-error (nm-board-toggle-column 'bogus) :type 'user-error)))))

(provide 'nm-board-test)
;;; nm-board-test.el ends here
