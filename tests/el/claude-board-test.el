;;; claude-board-test.el --- ERT for the meters of claude-board.el -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/claude-board-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'claude-board)
(require 'claude-approve)
(require 'claude-bus)

;; Special here too, so a test's let binds what the board reads
(defvar neomoon-freeze-watch-largest-gap)

(defun claude-board-test--usage (&rest pairs)
  (let ((h (make-hash-table :test #'equal)))
    (while pairs (puthash (pop pairs) (pop pairs) h))
    h))

(ert-deftest claude-board-context-tokens-sums-input-and-cache ()
  (should (= 1110 (claude-board-context-tokens
                   (claude-board-test--usage "input_tokens" 10 "cache_read_input_tokens" 1000
                                             "cache_creation_input_tokens" 100
                                             "output_tokens" 999))))
  (should (= 5 (claude-board-context-tokens (claude-board-test--usage "input_tokens" 5))))
  (should-not (claude-board-context-tokens (claude-board-test--usage "output_tokens" 5))))

(ert-deftest claude-board-main-info-reads-only-what-was-appended ()
  (let* ((file (make-temp-file "board-main" nil ".jsonl"
                               "{\"timestamp\":\"2026-12-11T10:00:00Z\",\"model\":\"m1\"}\n"))
         (claude-board--main-infos (make-hash-table :test #'equal))
         (reads 0))
    (unwind-protect
        (progn
          (should (equal (cadr (claude-board--main-info file)) "m1"))
          (should (numberp (car (claude-board--main-info file))))
          (advice-add 'insert-file-contents :before (lambda (&rest _) (cl-incf reads)) '((name . count)))
          (claude-board--main-info file)
          (should (= reads 0))
          (with-temp-buffer (insert "{\"type\":\"user\"}\n") (append-to-file nil nil file))
          (should (equal (cadr (claude-board--main-info file)) "m1"))
          (should (= reads 1))
          (with-temp-buffer (insert "{\"model\":\"m2\"}\n") (append-to-file nil nil file))
          (should (equal (cadr (claude-board--main-info file)) "m2")))
      (advice-remove 'insert-file-contents 'count)
      (delete-file file))))

(ert-deftest claude-board-select-functions-run-once-per-change ()
  "Moving the selection to another row runs `claude-board-select-functions' with
its task; staying on the row does not."
  (let ((task (list :transcript "/x/a.jsonl")) (seen nil))
    (with-temp-buffer
      (cl-letf (((symbol-function 'claude-board--task-at-point) (lambda () task))
                (claude-board-select-functions (list (lambda (tk) (push tk seen)))))
        (setq claude-board--selected nil)
        (claude-board--remember)
        (claude-board--remember)
        (should (equal seen (list task)))
        (setq task (list :transcript "/x/b.jsonl"))
        (claude-board--remember)
        (should (= (length seen) 2))))))

(ert-deftest claude-board-window-rule ()
  (should (= 200000 (claude-board-window "claude-opus-5-5" 1000)))
  (should (= 1000000 (claude-board-window "claude-opus-5-5[1m]" 1000)))
  (should (= 1000000 (claude-board-window nil 200001)))
  (should (= 200000 (claude-board-window nil 200000))))

(ert-deftest widgetry-meter-level-face-thresholds ()
  (should (eq 'widgetry-meter-fill-ok (widgetry-meter-level-face 0.59)))
  (should (eq 'widgetry-meter-fill-warn (widgetry-meter-level-face 0.6)))
  (should (eq 'widgetry-meter-fill-warn (widgetry-meter-level-face 0.84)))
  (should (eq 'widgetry-meter-fill-high (widgetry-meter-level-face 0.85))))

(ert-deftest claude-board-context-from-transcript-tail ()
  (let ((file (make-temp-file "board" nil ".jsonl"))
        (claude-agent-db "/nonexistent/usage.sqlite")
        (claude-board--window-cache (make-hash-table :test #'equal)))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert "{\"type\":\"assistant\",\"message\":{\"model\":\"m\",\"usage\":{\"input_tokens\":1,\"cache_read_input_tokens\":299999}}}\n"
                    "{\"type\":\"user\"}\n"))
          (should (equal '(300000 1000000) (claude-board--context file))))
      (delete-file file))))

(ert-deftest claude-board-window-from-samples ()
  (skip-unless (and (fboundp 'sqlite-available-p) (sqlite-available-p)))
  (let* ((claude-agent-db (make-temp-file "board" nil ".sqlite"))
         (claude-board--window-cache (make-hash-table :test #'equal))
         (db (sqlite-open claude-agent-db)))
    (unwind-protect
        (progn
          (sqlite-execute db "create table samples (ts, session_id, model, context_window_size)")
          (sqlite-execute db "insert into samples values (1, 's1', 'm-a', 200000), (2, 's1', 'm-a', 1000000), (3, 's2', 'm-b', 500000)")
          (sqlite-close db)
          ;; The session's newest sample, whatever the model id suggests
          (should (= 1000000 (claude-board--window-size "s1" "m-a" 10)))
          ;; No session row (a subagent): the model's
          (should (= 500000 (claude-board--window-size nil "m-b" 10)))
          ;; Neither: the guess
          (should (= 200000 (claude-board--window-size "s9" "m-z" 10)))
          (should (= 1000000 (claude-board--window-size nil "m-z[1m]" 10))))
      (delete-file claude-agent-db))))

(ert-deftest claude-board-window-without-a-database ()
  (let ((claude-agent-db "/nonexistent/usage.sqlite")
        (claude-board--window-cache (make-hash-table :test #'equal)))
    (should (= 200000 (claude-board--window-size "s1" "m" 10)))))

(ert-deftest claude-board-fmt-window ()
  (should (equal "1M" (claude-board--fmt-window 1000000)))
  (should (equal "200k" (claude-board--fmt-window 200000)))
  (should (equal "1500k" (claude-board--fmt-window 1500000))))

(ert-deftest claude-board-state-of-a-task ()
  (let ((now (float-time)))
    ;; Live work runs, whatever was said before
    (should (eq 'running (claude-board--state (list :kind 'subagent :running t :active now))))
    (should (eq 'running (claude-board--state (list :kind 'job :running t) 'done)))
    ;; A notification decides how it ended
    (should (eq 'failed (claude-board--state (list :kind 'subagent :running nil :active now) 'failed)))
    (should (eq 'stopped (claude-board--state (list :kind 'subagent :running nil :active now) 'stopped)))
    ;; Without one: finished is done, gone quiet is stopped
    (should (eq 'done (claude-board--state (list :kind 'subagent :running nil :active now))))
    (should (eq 'stopped (claude-board--state
                          (list :kind 'subagent :running t
                                :active (- now claude-board-quiet-after 10)))))))

(ert-deftest claude-board-task-cell-is-the-description ()
  "The state dot is the Status column's: the Task cell starts with the description."
  (cl-letf (((symbol-function 'claude-board--background-status) #'ignore))
    (should (equal "build" (claude-board--task-cell (list :kind 'job :running t :desc "build"))))
    ;; A child row is indented, no branch glyph: two spaces without a parent emoji
    (should (equal (substring-no-properties
                    (claude-board--task-cell (list :kind 'subagent :running nil :desc "dig" :depth 1 :emoji "")))
                   "  dig ›"))
    ;; Under a session with an emoji, a blank as wide as it takes its place
    (let ((cell (claude-board--task-cell
                 (list :kind 'subagent :running nil :desc "dig" :depth 1 :emoji "🧮"))))
      (should (equal (substring-no-properties cell) " dig ›"))
      (should (eq 'space (car (get-text-property 0 'display cell))))
      (should-not (memq 'shadow (ensure-list (get-text-property 1 'face cell)))))
    ;; A deeper row goes two spaces further in and is dimmed
    (let ((cell (claude-board--task-cell
                 (list :kind 'subagent :running nil :desc "kid" :depth 2 :emoji "🧮"))))
      (should (equal (substring-no-properties cell) "   kid ›"))
      (should (memq 'shadow (ensure-list (get-text-property 3 'face cell)))))
    ;; A shell child gets its indent like an agent child, "$ " after it
    (let ((cell (claude-board--task-cell
                 (list :kind 'shell :running t :desc "sleep 9" :depth 1 :emoji "🧮"))))
      (should (equal (substring-no-properties cell) " $ sleep 9")))
    (should (equal "🧮" (claude-board--emoji-of (list :desc "🧮 manager"))))
    (should (equal "" (claude-board--emoji-of (list :desc "manager"))))))


(ert-deftest claude-board-tree-gives-children-a-depth ()
  (let ((rows (claude-board--tree
               (list (list :kind 'main :desc "🧮 T" :session "s")
                     (list :kind 'job :desc "a" :session "s" :running t)
                     (list :kind 'job :desc "b" :session "s" :running t)))))
    (should (equal '(nil nil 1 1) (mapcar (lambda (row) (plist-get row :depth)) rows)))
    (should (equal "a" (plist-get (nth 2 rows) :desc)))))

(ert-deftest claude-board-parents-are-divider-lines ()
  "A container and a session are full-width lines from column 0, not table rows;
their children are the table's rows under them, and RET works on a divider."
  (let ((tasks (list (list :kind 'container :desc "Alpha" :running t)
                     (list :kind 'main :desc "* Alpha" :running t :transcript "/p/s.jsonl")
                     (list :kind 'job :running t :desc "build" :depth 1 :emoji "*")
                     (list :kind 'container :desc "box-b" :running t)
                     (list :kind 'main :desc "Beta" :running t :transcript "/m/b.jsonl")
                     (list :kind 'main :desc "Gamma" :running t :transcript "/m/g.jsonl")
                     (list :kind 'job :running t :desc "test" :depth 1 :emoji ""))))
    (cl-letf (((symbol-function 'claude-board--background-status) #'ignore))
      (claude-board-test--with-board
       (let ((inhibit-read-only t))
         (claude-board--table tasks (claude-board-layout (claude-board--chars)))
         (let ((lines (split-string (buffer-substring-no-properties (point-min) (point-max)) "\n" t)))
           (should (= 7 (length lines)))
           (should (string-prefix-p "* Alpha" (nth 1 lines)))
           (should (string-match-p " build" (nth 2 lines)))
           (should (string-prefix-p "box-b" (nth 3 lines)))
           (should (string-prefix-p "Beta" (nth 4 lines)))
           (should (string-prefix-p "Gamma" (nth 5 lines)))
           (should (string-match-p " test" (nth 6 lines))))
         (goto-char (point-min))
         (forward-line 1)
         (should (eq (nth 1 tasks) (claude-board--task-at-point)))
         (should (memq 'claude-board-container (ensure-list (get-text-property (point) 'face))))
         (should (eq #'claude-board-focus (lookup-key (get-text-property (point) 'keymap) (kbd "RET"))))
         (forward-line 1)
         (should (eq (nth 2 tasks) (claude-board--task-at-point))))))))

(ert-deftest claude-board-tree-drops-agents-of-older-sessions ()
  (let ((tree (claude-board--tree
               (list (list :kind 'main :desc "T" :transcript "/p/new.jsonl")
                     (list :kind 'job :desc "live" :running t :transcript "/p/new/subagents/agent-a.jsonl")
                     (list :kind 'subagent :desc "old" :transcript "/p/old/subagents/agent-b.jsonl")))))
    (should (equal 3 (length tree)))
    (should-not (seq-find (lambda (task) (string-search "old" (plist-get task :desc))) tree))))

(ert-deftest claude-board-point-follows-the-task ()
  (let ((a (list :kind 'subagent :desc "a" :transcript "/x/a"))
        (b (list :kind 'subagent :desc "b" :transcript "/x/b")))
    (with-temp-buffer
      (claude-board-mode)
      (let ((inhibit-read-only t))
        (make-vtable :columns '("T") :objects (list a b) :getter (lambda (o _c _t) (plist-get o :desc))))
      (setq claude-board--selected "/x/b")
      (claude-board--goto-selected (list a b))
      (should (eq b (vtable-current-object)))
      (let ((inhibit-read-only t)) (erase-buffer)
        (make-vtable :columns '("T") :objects (list b a) :getter (lambda (o _c _t) (plist-get o :desc))))
      (claude-board--goto-selected (list b a))
      (should (eq b (vtable-current-object)))
      (setq claude-board--selected "/gone")
      (claude-board--goto-selected (list b a))
      (should (eq b (vtable-current-object))))))

(ert-deftest claude-board-layout-by-width ()
  (let ((names (lambda (chars) (mapcar #'car (claude-board-layout chars))))
        (total (lambda (chars) (let ((l (claude-board-layout chars)))
                                 (+ (apply #'+ (mapcar #'caddr l))
                                    (* claude-board-column-gap (1- (length l))))))))
    ;; 140 holds all nine with Tokens at its fixed width (14 characters);
    ;; Task takes every character the others leave
    (should (equal 14 (nth 2 (assoc "Tokens" (claude-board-layout 140)))))
    (should (equal 23 (nth 2 (assoc "Task" (claude-board-layout 140)))))
    (should (equal 43 (nth 2 (assoc "Task" (claude-board-layout 160)))))
    ;; Too narrow for that: Where goes, then the first three go to their short forms
    (should (equal claude-board-tokens-narrow (nth 2 (assoc "Tokens" (claude-board-layout 120)))))
    (should (equal 32 (nth 2 (assoc "Task" (claude-board-layout 120)))))
    ;; Type, Age, Model, Context, then Tokens, Activity and Status are dropped;
    ;; Task is never dropped and never narrower
    (should (equal '("Status" "Activity" "Tokens" "Task" "Model" "Context") (funcall names 80)))
    ;; Under 70 the board is Status (long form) and Task, see `claude-board-narrow-chars'
    (should (equal '("Status" "Task") (funcall names 60)))
    (should (equal '("Status" "Task") (funcall names 50)))
    (should (equal '("Status" "Task") (funcall names 35)))
    (dolist (n '(120 80 50 35))
      (should (>= (nth 2 (assoc "Task" (claude-board-layout n))) 22)))
    (dolist (n '(120 80 50 35)) (should (<= (funcall total n) n)))))

(ert-deftest claude-board-where-cell ()
  (should (equal "activity-tabs/homun" (claude-board--where-cell (list :where "activity-tabs/homun"))))
  (let ((long "a-very-long-workspace-name/homun"))
    (should (string-suffix-p "…" (claude-board--fit long claude-board-where-width)))
    (should (= claude-board-where-width (string-width (claude-board--fit long claude-board-where-width)))))
  (let ((none (claude-board--where-cell (list :kind 'job))))
    (should (eq 'shadow (get-text-property 0 'face none)))
    (should (equal "–" (substring-no-properties none)))))

(ert-deftest claude-board-where-column-width-and-drop ()
  (let ((names (lambda (chars) (mapcar #'car (claude-board-layout chars)))))
    (should (equal claude-board-where-width (nth 2 (assoc "Where" (claude-board-layout 160)))))
    (should (member "Where" (funcall names 160)))
    ;; Dropped before every other droppable column, and Task stays
    (should-not (member "Where" (funcall names 112)))
    (should (member "Type" (funcall names 112)))
    (should (member "Task" (funcall names 35)))
    (should (eq 'where (car (last claude-board-optional-columns))))))

(ert-deftest claude-board-tasks-carry-where ()
  "The board's rows come with :where, found once per refresh, not in the cell."
  (cl-letf (((symbol-function 'claude-board--collect)
             (lambda () (list (list :transcript "/x/a.jsonl") (list :kind 'job))))
            ((symbol-function 'claude-agent-info-where) (lambda (f &rest _) (and f "ws/homun")))
            ;; An earlier test may leave the event-driven read set: read now
            (claude-board--data-live nil))
    (should (equal '("ws/homun" nil)
                   (mapcar (lambda (tk) (plist-get tk :where)) (claude-board--tasks))))))

(ert-deftest claude-board-collect-leaves-cached-subagent-rows-alone ()
  "Collecting changes no shared cached row; a headless shell is a row to fold."
  (let* ((row (list :kind 'subagent :id "a1" :desc "Dig" :running t))
         (before (copy-sequence row))
         (claude-board--finished nil))
    (cl-letf (((symbol-function 'claude-tasks--subagents) (lambda () (list row)))
              ((symbol-function 'claude-tasks--headless)
               (lambda () (list (list :kind 'shell :parent "a1" :command "sleep 9"))))
              ((symbol-function 'claude-tasks--jobs) #'ignore)
              ((symbol-function 'claude-tasks--watches) #'ignore)
              ((symbol-function 'claude-tasks--workers) #'ignore)
              ((symbol-function 'claude-board--shells) #'ignore)
              ((symbol-function 'claude-workflow-runs) #'ignore)
              ((symbol-function 'claude-board--cmds) #'ignore)
              ((symbol-function 'claude-board--shown-p) #'always))
      (let ((rows (claude-board--collect)))
        (should (equal "sleep 9" (plist-get (seq-find (lambda (r) (eq (plist-get r :kind) 'shell)) rows) :command)))
        (should (equal before row))))))

(ert-deftest claude-board-agent-waiting-on-its-own-shells-is-shown ()
  "A subagent whose turn ended while a shell of its own still runs (Claude Code:
\"waiting on its own background work\") is live, however long it is quiet; one
without such a shell is not, and the cached row is not changed."
  (let* ((waiting (list :kind 'subagent :id "a1" :desc "Hide-seek" :running nil :active 0))
         (done (list :kind 'subagent :id "a2" :desc "Done" :running nil :active 0))
         (before (copy-sequence waiting))
         (claude-board--finished nil))
    (cl-letf (((symbol-function 'claude-tasks--subagents) (lambda () (list waiting done)))
              ((symbol-function 'claude-tasks--headless)
               (lambda () (list (list :kind 'shell :id "b1" :parent "a1" :running t :command "cargo build"))))
              ((symbol-function 'claude-tasks--jobs) #'ignore)
              ((symbol-function 'claude-tasks--watches) #'ignore)
              ((symbol-function 'claude-tasks--workers) #'ignore)
              ((symbol-function 'claude-board--shells) #'ignore)
              ((symbol-function 'neomoon-apps-collect) #'ignore)
              ((symbol-function 'claude-tasks--agent-children) #'ignore))
      (let* ((rows (claude-board--collect))
             (ids (mapcar (lambda (r) (plist-get r :id)) rows)))
        (should (member "a1" ids))
        (should-not (member "a2" ids))
        (should (plist-get (seq-find (lambda (r) (equal (plist-get r :id) "a1")) rows) :waiting))
        (should (equal before waiting))))))

(ert-deftest claude-board-manager-shell-is-one-row ()
  "A shell of the Manager's session, in its transcript and in tasks.json, is one
row (the transcript's, with the whole description); another headless shell stays."
  (cl-letf (((symbol-function 'claude-tasks--subagents) #'ignore)
            ((symbol-function 'claude-tasks--headless)
             (lambda () (list (list :kind 'shell :id "b2" :running t :desc "Re-arm the")
                              (list :kind 'shell :id "b3" :running t :desc "make"))))
            ((symbol-function 'claude-board--shells)
             (lambda () (list (list :kind 'shell :id "b2" :running t :desc "Re-arm the doc save watch"))))
            ((symbol-function 'claude-tasks--jobs) #'ignore)
            ((symbol-function 'claude-tasks--watches) #'ignore)
            ((symbol-function 'claude-tasks--workers) #'ignore)
            ((symbol-function 'neomoon-apps-collect) #'ignore)
            ((symbol-function 'claude-tasks--agent-children) #'ignore))
    (should (equal (sort (mapcar (lambda (r) (plist-get r :desc)) (claude-board--collect)) #'string<)
                   '("Re-arm the doc save watch" "make")))))

(ert-deftest claude-phone-task-sub-names-where ()
  (require 'claude-phone)
  (should (string-match-p "ws/homun" (neomoon-task-sub (neomoon-task-row (list :state "running" :kind "subagent" :where "ws/homun")) 80)))
  (should-not (string-match-p "·  ·" (neomoon-task-sub (neomoon-task-row (list :state "running" :kind "job")) 80))))

(ert-deftest claude-board-meter-width-narrow ()
  (should (= 24 (claude-board-meter-width 120 18)))
  (should (= 24 (claude-board-meter-width 49 0)))
  (should (= 21 (claude-board-meter-width 25 0)))
  (should (= 6 (claude-board-meter-width 8 0))))

(defmacro claude-board-test--with-board (&rest body)
  "Run BODY in an empty board shown in the selected window, its sources stubbed."
  `(cl-letf (((symbol-function 'claude-board--mains) #'ignore)             ((symbol-function 'claude-board--tasks) #'ignore)
             ((symbol-function 'claude-board--meters) #'ignore)
             ((symbol-function 'claude-touch) #'ignore))
     (with-temp-buffer
       (claude-board-mode)
       (set-window-buffer (selected-window) (current-buffer))
       (unwind-protect (progn ,@body)
         (neomoon-sched-cancel (cons 'board-resize (current-buffer)))))))

(ert-deftest claude-board-redraw-does-not-trigger-itself ()
  (claude-board-test--with-board
   (let ((draws 0))
     (add-function :before (symbol-function 'claude-board--draw) (lambda () (setq draws (1+ draws)))
                   '((name . count)))
     (unwind-protect
         (progn
           (claude-board--draw)
           ;; The size hook after a draw: same width, so nothing is scheduled
           (claude-board--resized (selected-window))
           (should-not (neomoon-sched-next-time (cons 'board-resize (current-buffer))))
           ;; A real change schedules one redraw, however often the hook runs,
           ;; and the hook itself draws nothing
           (setq claude-board--width (1+ claude-board--width))
           (claude-board--resized (selected-window))
           (claude-board--resized (selected-window))
           (should (neomoon-sched-next-time (cons 'board-resize (current-buffer))))
           (should (= draws 1))
           ;; The job draws once; a second run is a no-op
           (neomoon-sched-cancel (cons 'board-resize (current-buffer)))
           (claude-board--resize-redraw (current-buffer))
           (should (= draws 2))
           (claude-board--resize-redraw (current-buffer))
           (claude-board--resized (selected-window))
           (should (= draws 2))
           (should-not (neomoon-sched-next-time (cons 'board-resize (current-buffer)))))
       (remove-function (symbol-function 'claude-board--draw) 'count)))))

(ert-deftest claude-board-pixel-widths-fill-the-body ()
  (let ((total (lambda (widths char) (+ (apply #'+ widths)
                                        (* claude-board-column-gap char (1- (length widths)))))))
    ;; Whatever the window and the character measure, the columns and gaps add up to the body
    (dolist (case '((120 1082 9) (120 1080 9) (80 727 9) (50 400 8) (35 245 7) (200 2001 10)))
      (pcase-let* ((`(,chars ,body ,char) case)
                   (layout (claude-board-layout chars))
                   (widths (claude-board-pixel-widths layout body char)))
        (should (= (length widths) (length layout)))
        (should (= body (funcall total widths char)))))
    ;; A fixed column with glyphs wider than a character grows to them, at the cost of the last one
    (let* ((layout (claude-board-layout 120))
           (plain (claude-board-pixel-widths layout 1082 9))
           (wide (claude-board-pixel-widths layout 1082 9 '(nil nil nil nil nil nil nil 115 nil))))
      (should (= 115 (nth 7 wide)))
      (should (= (nth 8 plain) (nth 8 wide)))
      (should (= 61 (- (nth 4 plain) (nth 4 wide))))
      (should (= 1082 (funcall total wide 9))))))

;; A batch frame does not lay out stretch glyphs, so the line is added up from its
;; text and the pixel widths of its display spaces.
(defun claude-board-test--line-pixels ()
  "Pixels of the line at point: characters, and spaces by their (space :width (N))."
  (let ((pixels 0))
    (dolist (pos (number-sequence (pos-bol) (1- (pos-eol))) pixels)
      (setq pixels (+ pixels (pcase (get-text-property pos 'display)
                               (`(space :width (,n)) n)
                               (`(space :align-to ,_) 0)
                               (_ (char-width (char-after pos)))))))))

(ert-deftest claude-board-table-lines-fill-the-window ()
  (let ((tasks (list (list :kind 'job :running t :desc "build" :type "job" :model "m")
                     (list :kind 'job :running t :desc (make-string 300 ?x) :type "job"))))
    (cl-letf (((symbol-function 'claude-board--background-status) #'ignore))
      (claude-board-test--with-board
       (let ((inhibit-read-only t)
             (body (claude-board--body-pixels)))
         (claude-board--table tasks (claude-board-layout (claude-board--chars)))
         (goto-char (point-min))
         (should (= 3 (count-lines (point-min) (point-max))))
         (while (not (eobp))
           (should (= body (claude-board-test--line-pixels)))
           (forward-line 1)))))))

(ert-deftest claude-board-activity-cell-is-the-text-strip ()
  "The Activity cell is the text strip of the task's events."
  (let ((claude-board-activity-cells 6)
        (task (list :kind 'subagent :id "z" :transcript "/t")))
    (cl-letf (((symbol-function 'claude-board--activity)
               (lambda (_) (list '(:kind read) '(:kind edit)))))
      (let ((cell (claude-board--activity-cell task)))
        (should-not (get-text-property 0 'display cell))
        (should (equal-including-properties
                 cell (widgetry-activity-strip (list '(:kind read) '(:kind edit)) 6)))))))

(ert-deftest claude-board-activity-cell-from-transcript-and-requests ()
  (let ((file (make-temp-file "board" nil ".jsonl"))
        (claude-tasks--activity (make-hash-table :test #'equal))
        (claude-board-activity-cells 4)
        (claude-board--requests
         '(((id . "1-1") (tool . "Bash") (summary . "rm x") (since . 100) (agent . :null))
           ((id . "1-2") (tool . "Edit") (summary . "a.el") (since . 101)
            (agent . ((id . "abc") (type . "dev")))))))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"thinking\"},{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"Agent\",\"input\":{\"description\":\"Dig\"}}]}}\n"))
          ;; The Manager's row: its transcript, then the request that names no agent
          (let ((cell (claude-board--activity-cell (list :kind 'main :role 'manager :transcript file))))
            (should (equal "·▪◆!" (substring-no-properties cell)))
            (should (get-text-property 3 'widgetry-activity-wait cell))
            (should (string-prefix-p "wait · Bash rm x" (get-text-property 3 'help-echo cell))))
          ;; A subagent's row takes the request that names it, another role's none
          (should (equal "·▪◆!" (substring-no-properties
                                 (claude-board--activity-cell
                                  (list :kind 'subagent :id "abc" :transcript file)))))
          (should (equal "··▪◆" (substring-no-properties
                                 (claude-board--activity-cell
                                  (list :kind 'main :role 'mechanic :transcript file)))))
          ;; No transcript, no strip
          (should (equal "" (claude-board--activity-cell (list :kind 'job)))))
      (delete-file file))))

(defconst claude-board-test--usage-fixture
  (expand-file-name "agent-usage-fixture.jsonl" (file-name-directory (or load-file-name buffer-file-name))))

(ert-deftest claude-board-tokens-cell-of-an-agent-row ()
  "An agent's row shows its tokens and rate; in a narrow column the short form.  Other
rows (a session, a job) show none, and their transcripts are not read for it."
  (let* ((claude-agent-usage--cache (make-hash-table :test #'equal))
         (agent (list :kind 'subagent :id "abc" :running nil :transcript claude-board-test--usage-fixture))
         (cell (cl-letf (((symbol-function 'claude-board--context-cell) (lambda (_) ""))
                         ((symbol-function 'claude-board--activity-cell) (lambda (_) "")))
                 (nth 6 (claude-board--row-build agent)))))
    ;; finished: 1000 tokens over the 90 s of the run
    ;; finished: no rate, still the full width
    (should (equal "  1.0k        " (substring-no-properties cell)))
    (should (= claude-agent-usage-cell-width (string-width cell)))
    (should (equal cell (claude-board--fit cell claude-agent-usage-cell-width)))
    (should (equal "  1.0k" (claude-board--fit cell claude-board-tokens-narrow)))
    (should (<= (string-width (claude-board--fit cell claude-board-tokens-narrow)) claude-board-tokens-narrow))
    ;; a running agent that went quiet shows for how long, not 0 a second
    (let ((quiet (claude-board--tokens-cell
                  (append (list :running t :active (float-time)) agent))))
      (should (string-match-p "⏳ +[0-9]+[smh]" quiet))
      (should-not (string-match-p "/s" quiet)))
    (should (equal "" (claude-board--tokens-cell
                       (list :kind 'main :role 'manager :transcript claude-board-test--usage-fixture))))
    (should (equal "" (claude-board--tokens-cell (list :kind 'job))))
    (should (= 1 (hash-table-count claude-agent-usage--cache)))
    ;; every cell stays text: the API joins a row's cells
    (should (stringp (claude-board--fit "plain" 3)))))

(ert-deftest claude-board-glance-task-carries-the-tokens ()
  "The phone's glance has each agent's numbers, so the phone formats them to its width."
  (require 'claude-glance)
  (let ((claude-agent-usage--cache (make-hash-table :test #'equal)))
    (cl-letf (((symbol-function 'claude-board--background-status) #'ignore)
              ((symbol-function 'claude-board--last-line) (lambda (_) "")))
      (let ((tokens (plist-get (claude-glance--task (list :kind 'subagent :id "abc" :desc "dig" :running nil
                                                          :transcript claude-board-test--usage-fixture))
                               :tokens)))
        (should (vectorp tokens))
        (should (equal '(1000 6320) (list (aref tokens 0) (aref tokens 1))))
        (should (< (abs (- (aref tokens 2) (/ 1000 90.0))) 0.001)))
      (should (eq :null (plist-get (claude-glance--task (list :kind 'job :desc "build")) :tokens))))))

(ert-deftest claude-board-activity-drops-a-request-the-transcript-passed ()
  (let ((file (make-temp-file "board" nil ".jsonl"))
        (claude-tasks--activity (make-hash-table :test #'equal))
        (claude-board-activity-cells 4)
        (claude-board--requests
         '(((id . "1-1") (tool . "Neomoon variable set") (summary . "x") (since . 1700000000)))))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert "{\"type\":\"assistant\",\"timestamp\":\"2023-11-14T22:13:25Z\",\"message\":{\"content\":[{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"Bash\",\"input\":{\"command\":\"ls\"}}]}}\n"))
          (let ((cell (claude-board--activity-cell (list :kind 'main :role 'manager :transcript file))))
            (should-not (string-search "!" (substring-no-properties cell)))))
      (delete-file file))))

(defun claude-board-test--tasks ()
  (list (list :kind 'job :running t :desc "a" :type "job" :transcript "/x/a" :started 10)
        (list :kind 'job :running t :desc "b" :type "job" :transcript "/x/b" :started 20)))

(ert-deftest claude-board-last-line-is-the-task-tooltip ()
  (cl-letf (((symbol-function 'claude-board--background-status) #'ignore)
            ((symbol-function 'claude-board--last-line) (lambda (task) (concat "said " (plist-get task :desc)))))
    (claude-board-test--with-board
     (let ((inhibit-read-only t) (tasks (claude-board-test--tasks)))
       (claude-board--table tasks (claude-board-layout (claude-board--chars)))
       ;; Header and two rows: no sub-lines
       (should (= 3 (count-lines (point-min) (point-max))))
       (goto-char (point-min))
       (re-search-forward "◌ job.*\\ba\\b")
       (should (equal "said a" (get-text-property (1- (point)) 'help-echo)))
       (should (eq (car tasks) (get-text-property (point) 'claude-board-task)))))))

(ert-deftest claude-board-order-ignores-activity ()
  (let* ((a (list :desc "a" :transcript "/x/a" :started 10 :active 1))
         (b (list :desc "b" :transcript "/x/b" :started 20 :active 2))
         (c (list :desc "c" :transcript "/x/c" :started 30 :active 3))
         (order (lambda (tasks) (mapcar (lambda (task) (plist-get task :desc))
                                        (sort (copy-sequence tasks) #'claude-board--before-p)))))
    (should (equal '("a" "b" "c") (funcall order (list c a b))))
    ;; Events on any row, in any order, move nothing
    (dolist (active '((9 1 5) (1 9 5) (5 5 9)))
      (plist-put a :active (nth 0 active)) (plist-put b :active (nth 1 active))
      (plist-put c :active (nth 2 active))
      (should (equal '("a" "b" "c") (funcall order (list b c a)))))
    ;; A new row appends
    (should (equal '("a" "b" "c" "d")
                   (funcall order (list (list :desc "d" :started 40) c b a))))))

(ert-deftest claude-board-draw-skips-when-nothing-changed ()
  (claude-board-test--with-board
   (cl-letf (((symbol-function 'claude-board--signature) (lambda (&rest _) 'same)))
     (claude-board--draw)
     (let ((inhibit-read-only t)) (goto-char (point-max)) (insert "marker"))
     (claude-board--draw)
     (should (string-suffix-p "marker" (buffer-string)))
     (claude-board--draw t)
     (should-not (string-suffix-p "marker" (buffer-string))))))

(ert-deftest claude-board-idle-ticks-change-nothing ()
  "Heartbeat and timed-redraw frames on an unchanged board leave its text alone."
  (claude-board-test--with-board
   (cl-letf (((symbol-function 'claude-board--signature) (lambda (&rest _) 'same))
             ((symbol-function 'get-buffer-window) (lambda (&rest _) (selected-window))))
     (claude-board--draw)
     (let ((tick (buffer-modified-tick)) (buffer (current-buffer))
           (claude-board-interval 0)
           (neomoon-freeze-watch-largest-gap (cons (- (float-time) 60) 0.5)))
       (dotimes (_ 50)
         (claude-board--heartbeat-frame nil)
         (claude-board--frame buffer))
       (should (= tick (buffer-modified-tick)))
       (should (string-prefix-p " " claude-board--heartbeat-string))))))

(ert-deftest claude-board-keys-act-on-the-task-at-point ()
  (cl-letf (((symbol-function 'claude-board--background-status) #'ignore)
            ((symbol-function 'claude-board--last-line) (lambda (task) (concat "said " (plist-get task :desc)))))
    (claude-board-test--with-board
     (let* ((inhibit-read-only t)
            (tasks (list (list :kind 'job :running t :desc "a" :type "job" :transcript "/x/a" :started 10)
                         (list :kind 'job :running t :desc "b" :type "job" :transcript "/x/b" :started 20)
                         (list :kind 'job :running t :desc "c" :type "job" :transcript "/x/c" :started 30)))
            (task (cadr tasks)))
       (claude-board--table tasks (claude-board-layout (claude-board--chars)))
       (goto-char (point-min))
       (re-search-forward "◌ job.*\\bb\\b")
       (should (eq task (claude-board--task)))
       (let (opened)
         (cl-letf (((symbol-function 'claude-update-status) #'ignore)
                   ((symbol-function 'claude-transcript-open) #'ignore)
                   ((symbol-function 'claude-board--kill-agent-transcripts) #'ignore)
                   ((symbol-function 'neomoon-cockpit) (lambda (file) (setq opened file))))
           (claude-board-open))
         (should (equal "/x/b" opened)))))))

;; A timed refresh lands while Settings is pressed and a row changes: the meters node is
;; kept, so the pressed button is the same widget at release; the table shows the new row.
(ert-deftest claude-board-refresh-under-press-keeps-the-controls ()
  (let ((tasks nil))
    (cl-letf (((symbol-function 'claude-board--mains) #'ignore)              ((symbol-function 'claude-board--tasks) (lambda () tasks))
              ((symbol-function 'claude-board--meters)
               (lambda (_) (widget-create 'widgetry-buttons :buttons '((:label "Settings"))) (insert "\n")))
              ((symbol-function 'claude-board--table)
               (lambda (ts _) (dolist (task ts) (insert (plist-get task :desc) "\n"))))
              ((symbol-function 'claude-board--row) (lambda (task) (plist-get task :desc)))
              ((symbol-function 'claude-board--last-line) #'ignore)
              ((symbol-function 'claude-board--attention) (lambda (_) 'input))
              ((symbol-function 'claude-touch) #'ignore))
      (with-temp-buffer
        (claude-board-mode)
        (set-window-buffer (selected-window) (current-buffer))
        (claude-board--draw)
        (let* ((at (car (neomoon-view-region 'meters)))
               (w (widget-at at))
               (widgetry-mouse-down (float-time))
               (widgetry-mouse-down-at (copy-marker at))
               (widgetry-press-target (widgetry-target-at at)))
          (should w)
          (setq tasks (list (list :desc "new agent" :running t)))
          (claude-board--refresh (current-buffer))
          (should (string-match-p "new agent" (buffer-string)))
          (should (eq w (widget-at (car (neomoon-view-region 'meters)))))
          (should (widgetry-on-target-p at w)))
        (neomoon-sched-cancel (cons 'board-resize (current-buffer)))))))

(provide 'claude-board-test)

(ert-deftest claude-board-role-pin-sits-beside-the-projects-dir ()
  "A role's pinned session is read beside its projects directory."
  (let* ((root (file-name-as-directory (make-temp-file "board-pin" t)))
         (dir (expand-file-name "projects/" root)))
    (unwind-protect
        (progn
          (make-directory dir)
          (write-region "abc" nil (expand-file-name "mechanic-session" root))
          (should (equal (claude-board--role-pin 'mechanic dir)
                         (expand-file-name "mechanic-session" root)))
          (should (equal (claude-board--role-pin 'other dir)
                         (expand-file-name "~/.claude/other-session"))))
      (delete-directory root t))))

(ert-deftest claude-board-unchanged-draw-lists-no-directory ()
  "A second draw over an unchanged transcript tree reads none of its directories:
every listing is reused."
  (let* ((root (make-temp-file "board-tree" t))
         (elsewhere (file-name-as-directory (make-temp-file "board-elsewhere" t)))
         (claude-agent-projects root)
         (claude-agent--listings (make-hash-table :test #'equal))
         (claude-board-role-dirs `((manager . ,root)))
         (claude-tasks-headless-globs nil)
         ;; The board's directories outside the projects tree, out of the way
         (claude-approve-dir elsewhere)
         (claude-bus-dir (expand-file-name "missing/" elsewhere))
         (old (time-subtract nil 3600))
         (reads 0))
    (unwind-protect
        (progn
          (dotimes (i 30)
            (let ((file (expand-file-name (format "p%d/s%02d.jsonl" (% i 3) i) root)))
              (make-directory (file-name-directory file) t)
              (write-region "{}\n" nil file nil 'silent)
              (when (zerop (% i 5))
                (make-directory (expand-file-name (format "p%d/s%02d/subagents/workflows/w" (% i 3) i) root) t))))
          (dolist (dir (cons root (seq-filter #'file-directory-p (directory-files-recursively root "" t))))
            (set-file-times dir old))
          (cl-letf (((symbol-function 'claude-main-session-id) (lambda () nil)))
            (with-temp-buffer
              (claude-board--draw t)
              (dolist (fn '(directory-files directory-files-and-attributes file-expand-wildcards))
                (advice-add fn :before (lambda (file &rest _)
                                        (when (file-in-directory-p file root) (cl-incf reads)))
                            '((name . count))))
              (unwind-protect (claude-board--draw)
                (dolist (fn '(directory-files directory-files-and-attributes file-expand-wildcards))
                  (advice-remove fn 'count)))))
          (should (= 0 reads)))
      (delete-directory root t)
      (delete-directory elsewhere t))))

(ert-deftest claude-board-heartbeat-tick-changes-only-header ()
  (with-temp-buffer
    (insert "body")
    (set-window-buffer (selected-window) (current-buffer))
    (let ((tick (buffer-chars-modified-tick)) (text (buffer-string))
          (claude-board--heartbeat-string "") (forced 0)
          (neomoon-freeze-watch-largest-gap (cons (- (float-time) 180) 1.2)))
      (cl-letf (((symbol-function 'force-mode-line-update) (lambda (&rest _) (cl-incf forced))))
        (claude-board--heartbeat-tick (selected-window))
        (claude-board--heartbeat-tick (selected-window)))
      (should (= tick (buffer-chars-modified-tick)))
      (should (equal text (buffer-string)))
      (should (= forced 1))   ; the second tick changed nothing, so no redraw
      (should (string-match-p "^ largest stall 3m (1\\.2 s)" claude-board--heartbeat-string)))))

(ert-deftest claude-board-watch-files-once-per-board ()
  ;; Every draw used to call the file watch: each added watches and a fresh throttle,
  ;; and every file change then redrew once per throttle, which added more.
  (let* ((dir (make-temp-file "board" t))
         (claude-tasks-jobs-dir dir) (claude-tasks-watch-dir dir)
         (claude-tasks-ledger (expand-file-name "ledger.jsonl" dir))
         (adds 0))
    (unwind-protect
        (with-temp-buffer
          (cl-letf (((symbol-function 'file-notify-add-watch) (lambda (&rest _) (cl-incf adds))))
            (claude-board--watch-files (current-buffer))
            (let ((after-one adds))
              (dotimes (_ 5) (claude-board--watch-files (current-buffer)))
              (should (= adds after-one)))))
      (delete-directory dir t))))

(ert-deftest claude-board-phone-width-one-line-per-row ()
  "At 40 columns, the phone's width, the whole board (controls, meters, the table)
truncates instead of wrapping, and every table row fits the body."
  (let ((tasks (list (list :kind 'job :running t :desc (make-string 120 ?x) :type "job" :model "opus")
                     (list :kind 'agent :running nil :desc "short" :type "agent" :model "sonnet")))
        (main (list :transcript "/nonexistent.jsonl")))
    (cl-letf (((symbol-function 'claude-board--mains) (lambda () (list main)))              ((symbol-function 'claude-board--tasks) (lambda () tasks))
              ((symbol-function 'claude-board--context) (lambda (_) (list 120000 200000)))
              ((symbol-function 'claude-board--usage)
               (lambda () (list 42 (+ (float-time) 7200) 77 (+ (float-time) 300000))))
              ((symbol-function 'claude-board--background-status) #'ignore)
              ((symbol-function 'claude-board--attention) (lambda (_) 'input))
              ((symbol-function 'claude-touch) #'ignore))
      (save-window-excursion
        (delete-other-windows)
        (split-window-right 40)
        (claude-board)
        (set-window-buffer (selected-window) (get-buffer "*claude-board*"))
        (with-current-buffer "*claude-board*"
          (unwind-protect
              (let ((body (claude-board--body-pixels)))
                (claude-board--draw t)
                (should (<= (window-body-width) 40))
                (should truncate-lines)
                (goto-char (point-min))
                (let ((rows 0))
                  (while (not (eobp))
                    (when (get-text-property (point) 'claude-board-task)
                      (cl-incf rows)
                      (should (<= (claude-board-test--line-pixels) body)))
                    (forward-line 1))
                  (should (= 3 rows))) ; All agents, the main session and its running task
                (should-not (string-match-p "[0-9]+ done" (buffer-string))))
            (neomoon-sched-cancel (cons 'board-resize (current-buffer)))
            (kill-buffer)))))))

(ert-deftest claude-board-click-on-a-row-only-moves-point ()
  (should (eq (lookup-key claude-board-row-map [mouse-1]) #'mouse-set-point)))

(ert-deftest claude-board-attention-is-failed-stalled-or-asking ()
  (cl-letf (((symbol-function 'claude-board--background-status) #'ignore)
            ((symbol-function 'claude-board--waiting-p) (lambda (task) (plist-get task :asks))))
    (let ((now (float-time)))
      (should-not (claude-board--attention (list :kind 'job :running t)))
      (should (eq 'input (claude-board--attention (list :kind 'job :running t :asks t))))
      (should (eq 'stopped (claude-board--attention
                            (list :kind 'subagent :running t :active (- now 5000)))))
      (should-not (claude-board--attention (list :kind 'subagent :running nil :active now)))
      (cl-letf (((symbol-function 'claude-board--background-status) (lambda (_) 'failed)))
        (should (eq 'failed (claude-board--attention (list :kind 'subagent :running nil))))))))

(ert-deftest claude-board-quiet-line-counts-running-and-points-to-work ()
  (cl-letf (((symbol-function 'claude-board--mains) #'ignore)            ((symbol-function 'claude-board--tasks)
             (lambda () (list (list :kind 'job :running t :desc "a" :started 1)
                              (list :kind 'job :running t :desc "b" :started 2))))
            ((symbol-function 'claude-board--meters) #'ignore)
            ((symbol-function 'claude-board--background-status) #'ignore)
            ((symbol-function 'claude-board--waiting-p) #'ignore)
            ((symbol-function 'claude-touch) #'ignore))
    (with-temp-buffer
      (claude-board-mode)
      (set-window-buffer (selected-window) (current-buffer))
      (claude-board--draw t)
      (should (string-match-p "All clear · 2 running" (buffer-string)))
      (should (string-match-p "◌ job +a" (buffer-string)))
      (should (eq #'claude-board-work (key-binding (kbd "w")))))))

(ert-deftest claude-board-quiet-subagent-of-ended-session-is-not-stalled ()
  "A subagent that went quiet in a session no main row is part of is not shown as
stalled; one of the current session is."
  (let ((main (list :kind 'main :transcript "/p/now.jsonl"))
        (gone (list :kind 'subagent :transcript "/p/old/subagents/agent-a.jsonl"))
        (here (list :kind 'subagent :transcript "/p/now/subagents/agent-b.jsonl")))
    (cl-letf (((symbol-function 'claude-board--attention)
               (lambda (task) (and (eq (plist-get task :kind) 'subagent) 'stopped))))
      (should-not (claude-board--needs-cal-p gone (list main gone here)))
      (should (claude-board--needs-cal-p here (list main gone here))))))

(ert-deftest claude-board-all-clear-says-the-running-count ()
  (with-temp-buffer
    (claude-board--all-clear 1)
    (should (string-match-p "All clear · 1 running" (buffer-string)))))

(ert-deftest claude-board-waiting-row-has-the-columns-of-a-running-one ()
  "A row waiting on a permission and a running row have the same cells, widths and
a \"● kind\" activity cell; the wait reads \"wait input\"."
  (let ((claude-board--requests nil))
    (cl-letf (((symbol-function 'claude-board--activity)
               (lambda (task) (if (plist-get task :waits)
                                  '((:kind wait :pending t)) '((:kind bash)))))
              ((symbol-function 'claude-board--background-status) #'ignore))
      (let ((run (claude-board--row (list :kind 'job :running t :desc "a" :transcript "/x/a")))
            (wait (claude-board--row (list :kind 'job :running t :desc "b" :waits t :transcript "/x/b"))))
        (should (= (length run) (length wait)))
        (should (string-prefix-p "◌ " (nth 8 wait)))
        (should (= (string-width (nth 9 run)) (string-width (nth 9 wait))))
        (should (string-match-p "● wait input" (substring-no-properties (nth 9 wait))))
        (should (string-match-p "● bash" (substring-no-properties (nth 9 run))))))))

;;; RET on the board: a row opens its detail (as i does), a button is pressed

(require 'evil)
(require 'neomoon-iface)
;; Loaded now, so the detail command's own require does not replace the stub
(require 'claude-task-detail)

(defun claude-board-test--ret-at (state)
  "The command RET runs at point in the board under evil STATE (nil: plain Emacs)."
  (if state
      (progn (evil-local-mode 1) (evil-change-state state))
    (when (bound-and-true-p evil-local-mode) (evil-local-mode -1)))
  (key-binding (kbd "RET")))

(ert-deftest claude-board-ret-opens-detail-on-a-row-and-presses-a-button ()
  (dolist (state '(nil normal neomoon-interface))
    (cl-letf (((symbol-function 'claude-board--last-line) #'ignore))
      (claude-board-test--with-board
       (let* ((inhibit-read-only t)
              (task (list :kind 'job :running t :desc "row" :type "job"
                          :transcript "/x/row" :started 10))
              (pressed nil) (detail nil) (opened nil))
         (widget-create 'widgetry-buttons
                        :buttons (list (list :label "Settings"
                                             :notify (lambda (&rest _) (setq pressed t)))))
         (insert "\n")
         (claude-board--table (list task) (claude-board-layout (claude-board--chars)))
         (cl-letf (((symbol-function 'claude-task-detail-open) (lambda (tk) (setq detail tk)))
                   ((symbol-function 'claude-update-status) #'ignore)
                   ((symbol-function 'claude-board--kill-agent-transcripts) #'ignore)
                   ((symbol-function 'neomoon-cockpit) (lambda (file) (setq opened file)))
                   ((symbol-function 'claude-transcript-open) #'ignore))
           (goto-char (point-min))
           (re-search-forward "◌ job.*\\brow\\b")
           (call-interactively (claude-board-test--ret-at state))
           (should (eq task detail))
           (should-not opened)          ; the detail, not the transcript
           ;; i is the same command, o the transcript (the interface state has
           ;; its own i and o)
           (unless (eq state 'neomoon-interface)
             (should (eq (key-binding (kbd "RET")) #'claude-board-focus))
             (should (eq (key-binding "i") #'claude-board-detail))
             (setq detail nil)
             (call-interactively (key-binding "o"))
             (should (equal "/x/row" opened))
             (should-not detail))
           (setq detail nil)
           ;; On the button RET presses it and opens nothing
           (goto-char (point-min))
           (should-not pressed)
           (call-interactively (claude-board-test--ret-at state))
           (should pressed)
           (should-not detail)))))))

;;; Column order: Status, Activity, Tokens, Task, then Where and the rest

(ert-deftest claude-board-layout-order-at-140-100-70 ()
  "Status, Activity, Tokens, Task come first; Where goes first when narrow, then the
optional ones; Status, Activity and Tokens shrink before they drop."
  (let ((names (lambda (chars) (mapcar #'car (claude-board-layout chars))))
        (width (lambda (chars name) (nth 2 (assoc name (claude-board-layout chars))))))
    ;; 140: everything, in the new order, the first three at their full width
    (should (equal '("Status" "Activity" "Latest" "Tokens" "Task" "Where" "Type" "Model" "Age" "Context")
                   (funcall names 140)))
    (should (= 10 (funcall width 140 "Status")))
    (should (= 14 (funcall width 140 "Activity")))
    (should (= claude-agent-usage-cell-width (funcall width 140 "Tokens")))
    ;; 100: Where is gone, the three shrink and still show
    (should (equal '("Status" "Activity" "Tokens" "Task" "Type" "Model" "Age" "Context")
                   (funcall names 100)))
    (should (= 6 (funcall width 100 "Status")))
    (should (= 14 (funcall width 100 "Activity")))
    (should (= claude-board-tokens-narrow (funcall width 100 "Tokens")))
    ;; 70: the optional columns are dropped, the three stay short, Task never goes
    (should (equal '("Status" "Activity" "Tokens" "Task" "Context") (funcall names 70)))
    (should (= 6 (funcall width 70 "Status")))
    (dolist (n '(140 100 70 50 35))
      (should (>= (funcall width n "Task") 22))
      (should (<= (let ((l (claude-board-layout n)))
                    (+ (apply #'+ (mapcar #'caddr l)) (1- (length l))))
                  n)))
    (should (equal '("Status" "Task") (funcall names 35)))))

(ert-deftest claude-board-layout-narrow-terminal ()
  "Under 70 columns the board is Status in full and Task; 70 keeps the wide layout."
  (should (equal '("Status" "Task") (mapcar #'car (claude-board-layout 50))))
  (should (= 10 (nth 2 (assoc "Status" (claude-board-layout 50)))))
  (should (<= (+ 10 1 (nth 2 (assoc "Task" (claude-board-layout 50)))) 50))
  (should (equal '("Status" "Activity" "Tokens" "Task" "Context")
                 (mapcar #'car (claude-board-layout 70)))))

(ert-deftest claude-board-status-cell-kind-labels ()
  "The Status cell is the state dot and a short kind: agents by their type, other
work by what it is."
  (cl-letf (((symbol-function 'claude-board--background-status) #'ignore))
    (let ((cell (lambda (&rest plist) (substring-no-properties (claude-board--status-cell plist)))))
      (should (equal "● impl" (funcall cell :kind 'subagent :type "implementer" :running t)))
      (should (equal "● research" (funcall cell :kind 'subagent :type "research" :running t)))
      (should (equal "● agent" (funcall cell :kind 'subagent :type "general-purpose" :running t)))
      (should (equal "● main" (funcall cell :kind 'main :running t)))
      (should (equal "◌ job" (funcall cell :kind 'job :running t)))
      (should (equal "◌ shell" (funcall cell :kind 'shell :running t))))
    ;; Never wider than the column; the dot keeps its state face and tooltip
    (let ((cell (claude-board--status-cell (list :kind 'subagent :type "a-very-long-agent-type" :running t
                                                     :active (float-time)))))
      (should (<= (string-width cell) 10))
      (should (eq 'widgetry-status-pending (get-text-property 0 'face cell)))
      (should (equal "running" (get-text-property 0 'help-echo cell)))
      ;; The short form of a narrow column: the dot and four letters
      (should (= 6 (string-width (claude-board--fit cell 6)))))
    (should (equal "● rese" (substring-no-properties
                             (claude-board--fit (claude-board--status-cell
                                                 (list :kind 'subagent :type "research" :running t)) 6))))
    ;; The row carries it, after the old cells
    (should (stringp (nth 8 (claude-board--row-build (list :kind 'job :running t :desc "x")))))))

;;; Latest: the detail of the Activity cell as a column of its own

(ert-deftest claude-board-latest-column-position-and-width ()
  (let ((names (mapcar #'car (claude-board-layout 160))))
    (should (equal "Latest" (nth (1+ (seq-position names "Activity")) names)))
    (should (= 12 (nth 2 (assoc "Latest" (claude-board-layout 160)))))
    (should (memq 'latest claude-board-optional-columns))))

(ert-deftest claude-board-latest-column-drops-after-where ()
  (let ((names (lambda (chars) (mapcar #'car (claude-board-layout chars)))))
    (should (member "Latest" (funcall names 140)))
    (should-not (member "Where" (funcall names 120)))
    (should (member "Latest" (funcall names 120)))
    (should-not (member "Latest" (funcall names 100)))
    (should (member "Type" (funcall names 100)))
    (should-not (member "Latest" (funcall names 70)))))

(ert-deftest claude-board-latest-cell-and-compact-activity ()
  (let ((task (list :kind 'job :transcript "/nonexistent.jsonl"))
        (claude-board--requests nil)
        (claude-board-activity-cells 14))
    (should (= 14 (string-width (claude-board--activity-cell task))))
    (should (equal "● idle" (string-trim (substring-no-properties (claude-board--latest-cell task)))))
    (should (= 12 (string-width (claude-board--latest-cell task))))
    (should (equal "" (claude-board--latest-cell (list :kind 'job))))))

(ert-deftest claude-board-d-toggles-the-latest-column ()
  ;; Loaded first: the command's own require would replace the stub
  (require 'claude-settings)
  (let ((claude-board-visible-columns claude-board-optional-columns) saved)
    (cl-letf (((symbol-function 'claude-settings-set)
               (lambda (var val) (setq saved (cons var val)) (set var val))))
      (claude-board-toggle-activity-detail)
      (should (eq 'claude-board-visible-columns (car saved)))
      (should-not (memq 'latest claude-board-visible-columns))
      (should (memq 'activity claude-board-visible-columns))
      (should-not (member "Latest" (mapcar #'car (claude-board-layout 160))))
      (claude-board-toggle-activity-detail)
      (should (memq 'latest claude-board-visible-columns))
      (should (member "Latest" (mapcar #'car (claude-board-layout 160)))))))

(ert-deftest claude-board-model-is-terse ()
  (should (equal (claude-agent-model-short "claude-opus-5-5-20260101") "opus 5.5"))
  (should (equal (claude-agent-model-short "claude-sonnet-5-5") "sonnet 5.5"))
  (should (equal (claude-agent-model-short nil) ""))
  (should (equal (get-text-property 0 'help-echo (claude-agent-model-short "claude-opus-5-5-20260101"))
                 "claude-opus-5-5-20260101")))

(ert-deftest claude-board-shell-cell-never-has-a-newline ()
  (let* ((cmd "cat > /tmp/wi-ert.sh <<'E'\n#!/bin/sh\nroot=$HOME/x\nE")
         (cell (claude-board--task-cell (list :kind 'shell :desc cmd)))
         (parent (claude-board--task-cell (list :kind 'subagent :desc "Dig" :shells (list 1)))))
    (should-not (string-match-p "[\n\r]" cell))
    (should-not (string-match-p "[\n\r]" parent))))

(ert-deftest claude-tasks-worker-ledger-is-parsed-once-while-unchanged ()
  (let* ((file (make-temp-file "ledger")) (claude-tasks-ledger file) (reads 0))
    (unwind-protect
        (progn
          (write-region "{\"name\":\"w1\"}\n{\"name\":\"w2\",\"exit\":0}\n" nil file nil 'quiet)
          (cl-letf* ((read (symbol-function 'claude-tasks--open-workers))
                     ((symbol-function 'claude-tasks--open-workers) (lambda () (cl-incf reads) (funcall read))))
            (dotimes (_ 3) (should (equal (mapcar (lambda (r) (plist-get r :id)) (claude-tasks--workers)) '("w1"))))
            (should (= reads 1))))
      (delete-file file))))

(ert-deftest claude-tasks-headless-files-are-matched-once-per-interval ()
  (let ((claude-tasks--headless-files nil) (claude-tasks-headless-globs '("/nowhere/*/tasks.json")) (globs 0))
    (cl-letf (((symbol-function 'claude-agent-glob) (lambda (_) (cl-incf globs) nil)))
      (dotimes (_ 3) (claude-tasks--headless))
      (should (= globs 1)))))

(defun claude-board-test--gutter (task)
  "The bar glyph of TASK's gutter string, with its properties."
  (cadr (get-text-property 0 'display (claude-board--gutter-string task))))

(ert-deftest claude-board-gutter-only-on-focusable-rows ()
  "The gutter strips are margin overlays on focusable rows only; the focused
row's bar is bold, the others are not, and a click does nothing."
  (let ((claude-board--followed 'all)
        (all '(:all t :transcript "/x"))
        (plain '(:kind shell :desc "ls")))
    (with-temp-buffer
      (insert (propertize "all\n" 'claude-board-task all)
              (propertize "plain\n" 'claude-board-task plain))
      (claude-board--mark-focus)
      (let ((ovs (overlays-in (point-min) (point-max))))
        (should (= (length ovs) 1))
        (should (= (overlay-start (car ovs)) (point-min))))
      (should (= left-margin-width 1)))
    (let ((bar (claude-board-test--gutter all)))
      (should (equal bar "▎"))
      (should (eq (plist-get (get-text-property 0 'face bar) :weight) 'bold))
      (should-not (get-text-property 0 'keymap bar)))
    (setq claude-board--followed 'main)
    (should-not (plist-get (get-text-property 0 'face (claude-board-test--gutter all)) :weight))))

(ert-deftest claude-board-gutter-is-a-gpu-spec-when-an-app-offers-one ()
  "With a `board-gutter-spec' app the margin shows its spec, lit for the followed row,
and a click does nothing; without one the text bar is drawn."
  (let ((claude-board--followed 'all) (asked nil))
    (cl-letf (((symbol-function 'neomoon-apps-first)
               (lambda (point &rest args) (push (cons point args) asked) '((margin left-margin) (surface :id 7)))))
      (let ((s (claude-board--gutter-string '(:all t :transcript "/x"))))
        (should (equal (get-text-property 0 'display s) '((margin left-margin) (surface :id 7))))
        (should-not (get-text-property 0 'keymap s))
        (should (eq (car (car asked)) 'board-gutter-spec))
        (should (eq (nth 2 (car asked)) t))))))

(ert-deftest claude-board-fold-marker-is-a-button ()
  (let ((m (claude-board--fold-marker '(:children 3 :unfolded t))))
    (should (equal (substring-no-properties m) "⌄3"))
    (should (eq (lookup-key (get-text-property 0 'keymap m) [mouse-1]) 'claude-board-fold-click))
    (should (get-text-property 0 'mouse-face m))
    (should (equal (substring-no-properties (claude-board--fold-marker '(:children 2))) "▸2"))))

(ert-deftest claude-board-mouse-click-does-not-follow ()
  (let ((scheduled 0))
    (cl-letf (((symbol-function 'neomoon-sched-after-idle) (lambda (&rest _) (cl-incf scheduled))))
      (let ((last-command-event '(mouse-1 nil)))
        (claude-board--follow-soon))
      (should (= scheduled 0))
      (let ((last-command-event ?j))
        (claude-board--follow-soon))
      (should (= scheduled 1)))))

(ert-deftest claude-board-blank-line-has-no-task ()
  "A blank line (below the last row, between sections) is no row: no task at point."
  (let ((task (list :id "a")))
    (with-temp-buffer
      (insert (propertize "row text\n" 'claude-board-task task) "\n")
      (goto-char (point-max))
      (should-not (claude-board--task-at-point))
      (goto-char 1)
      (should (eq task (claude-board--task-at-point)))
      (goto-char 9)
      (should (eq task (claude-board--task-at-point))))))

(ert-deftest claude-board-session-line-shows-unread-count ()
  "A session's divider line carries a quiet count of its unread messages; none at zero,
and a container or subagent row never has one."
  (let ((unread 3))
    (cl-letf (((symbol-function 'neomoon-unread-count) (lambda (_) unread)))
      (let* ((task '(:kind main :role mechanic :desc "Bolt" :transcript "/x/b.jsonl"))
             (line (claude-board--section-line task)))
        (should (string-match "Bolt  ● 3" line))
        (should (memq 'neomoon-board-unread (ensure-list (get-text-property (string-match "●" line) 'face line))))
        (should (string-match "3 unread" (get-text-property (string-match "●" line) 'help-echo line)))
        (should (equal "" (neomoon-board--unread-note '(:kind container :desc "box" :transcript "/x/b.jsonl"))))
        (setq unread 0)
        (should (equal "" (neomoon-board--unread-note task)))
        (should-not (string-search "unread" (format "%S" (claude-board--section-line task))))))))

(ert-deftest claude-board-edge-stops-short-in-a-terminal ()
  "A line that fills a terminal's last column shows the truncation mark there."
  (cl-letf (((symbol-function 'display-graphic-p) (lambda (&rest _) nil)))
    (should (equal (get-text-property 0 'display (claude-board--edge))
                   '(space :align-to (- right 1)))))
  (cl-letf (((symbol-function 'display-graphic-p) (lambda (&rest _) t)))
    (should (equal (get-text-property 0 'display (claude-board--edge))
                   '(space :align-to right)))))

