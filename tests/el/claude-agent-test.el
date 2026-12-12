;;; claude-agent-test.el --- ERT for claude-agent.el -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/claude-agent-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'claude-agent)
(require 'neomoon-app-follow)
(require 'claude-follow) ; before a test binds its variables
(require 'claude-dashboard)
(require 'neomoon-test-helper)
(require 'claude-tasks)

(ert-deftest claude-agent-tasks-stop-is-the-one-button ()
  "A running task's row ends in the one button system's danger button, held to
confirm, that stops that task; a task that is over shows its status as text."
  (let* ((run '(:status running :kind "bash" :desc "build the thing" :started 1.0))
         (done '(:status done :kind "agent" :desc "old job" :started 1.0 :ended 2.0))
         (stopped nil))
    (cl-letf (((symbol-function 'claude-agent-tasks--list) (lambda () (list run done)))
              ((symbol-function 'claude-tasks--stop) (lambda (task) (push task stopped))))
      (with-temp-buffer
        (claude-agent-tasks--draw)
        (goto-char (point-min))
        (search-forward "build the thing")
        (search-forward "stop" (line-end-position))
        (let ((stop (widget-at (match-beginning 0))))
          (should (eq (widget-get stop :label-face) 'neomoon-button-danger))
          (should (eq (widget-get stop :confirm) 'hold))
          (should (widget-get stop :help-echo))
          (widgetry-button--do-press stop)
          (should (equal stopped (list run))))
        (search-forward "old job")
        (should-not (search-forward "stop" (line-end-position) t))
        (should (search-forward "done" (line-end-position) t))))))

(defun claude-agent-test--transcript (dir)
  "Write a transcript with a cut first line, a malformed line and two tool calls."
  (let ((file (expand-file-name "t.jsonl" dir)))
    (with-temp-file file
      (insert "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"tool_use\",\"name\":\"Old\"}]}}\n"
              "not json\n"
              "[1,2]\n"
              "{\"type\":\"assistant\",\"timestamp\":\"2026-10-20T10:00:00Z\",\"message\":{\"content\":[{\"type\":\"tool_use\",\"name\":\"Read\",\"input\":{\"file_path\":\"/w/a.el\"}}]}}\n"
              "{\"type\":\"assistant\",\"timestamp\":\"2026-10-20T10:01:00Z\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"first\"},{\"type\":\"tool_use\",\"name\":\"Bash\",\"input\":{\"command\":\"echo hello\\nsecond line\"}}]}}\n"
              "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"latest words\"}]}}\n"))
    file))

(ert-deftest claude-agent-tail-parses-tools-and-text ()
  (neomoon-test-with-temp-dir (dir "agent")
    (let* ((file (claude-agent-test--transcript dir))
           (tail (claude-agent--tail file)))
      (should (equal (mapcar #'cadr (plist-get tail :tools)) '("Bash" "Read" "Old")))
      (should (equal (nth 2 (car (plist-get tail :tools))) "echo hello"))
      (should (equal (nth 2 (cadr (plist-get tail :tools))) "/w/a.el"))
      (should (equal (plist-get tail :text) "latest words"))
      ;; a window that starts mid-line drops the cut first line
      (let ((claude-agent-tail-bytes 330))
        (should-not (member "Old" (mapcar #'cadr (plist-get (claude-agent--tail file) :tools))))))))

(defmacro claude-agent-test--with-db (&rest body)
  `(neomoon-test-with-temp-dir (dir "agentdb")
     (let* ((claude-agent-db (expand-file-name "u.sqlite" dir))
            (db (sqlite-open claude-agent-db)))
         (progn
           (sqlite-execute db "create table messages (id, ts, session_id, agent_id, model, input_tokens, output_tokens, cache_creation_input_tokens, cache_read_input_tokens)")
           (sqlite-execute db "create view message_costs as select *, input_tokens * 1.0 / 1000000 cost_usd from messages")
           (sqlite-execute db "create table agent_runs (session_id, name, kind, cwd, started_at, state, last_seen, pid)")
           (sqlite-execute db "create table events (ts, source, kind, detail, session_id)")
           (sqlite-execute db "insert into messages values ('a', 1, 's', null, 'opus', 10, 5, 2, 8)")
           (sqlite-execute db "insert into messages values ('b', 2, 's', 'x1', 'sonnet', 1000000, 7, 0, 0)")
           (sqlite-execute db "insert into messages values ('c', 3, 's', 'x1', 'sonnet', 1000000, 1, 0, 0)")
           (sqlite-execute db "insert into events values (5, 'agents', 'done', 'job', 's')")
           (sqlite-close db)
           ,@body))))

(ert-deftest claude-agent-usage-by-agent-id ()
  (claude-agent-test--with-db
   (should (equal (claude-agent--usage '(:session "s" :id "x1")) '(2 2000000 8 0 0 2.0 "sonnet")))
   (should (equal (claude-agent--usage '(:session "s")) '(1 10 5 2 8 1e-05 "opus")))
   (should-not (claude-agent--usage '(:session "other")))
   (should (equal (cadr (claude-agent--states '(:session "s"))) '((5 "done" "job"))))))

(ert-deftest claude-agent-first-time-and-subagent-usage ()
  (neomoon-test-with-temp-dir (dir "agent")
    (should (= (claude-agent--first-time (claude-agent-test--transcript dir))
               (float-time (date-to-time "2026-10-20T10:00:00Z")))))
  (claude-agent-test--with-db
   (with-temp-buffer
     (claude-agent--insert-usage '(:kind subagent :session "s" :id "x1"))
     (should (string-match-p "2 messages" (buffer-string)))
     (should-not (string-match-p "done" (buffer-string))))
   (with-temp-buffer
     (claude-agent--insert-usage '(:kind session :session "s"))
     (should (string-match-p "done" (buffer-string))))))

(ert-deftest claude-agent-activity-waits-for-the-transcript ()
  (with-temp-buffer
    (claude-agent--insert-activity '(:transcript "/nonexistent/agent-1.jsonl"))
    (should (string-empty-p (buffer-string)))))

(ert-deftest claude-agent-missing-database-is-one-error ()
  (let ((claude-agent-db "/nonexistent/u.sqlite"))
    (should-error (claude-agent--usage '(:session "s")) :type 'claude-agent-error)))

(ert-deftest claude-agent-buffer-for-worker-and-unknown ()
  (neomoon-test-with-temp-dir (dir "agentw")
    (let* ((claude-agent-workers dir)
           (claude-agent-db "/nonexistent/u.sqlite")
           (claude-follow-dir (expand-file-name "follow" dir)))
        (progn
          (make-directory (expand-file-name "w1" dir))
          (with-temp-file (expand-file-name "w1/result.txt" dir) (insert "ok"))
          (with-temp-file (expand-file-name "ledger.jsonl" dir)
            (insert "{\"name\":\"w1\",\"agent\":\"researcher\",\"model\":\"sonnet\",\"exit\":0,\"ts\":1}\n"))
          (with-current-buffer (claude-agent-show "w1" "claude-worker run")
            (should (equal (buffer-name) "*claude-agent: w1*"))
            (should (string-match-p "State: +done" (buffer-string)))
            (should (string-match-p "result.txt" (buffer-string)))
            (should (string-match-p "All edits: \\*claude-follow\\*" (buffer-string)))
            (kill-buffer))))))

(ert-deftest claude-agent-dashboard-dispatch ()
  (let (called)
    (cl-letf (((symbol-function 'claude-agent-show) (lambda (&rest args) (setq called args))))
      (with-temp-buffer
        (org-mode)
        (insert (claude-dashboard--agent-link "My job" "impl subagent"))
        (goto-char (point-min))
        (org-open-at-point)))
    (should (equal called '("My job" "impl subagent")))))

(provide 'claude-agent-test)
;;; claude-agent-test.el ends here

;;; The cached glob

(defun claude-agent-test--tree ()
  "A temporary projects tree, its directory times well in the past."
  (let ((root (make-temp-file "agent-glob" t)))
    (dolist (file '("p1/a.jsonl" "p1/b.jsonl" "p2/c.jsonl" "p1/a/subagents/agent-x.meta.json"
                    "p2/c/subagents/workflows/w1/journal.jsonl" "p1/.hidden.jsonl"))
      (let ((path (expand-file-name file root)))
        (make-directory (file-name-directory path) t)
        (write-region "{}" nil path nil 'silent)))
    (claude-agent-test--age root)
    root))

(defun claude-agent-test--age (root)
  "Set every directory under ROOT, ROOT included, an hour into the past."
  (let ((old (time-subtract nil 3600)))
    (dolist (dir (cons root (seq-filter #'file-directory-p (directory-files-recursively root "" t))))
      (set-file-times dir old))))

(ert-deftest claude-agent-project-glob-is-shared-within-one-read ()
  (let ((globs 0))
    (cl-letf (((symbol-function 'claude-agent-glob) (lambda (_) (cl-incf globs) (list "/x"))))
      (claude-agent--glob "*/*/subagents")
      (claude-agent--glob "*/*/subagents")
      (should (= globs 2))
      (setq globs 0)
      (let ((claude-agent--shared-globs (make-hash-table :test #'equal)))
        (should (eq (claude-agent--glob "*/*/subagents") (claude-agent--glob "*/*/subagents")))
        (should (= globs 1))))))

(ert-deftest claude-agent-glob-matches-file-expand-wildcards ()
  (let* ((root (claude-agent-test--tree))
         (claude-agent--listings (make-hash-table :test #'equal)))
    (unwind-protect
        (dolist (pattern '("*/*.jsonl" "*/*/subagents" "*/*/subagents/workflows/*"
                           "*/*/subagents/agent-*.meta.json" "p1/a.jsonl" "p9/*" "*/a"))
          ;; Dot files are left out, as the board never wants them
          (should (equal (sort (seq-remove (lambda (f) (string-prefix-p "." (file-name-nondirectory f)))
                                           (file-expand-wildcards (expand-file-name pattern root)))
                               #'string<)
                         (claude-agent-glob (expand-file-name pattern root)))))
      (delete-directory root t))))

;; A wildcard is turned into a regexp once, not on every tick
(ert-deftest claude-agent-glob-converts-each-wildcard-once ()
  (let* ((root (claude-agent-test--tree))
         (claude-agent--listings (make-hash-table :test #'equal))
         (claude-agent--part-regexps (make-hash-table :test #'equal))
         (converted 0))
    (unwind-protect
        (cl-letf* ((convert (symbol-function 'wildcard-to-regexp))
                   ((symbol-function 'wildcard-to-regexp)
                    (lambda (w) (cl-incf converted) (funcall convert w))))
          (let ((first (claude-agent-glob (expand-file-name "*/*/subagents/agent-*.meta.json" root))))
            ;; The two wildcards, not the literal parts
            (should (= converted 2))
            (should first)
            (should (equal (claude-agent-glob (expand-file-name "*/*/subagents/agent-*.meta.json" root))
                           first))
            (should (= converted 2))))
      (delete-directory root t))))

;; A pattern is expanded and split once, its literal directories joined once
(ert-deftest claude-agent-glob-plans-a-pattern-once ()
  (let* ((root (claude-agent-test--tree))
         (claude-agent--glob-plans (make-hash-table :test #'equal))
         (pattern (expand-file-name "*/*/subagents" root))
         (plan (claude-agent--glob-plan pattern)))
    (unwind-protect
        (progn
          (should (equal (car plan) (directory-file-name root)))
          (should (equal (cdr plan) '("*" "*" "subagents")))
          (should (eq plan (claude-agent--glob-plan pattern)))
          (should (claude-agent-glob pattern))
          ;; A pattern with no wildcard keeps its last part for the existence check
          (should (equal (cdr (claude-agent--glob-plan (expand-file-name "p1/a.jsonl" root))) '("a.jsonl"))))
      (delete-directory root t))))

(ert-deftest claude-agent-glob-rereads-a-changed-directory ()
  "A listing is kept while its directory's mtime holds and read again once it moves."
  (let* ((root (claude-agent-test--tree))
         (claude-agent--listings (make-hash-table :test #'equal))
         (pattern (expand-file-name "*/*.jsonl" root)))
    (unwind-protect
        (progn
          (should (= 3 (length (claude-agent-glob pattern))))
          (write-region "{}" nil (expand-file-name "p2/d.jsonl" root) nil 'silent)
          (claude-agent-test--age root)
          ;; Same mtime as at the read: kept, even though a name was added
          (set-file-times (expand-file-name "p2" root) (car (gethash (expand-file-name "p2" root)
                                                                     claude-agent--listings)))
          (should (= 3 (length (claude-agent-glob pattern))))
          (claude-agent-test--age root)
          (set-file-times (expand-file-name "p2" root) (time-subtract nil 60))
          (should (= 4 (length (claude-agent-glob pattern)))))
      (delete-directory root t))))

(ert-deftest claude-agent-glob-does-not-keep-a-fresh-listing ()
  "A directory changed within the settle time is read again on every call."
  (let* ((root (claude-agent-test--tree))
         (claude-agent--listings (make-hash-table :test #'equal)))
    (unwind-protect
        (progn
          (set-file-times (expand-file-name "p1" root))
          (claude-agent-glob (expand-file-name "*/*" root))
          (should-not (gethash (expand-file-name "p1" root) claude-agent--listings))
          (should (gethash root claude-agent--listings)))
      (delete-directory root t))))

(ert-deftest claude-agent-newest-stats-each-file-once ()
  (let* ((root (claude-agent-test--tree))
         (files (claude-agent-glob (expand-file-name "*/*.jsonl" root)))
         (stats 0))
    (unwind-protect
        (progn
          (set-file-times (expand-file-name "p1/b.jsonl" root) (time-add nil 60))
          (advice-add 'file-attributes :before (lambda (&rest _) (cl-incf stats)) '((name . count)))
          (unwind-protect
              (should (equal (expand-file-name "p1/b.jsonl" root) (claude-agent-newest files)))
            (advice-remove 'file-attributes 'count))
          (should (= stats (length files))))
      (delete-directory root t))))

;;; `claude agents' that fails (timeout)

(defvar claude-agent-list-timeout)

(ert-deftest claude-agent-listed-timeout-keeps-previous-listing-and-never-overlaps ()
  "A `claude agents' that hangs is killed at the timeout, never run twice at once,
and the listing of the last good run stays."
  (let* ((bin (make-temp-file "fakeclaude" t))
         (claude-agent--listed-cache (list (cons "w" '(:session "s1"))))
         (claude-agent--listed-time 0) (claude-agent--listing nil)
         (claude-agent-list-timeout 1)
         (process-environment (cons (concat "PATH=" bin ":" (getenv "PATH")) process-environment))
         (exec-path (cons bin exec-path)))
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "claude" bin) (insert "#!/bin/sh\nexec sleep 30\n"))
          (set-file-modes (expand-file-name "claude" bin) #o755)
          (claude-agent--listed "w")
          (let ((first claude-agent--listing))
            (should (process-live-p first))
            (setq claude-agent--listed-time 0)
            (claude-agent--listed "w")
            (should (eq first claude-agent--listing))
            (let ((until (+ (float-time) 8)))
              (while (and (process-live-p first) (< (float-time) until))
                (accept-process-output nil 0.1)))
            (should-not (process-live-p first)))
          (should (equal (claude-agent--listed "w") '(:session "s1"))))
      (delete-directory bin t))))

(ert-deftest claude-agent-listed-error-object-keeps-previous-listing ()
  "The JSON of a failed run, {\"error\": ...}, is no listing: the last one stays."
  (let ((claude-agent--listed-cache (list (cons "w" '(:session "s1")))))
    (with-temp-buffer
      (insert "{\"error\": \"TimeoutExpired: timed out after 15 seconds\"}")
      (should-error (claude-agent--listed-parse)))
    (let ((process (make-process :name "t" :command '("true") :noquery t
                                 :buffer (generate-new-buffer " t") :sentinel #'ignore)))
      (while (process-live-p process) (accept-process-output nil 0.05))
      (with-current-buffer (process-buffer process)
        (insert "{\"error\": \"x\"}"))
      (claude-agent--listed-done process "")
      (should (equal (cdr (assoc "w" claude-agent--listed-cache)) '(:session "s1"))))))

(ert-deftest claude-dashboard-failed-status-sources-are-none ()
  "A status service whose sources failed ({\"error\": ...}) is no sessions and
no services, not a wrong-type-argument."
  (let ((status (json-parse-string
                 "{\"services\": {\"error\": \"x\"}, \"agents\": {\"error\": \"y\"}}")))
    (should-not (claude-dashboard--sessions status))
    (with-temp-buffer
      (cl-letf (((symbol-function 'claude-dashboard--spend) (lambda () nil)))
        (claude-dashboard--status status nil))
      (should (string-search "unreachable" (buffer-string))))))
