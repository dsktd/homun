;;; claude-agent.el --- Everything about one Claude agent in a buffer -*- coding: utf-8; lexical-binding: t -*-

;; `claude-agent-show' opens `*claude-agent: NAME*' (one per agent, reused): header lines, usage
;; from usage-db, recent activity from the transcript, the agent's edits (as in `claude-follow')
;; and a link to `*claude-follow*'.  Read-only everywhere: the database is opened with
;; `query_only', transcripts are parsed as data and never run.  Every failure is one
;; `claude-agent-error', shown in the section that hit it.

(require 'neomoon-paths)
(require 'neomoon-store)(require 'neomoon-clock)
(require 'cl-lib)
(defvar widget-field-list)
(defvar widget-field-new)
(require 'claude)
(require 'neomoon-apps)
(require 'neomoon-button)
(require 'json)
(require 'magit-section)
(require 'seq)
(require 'subr-x)
(require 'neomoon-view)

(define-error 'claude-agent-error "Claude agent")

(defvar claude-agent-projects "~/.claude/projects"
  "Where Claude Code keeps transcripts: <project>/<session>.jsonl and
<session>/subagents/.")

(defvar claude-agent-db (neomoon-service-file "usage-db/usage.sqlite")
  "The usage database (`messages', `message_costs', `agent_runs', `events').")

(defvar claude-agent-workers (neomoon-service-file "workers")
  "The claude-worker directory: <name>/ files and ledger.jsonl.")

(defvar claude-agent-tail-bytes 200000
  "How much of the end of a transcript is read.")

(defvar claude-agent-interval 10
  "Seconds between refreshes of a visible buffer whose agent is running.")

(defvar-local claude-agent--args nil "The (NAME INFO) this buffer shows.")
(defvar-local claude-agent--timer nil)
(defvar-local claude-agent--running nil "Whether the agent was running at the last draw.")
(defvar-local claude-agent--transcript nil)

;;; Finding the agent

(defvar claude-agent--listings (make-hash-table :test #'equal)
  "Directory to (MTIME . ENTRIES), ENTRIES being (PATH . DIRECTORYP) for its names
that do not start with a dot.  A directory's names change only with its mtime,
so a listing is reused exactly while the directory's mtime is the one it was
read at.  A listing read less than `claude-agent--listing-settle' seconds after
that mtime is not kept: on a filesystem with coarse times, a name added in the
same tick would not move the mtime.")

(defconst claude-agent--listing-settle 2
  "Seconds a directory's mtime must lie in the past before its listing is cached.")

(defun claude-agent--listing (dir)
  "The entries (PATH . DIRECTORYP) of DIR, or nil when it is not a directory.
One stat per call; DIR is read again only when its mtime changed."
  (when-let* ((dir (directory-file-name dir))
              ;; "DIR/." follows a symlinked DIR to the directory itself
              (attributes (file-attributes (concat dir "/.")))
              (mtime (file-attribute-modification-time attributes)))
    (let ((hit (gethash dir claude-agent--listings)))
      (if (equal (car hit) mtime)
          (cdr hit)
        (let ((entries (mapcar (lambda (entry)
                                 (let ((type (file-attribute-type (cdr entry))))
                                   (cons (car entry)
                                         (or (eq type t)
                                             (and (stringp type) (file-directory-p (car entry)))))))
                               (directory-files-and-attributes dir t "\\`[^.]" t))))
          (if (< (- (float-time) (float-time mtime)) claude-agent--listing-settle)
              (remhash dir claude-agent--listings)
            (puthash dir (cons mtime entries) claude-agent--listings))
          entries)))))

(defvar claude-agent--part-regexps (make-hash-table :test #'equal)
  "A wildcard part of a glob -> its regexp, without the leading \\=\\`.")

(defun claude-agent--part-regexp (part)
  "The regexp matching the whole name PART, a wildcard, from where a match starts."
  (or (gethash part claude-agent--part-regexps)
      (puthash part (string-remove-prefix "\\`" (wildcard-to-regexp part))
               claude-agent--part-regexps)))

(defvar claude-agent--glob-plans (make-hash-table :test #'equal)
  "A glob pattern -> (START . PARTS): the literal directory it begins with and the
parts after it, so a repeated glob does not expand and split the pattern again.")

(defun claude-agent--glob-plan (pattern)
  "(START . PARTS) of PATTERN: START is its leading literal directories."
  (or (gethash pattern claude-agent--glob-plans)
      (let ((parts (split-string (string-remove-prefix "/" (expand-file-name pattern)) "/" t))
            (start ""))
        (while (and (cdr parts) (not (string-match-p "[*?[]" (car parts))))
          (setq start (concat start "/" (pop parts))))
        (when (> (hash-table-count claude-agent--glob-plans) 512)
          (clrhash claude-agent--glob-plans))
        (puthash pattern (cons (if (equal start "") "/" start) parts) claude-agent--glob-plans))))

(defun claude-agent-glob (pattern)
  "The paths matching PATTERN, an absolute file name whose parts may hold
wildcards.
Like `file-expand-wildcards' (no dot files), but each directory on the way is
listed again only when its mtime changed: an unchanged tree costs one stat per
directory."
  (let* ((plan (claude-agent--glob-plan pattern))
         (parts (cdr plan))
         (paths (list (car plan))))
    (while parts
      (let* ((part (pop parts))
             (last (null parts)))
        (setq paths
              (if (string-match-p "[*?[]" part)
                  (seq-mapcat (lambda (dir)
                                ;; The name starts after DIR's slash: matched in place,
                                ;; no substring per entry
                                (let ((start (length (file-name-as-directory dir)))
                                      (regexp (claude-agent--part-regexp part)))
                                  (seq-keep (lambda (entry)
                                              (and (or last (cdr entry))
                                                   (eql (string-match-p regexp (car entry) start) start)
                                                   (car entry)))
                                            (claude-agent--listing dir))))
                              paths)
                ;; A literal part lists nothing: the next listing finds out whether a
                ;; directory is there, a last part costs one stat
                (seq-keep (lambda (dir)
                            (let ((path (expand-file-name part dir)))
                              (and (or (not last) (file-exists-p path)) path)))
                          paths)))))
    (sort paths #'string<)))

(defvar claude-agent--shared-globs nil "A hash table while a read shares its globs.")

(defun claude-agent--glob (pattern)
  (with-memoization (gethash pattern (or claude-agent--shared-globs (make-hash-table :test #'equal)))
    (claude-agent-glob (expand-file-name pattern claude-agent-projects))))

(defun claude-agent-newest (files)
  "The most recently modified of FILES, each stat once, or nil."
  (let (best best-time)
    (dolist (file files)
      (when-let* ((time (file-attribute-modification-time (file-attributes file))))
        (when (or (null best) (time-less-p best-time time))
          (setq best file best-time time))))
    best))

(defun claude-agent--parse () (json-parse-buffer :object-type 'alist :array-type 'list))

(defun claude-agent--json-file (file)
  "FILE parsed as one JSON object (alist), or nil.  Shared with later calls: do not
alter it.  The board asks for every agent's meta file at each redraw."
  (ignore-errors (neomoon-store-file file #'claude-agent--parse)))

(defun claude-agent--session-transcript (session)
  (car (claude-agent--glob (concat "*/" session ".jsonl"))))

(defun claude-agent--subagent (name)
  "The newest subagent whose description or id is NAME, as a plist, or nil."
  (let (best)
    (dolist (meta (claude-agent--glob "*/*/subagents/agent-*.meta.json"))
      (let* ((info (claude-agent--json-file meta))
             (transcript (concat (file-name-sans-extension (file-name-sans-extension meta)) ".jsonl"))
             (id (string-remove-prefix "agent-" (file-name-base transcript))))
        (when (and info (or (equal (alist-get 'description info) name) (equal id name)))
          (let ((time (file-attribute-modification-time (file-attributes transcript))))
            (when (or (null best) (time-less-p (plist-get best :mtime) time))
              (setq best (list :mtime time :id id :transcript transcript
                               :session (file-name-nondirectory
                                         (directory-file-name
                                          (file-name-directory (directory-file-name (file-name-directory meta)))))
                               :type (alist-get 'agentType info) :model (alist-get 'model info)
                               :description (alist-get 'description info)
                               :state (if (eq (alist-get 'finished info) t) "done" "busy"))))))))
    best))

(defvar claude-agent-list-timeout 20
  "Seconds `claude agents' may run before it is killed; it never runs twice at once
and not more often than every 15 s.")
(defvar claude-agent--listed-cache nil "Alist of NAME-or-id to plist, from the last `claude agents' run.")
(defvar claude-agent--listed-time 0 "When `claude-agent--listed-cache' was last filled.")
(defvar claude-agent--listing nil "The `claude agents' process while one runs.")

(defun claude-agent--listed-parse ()
  "Parse the JSON in the current buffer into the alist stored in
`claude-agent--listed-cache'."
  (goto-char (point-min))
  (let ((listing (json-parse-buffer :object-type 'alist :array-type 'list))
        cache)
    ;; a failed run is {"error": ...}, an object (alist, its first key a symbol): not a listing
    (when (and listing (symbolp (caar listing)))
      (signal 'wrong-type-argument (list 'claude-agents-listing listing)))
    (dolist (found listing)
      (let ((entry (list :session (alist-get 'sessionId found) :cwd (alist-get 'cwd found)
                         :state (alist-get 'state found) :description (alist-get 'name found)
                         :started (and (alist-get 'startedAt found)
                                       (/ (alist-get 'startedAt found) 1000)))))
        (dolist (key (list (alist-get 'name found) (alist-get 'id found)))
          (when key (push (cons key entry) cache)))))
    cache))

(defun claude-agent--listed-done (process _event)
  "Sentinel of `claude agents': store the result and redraw the agent buffers."
  (unless (process-live-p process)
    (let ((buffer (process-buffer process)))
      (setq claude-agent--listing nil claude-agent--listed-time (float-time))
      (when (and (buffer-live-p buffer) (zerop (process-exit-status process)))
        ;; a listing that does not parse keeps the previous one
        (setq claude-agent--listed-cache
              (or (ignore-errors (with-current-buffer buffer (claude-agent--listed-parse)))
                  claude-agent--listed-cache))
        (dolist (b (buffer-list))
          (with-current-buffer b
            (when (derived-mode-p 'claude-agent-mode)
              (neomoon-sched-guard 'claude-agent--draw (claude-agent--draw))))))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(defun claude-agent--listed (name)
  "The entry of `claude agents --json --all' called or with id NAME, as a plist, or
nil.
Answers from the last run and starts a new one in the background (up to 20 s);
the sentinel redraws the agent buffers when it is done."
  (unless (or (process-live-p claude-agent--listing)
              (< (- (float-time) claude-agent--listed-time) 15))
    (if (not (executable-find "claude"))
        ;; no CLI in this container: the usage-db import's agents.json, unknown when over 2 min old
        (let* ((file (neomoon-service-file "manager/agents.json"))
               (mtime (file-attribute-modification-time (file-attributes file))))
          (setq claude-agent--listed-time (float-time))
          (setq claude-agent--listed-cache
                (when (and mtime (< (float-time (time-since mtime)) 120))
                  (let ((store (neomoon-store-open 'json file #'claude-agent--listed-parse)))
                    (neomoon-store-poll store)
                    (or (neomoon-store-value store) claude-agent--listed-cache)))))
    (ignore-errors
      (setq claude-agent--listing
            (make-process :name "claude-agents" :noquery t
                          :command (list "timeout" (number-to-string claude-agent-list-timeout)
                                         "claude" "agents" "--json" "--all")
                          :buffer (generate-new-buffer " *claude agents*" t)
                          :sentinel #'claude-agent--listed-done)))))
  (cdr (assoc name claude-agent--listed-cache)))

(defun claude-agent--worker-row (name)
  "The last ledger row of the worker NAME, or nil."
  (let ((store (neomoon-store-open 'lines (expand-file-name "ledger.jsonl" claude-agent-workers)
                                   #'claude-agent--ledger-row)))
    (neomoon-store-poll store)
    (cl-find name (neomoon-store-records store) :from-end t
             :key (lambda (r) (alist-get 'name r)) :test #'equal)))

(defun claude-agent--ledger-row (line)
  "The ledger row of LINE, or nil when it is not JSON (a row is an object)."
  (condition-case nil (json-parse-string line :object-type 'alist)
    ((json-parse-error json-end-of-file) nil)))

(defun claude-agent--resolve (name info)
  "A plist describing the agent NAME whose dashboard INFO is the text in
parentheses."
  (let ((info (or info "")))
    (cond
     ((string-prefix-p "claude-worker" info)
      (let ((row (claude-agent--worker-row name)))
        (list :kind 'worker :name name :row row
              :state (cond ((null row) "unknown") ((null (alist-get 'exit row)) "busy")
                           ((eql (alist-get 'exit row) 0) "done") (t "failed"))
              :model (alist-get 'model row) :type (alist-get 'agent row)
              :started (alist-get 'ts row))))
     ((equal name claude-agent-name)
      (let ((session (claude-main-session-id)))
        (list :kind 'session :name name :session session :state (car (split-string info))
              :transcript (and session (claude-agent--session-transcript session)))))
     ((string-match-p "subagent" info)
      (let ((sub (claude-agent--subagent name)))
        (append (list :kind 'subagent :name name) sub)))
     (t
      (let ((listed (claude-agent--listed name)))
        (append (list :kind 'session :name name :state (car (split-string info)))
                listed
                (and (plist-get listed :session)
                     (list :transcript (claude-agent--session-transcript (plist-get listed :session))))))))))

(defun claude-agent--json-line ()
  "The current line parsed as JSON (alists, lists), or nil when it is not JSON."
  (condition-case nil
      (json-parse-string (buffer-substring (point) (line-end-position))
                         :object-type 'alist :array-type 'list)
    ((json-parse-error json-end-of-file) nil)))

(defvar claude-agent--first-times (make-hash-table :test #'equal)
  "Transcript file to its first timestamp: a transcript only grows, so one found
stays.")

(defvar claude-agent--first-misses (make-hash-table :test #'equal)
  "Transcript file to the size at which it had no timestamp yet.")

(defun claude-agent--first-time (file)
  "Epoch seconds of the first parseable entry with a timestamp in transcript FILE,
or nil.  A file with none is looked at again only once it grew."
  (or (gethash file claude-agent--first-times)
      (when-let* ((size (file-attribute-size (file-attributes file)))
                  ((not (eql size (gethash file claude-agent--first-misses)))))
        (if-let* ((time (ignore-errors
                          (with-temp-buffer
                            (let ((coding-system-for-read 'utf-8))
                              (insert-file-contents file nil 0 20000))
                            (catch 'found
                              (while (not (eobp))
                                (let* ((rec (claude-agent--json-line))
                                       (ts (and (listp rec) (alist-get 'timestamp rec))))
                                  (when (stringp ts)
                                    (throw 'found (float-time (date-to-time ts)))))
                                (forward-line 1)))))))
            (puthash file time claude-agent--first-times)
          (puthash file size claude-agent--first-misses)
          nil))))

(defun claude-agent--running-p (agent)
  (not (member (plist-get agent :state) '("done" "failed" "stopped" "unknown"))))

;;; Usage

(defun claude-agent--select (sql &rest values)
  "Rows of SQL with VALUES bound, from the usage database opened read-only."
  (unless (and (fboundp 'sqlite-available-p) (sqlite-available-p))
    (signal 'claude-agent-error '("this Emacs has no SQLite")))
  (let ((file (expand-file-name claude-agent-db)))
    (unless (file-readable-p file) (signal 'claude-agent-error (list (format "no database %s" file))))
    (condition-case err
        (let ((db (sqlite-open file)))
          (unwind-protect
              (progn (sqlite-execute db "pragma query_only = 1")
                     (sqlite-select db sql values))
            (sqlite-close db)))
      (sqlite-error (signal 'claude-agent-error (list (format "database: %s" (cdr err))))))))

(defun claude-agent--where (agent)
  "SQL condition and values selecting AGENT's rows in `messages'."
  (if (plist-get agent :id)
      (list "session_id = ? and agent_id = ?" (plist-get agent :session) (plist-get agent :id))
    (list "session_id = ? and agent_id is null" (plist-get agent :session))))

(defun claude-agent--usage (agent)
  "(MESSAGES INPUT OUTPUT CACHE-WRITE CACHE-READ COST MODEL) for AGENT, or nil
without messages."
  (let* ((w (claude-agent--where agent))
         (row (car (apply #'claude-agent--select
                          (concat "select count(*), sum(input_tokens), sum(output_tokens),"
                                  " sum(cache_creation_input_tokens), sum(cache_read_input_tokens),"
                                  " sum(cost_usd), (select model from messages where " (car w)
                                  " order by ts desc limit 1) from message_costs where " (car w))
                          (append (cdr w) (cdr w))))))
    (and row (> (car row) 0) row)))

(defun claude-agent--states (agent)
  "(RUNS EVENTS) of the session of AGENT: `agent_runs' rows and the newest
`events'."
  (let ((s (plist-get agent :session)))
    (list (claude-agent--select "select name, kind, state, started_at, last_seen from agent_runs where session_id = ?" s)
          (claude-agent--select "select ts, kind, detail from events where session_id = ? order by ts desc limit 10" s))))

;;; Transcript

(defun claude-agent--target (input)
  "A short target for a tool call with the INPUT alist."
  (let ((value (or (alist-get 'file_path input) (alist-get 'path input) (alist-get 'pattern input)
                   (alist-get 'url input) (alist-get 'command input) (alist-get 'description input))))
    (and (stringp value) (truncate-string-to-width (car (split-string value "\n")) 60 nil nil "..."))))

(defun claude-agent--tail (file)
  "(:tools ((TIME NAME TARGET) ...) :text STRING) from the end of the transcript
FILE.
Tools are newest first, at most 15.  Malformed lines are skipped."
  (let (tools text)
    (with-temp-buffer
      (let* ((size (file-attribute-size (file-attributes file)))
             (start (max 0 (- size claude-agent-tail-bytes))))
        (insert-file-contents file nil start size)
        (when (> start 0) (forward-line 1)))
      (while (not (eobp))
        (let* ((rec (claude-agent--json-line))
               (message (and (listp rec) (alist-get 'message rec)))
               (content (and (listp message) (equal (alist-get 'type rec) "assistant")
                             (alist-get 'content message))))
          (when (listp content)
            (dolist (item content)
              (when (listp item)
                (pcase (alist-get 'type item)
                  ("tool_use" (push (list (alist-get 'timestamp rec) (alist-get 'name item)
                                          (and (listp (alist-get 'input item))
                                               (claude-agent--target (alist-get 'input item))))
                                    tools))
                  ("text" (when (stringp (alist-get 'text item))
                            (setq text (alist-get 'text item)))))))))
        (forward-line 1)))
    (list :tools (seq-take tools 15) :text text)))

;;; Drawing

(defun claude-agent--time (ts)
  "TS (epoch seconds or ISO string) as local `MM-DD HH:MM:SS'."
  (condition-case nil
      (format-time-string "%m-%d %H:%M:%S" (if (numberp ts) ts (date-to-time ts)))
    (error "?")))

(defun claude-agent-model-short (model)
  "MODEL, a model id, terse: \"claude-opus-5-5-20260101\" reads \"opus 5.5\".
The full id is the help-echo of the result; nil and \"\" give \"\"."
  (if (or (null model) (equal model ""))
      ""
    (let* ((id (format "%s" model))
           (id (string-remove-prefix "claude-" id))
           (id (replace-regexp-in-string "-[0-9]\\{8\\}\\'" "" id))
           (id (replace-regexp-in-string "-latest\\'" "" id))
           (short (if (string-match "\\`\\([a-z]+\\)-\\([0-9]+\\)-\\([0-9]+\\)\\'" id)
                      (format "%s %s.%s" (match-string 1 id) (match-string 2 id) (match-string 3 id))
                    (replace-regexp-in-string "-" " " id))))
      (propertize short 'help-echo (format "%s" model)))))

(defun claude-agent--line (label value)
  (when value
    (insert (propertize (format "%-9s" (concat label ":")) 'font-lock-face 'magit-section-heading)
            (format "%s" value) "\n")))

(defun claude-agent--note (text)
  (insert (propertize (concat text "\n") 'font-lock-face 'shadow)))

(defun claude-agent--insert-header (agent)
  (magit-insert-section (claude-agent-header)
    (claude-agent--line (if (eq (plist-get agent :kind) 'worker) "Worker" "Agent")
                        (concat (plist-get agent :name)
                                (and (plist-get agent :type) (format " (%s)" (plist-get agent :type)))))
    (claude-agent--line "Id" (or (plist-get agent :id)
                                 (and (eq (plist-get agent :kind) 'session) "main agent of the session")))
    (claude-agent--line "State" (plist-get agent :state))
    (claude-agent--line "Model" (let ((m (plist-get agent :model))) (and m (claude-agent-model-short m))))
    (when-let* ((started (plist-get agent :started)))
      (claude-agent--line "Started"
                          (format "%s (%s ago)" (claude-agent--time started)
                                  (format-seconds "%hh %mm" (max 0 (- (float-time) started))))))
    (claude-agent--line "Session" (plist-get agent :session))
    (claude-agent--line "Cwd" (and (plist-get agent :cwd) (abbreviate-file-name (plist-get agent :cwd))))
    (claude-agent--line "About" (plist-get agent :description))
    (unless (or (plist-get agent :id) (plist-get agent :session) (eq (plist-get agent :kind) 'worker))
      (claude-agent--note "No session or transcript found for this agent."))
    (insert "\n")))

(defun claude-agent--insert-usage (agent)
  (when (plist-get agent :session)
    (let ((usage (claude-agent--usage agent))
          (states (unless (eq (plist-get agent :kind) 'subagent) (claude-agent--states agent))))
      (when (or usage (car states) (cadr states))
        (magit-insert-section (claude-agent-usage)
          (magit-insert-heading "Usage")
          (when usage
            (pcase-let ((`(,n ,in ,out ,write ,read ,cost ,model) usage))
              (let ((all (+ (or in 0) (or write 0) (or read 0))))
                (insert (format "  %d messages  in %d  out %d  cache write %d  read %d  (%.0f%% hits)  $%.2f%s\n"
                                n (or in 0) (or out 0) (or write 0) (or read 0)
                                (if (> all 0) (* 100.0 (/ (or read 0) (float all))) 0)
                                (or cost 0) (if model (concat "  " model) ""))))))
          (dolist (run (car states))
            (insert (format "  run: %s  %s  %s  started %s  seen %s\n" (nth 0 run) (nth 1 run) (nth 2 run)
                            (claude-agent--time (nth 3 run)) (claude-agent--time (nth 4 run)))))
          (dolist (event (cadr states))
            (insert (format "  %s  %s  %s\n" (claude-agent--time (nth 0 event)) (nth 1 event) (nth 2 event))))
          (insert "\n"))))))

(defun claude-agent--insert-activity (agent)
  "The last tool calls and text of AGENT's transcript; nothing before the file
exists."
  (when-let* ((file (plist-get agent :transcript))
              ((file-readable-p file)))
    (let ((tail (claude-agent--tail file)))
      (when (or (plist-get tail :tools) (plist-get tail :text))
        (magit-insert-section (claude-agent-activity)
          (magit-insert-heading "Activity")
          (dolist (tool (plist-get tail :tools))
            (insert "  " (propertize (claude-agent--time (nth 0 tool)) 'font-lock-face 'shadow)
                    "  " (nth 1 tool) (if (nth 2 tool) (concat "  " (nth 2 tool)) "") "\n"))
          (when-let* ((text (plist-get tail :text)))
            (insert (propertize "\n  Latest progress: " 'font-lock-face 'magit-section-heading)
                    (truncate-string-to-width (replace-regexp-in-string "\n" " " text) 400 nil nil "...")
                    "\n"))
          (insert "\n"))))))

(defun claude-agent--insert-worker (agent)
  (let* ((name (plist-get agent :name))
         (dir (expand-file-name name claude-agent-workers)))
    (magit-insert-section (claude-agent-worker)
      (magit-insert-heading "Worker")
      (dolist (cell (plist-get agent :row))
        (insert (format "  %-11s %s\n" (car cell) (cdr cell))))
      (unless (plist-get agent :row) (claude-agent--note "  No ledger row."))
      (dolist (file (and (file-directory-p dir) (directory-files dir t "\\`[^.]" t)))
        (magit-insert-section (claude-agent-file file)
          (insert (format "  %-12s %d bytes\n" (file-name-nondirectory file)
                          (file-attribute-size (file-attributes file))))))
      (insert "\n"))))

(defun claude-agent--insert-edits (agent)
  "Insert what apps add at `agent-edits' (the Edits section) for AGENT."
  (neomoon-apps-run 'agent-edits agent))

(defmacro claude-agent--section (&rest body)
  "Run BODY; a `claude-agent-error' becomes a note instead."
  `(condition-case err (progn ,@body)
     (claude-agent-error (claude-agent--note (format "  %s" (error-message-string err))))))

(defun claude-agent--draw ()
  "Redraw the current buffer from `claude-agent--args'."
  (let* ((agent (apply #'claude-agent--resolve claude-agent--args))
         (agent (if (or (plist-get agent :started) (not (plist-get agent :transcript)))
                    agent
                  (plist-put agent :started (claude-agent--first-time (plist-get agent :transcript)))))
         (section (magit-current-section))
         (position (and section (magit-section-get-relative-position section)))
         (inhibit-read-only t))
    (erase-buffer)
    (magit-insert-section (claude-agent-root)
      (claude-agent--insert-header agent)
      (if (eq (plist-get agent :kind) 'worker)
          (claude-agent--insert-worker agent)
        (claude-agent--section (claude-agent--insert-usage agent))
        (claude-agent--section (claude-agent--insert-activity agent)))
      (claude-agent--insert-edits agent))
    (goto-char (point-min))
    (when section (apply #'magit-section-goto-successor section position))
    (setq-local claude-agent--running (claude-agent--running-p agent)
                claude-agent--transcript (plist-get agent :transcript))))

;;; Commands

(defun claude-agent-refresh ()
  "Read everything again and redraw."
  (interactive)
  (claude-agent--draw))

(defun claude-agent-visit ()
  "Open what is at point: `*claude-follow*', a worker file, or as in
`claude-follow'."
  (interactive)
  (let ((section (magit-current-section)))
    (pcase (and section (oref section type))
      ('claude-agent-file (pop-to-buffer (find-file-noselect (oref section value))))
      (_ (neomoon-apps-run 'agent-visit (and section (oref section type)))))))

(defun claude-agent-transcript ()
  "Open the transcript read-only."
  (interactive)
  (if (and claude-agent--transcript (file-readable-p claude-agent--transcript))
      (pop-to-buffer (let ((buffer (find-file-noselect claude-agent--transcript)))
                       (with-current-buffer buffer (read-only-mode 1))
                       buffer))
    (user-error "No transcript for this agent")))

(defvar claude-agent-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map magit-section-mode-map)
    (neomoon-bind-common map #'claude-agent-refresh)
    (define-key map (kbd "t") #'claude-agent-transcript)
    (define-key map (kbd "RET") #'claude-agent-visit)
    (pcase-dolist (`(,key . ,command) (neomoon-apps-data 'agent-keys))
      (define-key map (kbd key) command))
    map))

(define-derived-mode claude-agent-mode magit-section-mode "Claude-Agent"
  "Everything about one Claude agent: usage, activity and edits."
  (setq header-line-format (claude-header "Agent" "RET visit | TAB fold | gr refresh | q quit")))

(declare-function evil-define-key* "evil-core")
(with-eval-after-load 'evil
  (evil-define-key* '(normal motion) claude-agent-mode-map
    (kbd "RET") #'claude-agent-visit)
  (neomoon-bind-sections claude-agent-mode-map)
  (neomoon-apps-run 'agent-folds claude-agent-mode-map)
  (neomoon-bind-leader
   'claude-agent-mode 'claude-agent-mode-map
   (cons '("t" . claude-agent-transcript) (neomoon-apps-data 'agent-keys))))

(defun claude-agent--tick (buffer)
  "Redraw BUFFER when it is visible and its agent runs."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (and claude-agent--running (get-buffer-window buffer t))
        (claude-agent--draw)))))

(defun claude-agent--start-timer ()
  "Refresh this buffer every `claude-agent-interval' seconds until it is killed."
  (unless claude-agent--timer
    (let ((timer (run-at-time claude-agent-interval claude-agent-interval
                              #'claude-agent--tick (current-buffer))))
      (setq claude-agent--timer timer)
      (add-hook 'kill-buffer-hook (lambda () (cancel-timer timer)) nil t))))

;;;###autoload
(defun claude-agent-show (name info)
  "Open the buffer about the agent NAME; INFO is the text in parentheses on its
dashboard line."
  (let ((buffer (get-buffer-create (format "*claude-agent: %s*" name))))
    (with-current-buffer buffer
      (unless (derived-mode-p 'claude-agent-mode) (claude-agent-mode))
      (setq claude-agent--args (list name info))
      (claude-agent--draw)
      (unless noninteractive (claude-agent--start-timer)))
    (if noninteractive (set-buffer buffer) (pop-to-buffer buffer))
    buffer))

;;; The background tasks of the main session
;; `claude-agent-tasks': one row per shell command or agent the Manager's session
;; left running in the background (read from its transcript by
;; `claude-tasks--background'), with a stop button.  Stop is a request: it appends
;; the `tasks-stop' line to the scheduler events and the Manager acts on it.

(declare-function claude-tasks--background "claude-tasks")
(declare-function claude-tasks--stop "claude-tasks")
(declare-function claude-compose--main-file "claude-compose")

(defconst claude-agent-tasks-buffer-name "*claude-agent: tasks*")

(defvar-local claude-agent-tasks--finished nil
  "Non-nil when the buffer also lists the tasks that are over.")

(defconst claude-agent-tasks--faces
  '((running . widgetry-status-pending) (done . widgetry-status-done)
    (failed . widgetry-status-failed) (stopped . widgetry-status-stopped))
  "The face of the state dot for each status.")

(defun claude-agent-tasks--list ()
  "The tasks to show, newest first: the running ones, with the rest when asked."
  (require 'claude-tasks)
  (require 'claude-compose)
  (nreverse
   (seq-filter (lambda (task)
                 (or claude-agent-tasks--finished (eq (plist-get task :status) 'running)))
               (claude-tasks--background (claude-compose--main-file)))))

(defun claude-agent-tasks--draw ()
  "Draw the task rows of the current buffer again."
  (let ((inhibit-read-only t)
        (tasks (claude-agent-tasks--list)))
    (neomoon-view-call-keeping-point
     (lambda () (claude-agent-tasks--insert tasks)))))

(defun claude-agent-tasks--insert (tasks)
  "Insert the rows of TASKS into the erased buffer."
  (let ((neomoon-view-id-function #'neomoon-view-line-text-id))
    (erase-buffer)
    (setq widget-field-list nil widget-field-new nil)
    (if (null tasks)
        (insert (propertize (if claude-agent-tasks--finished
                                "No background tasks in this session.\n"
                              "Nothing runs in the background.  f lists what is over.\n")
                            'face 'shadow))
      (dolist (task tasks)
        (let ((status (plist-get task :status))
              (start (point)))
          (insert (propertize "● " 'face (alist-get status claude-agent-tasks--faces)
                              'help-echo (symbol-name status))
                  (propertize (format "%-6s" (plist-get task :kind)) 'face 'shadow)
                  (format "%-50s " (truncate-string-to-width
                                    (format "%s" (plist-get task :desc)) 50 nil nil t))
                  (propertize (format "%-8s"
                                      (if-let* ((started (plist-get task :started)))
                                          (neomoon-stage-age
                                           (- (or (plist-get task :ended) (float-time)) started))
                                        ""))
                              'face 'shadow))
          (if (eq status 'running)
              (neomoon-button-insert "Stop" 'danger (lambda () (claude-tasks--stop task))
                                   :confirm 'hold :help "Hold to ask for this task to be stopped")
            (insert (propertize (symbol-name status) 'face 'shadow)))
          (insert "\n")
          (put-text-property start (point) 'claude-agent-task task))))
    (widget-setup)))

(defun claude-agent-tasks-refresh ()
  "Read the tasks again."
  (interactive)
  (claude-agent-tasks--draw))

(defun claude-agent-tasks-toggle-finished ()
  "Show or hide the tasks that are over."
  (interactive)
  (setq claude-agent-tasks--finished (not claude-agent-tasks--finished))
  (claude-agent-tasks--draw))

(defun claude-agent-tasks-open ()
  "Open the transcript of the agent at point; a shell command shows its command."
  (interactive)
  (let ((task (or (get-text-property (point) 'claude-agent-task)
                  (user-error "No task here"))))
    (if (eq (plist-get task :kind) 'agent)
        (let ((file (expand-file-name
                     (format "%s/subagents/agent-%s.jsonl" (plist-get task :session)
                             (plist-get task :id))
                     (file-name-directory (claude-compose--main-file)))))
          (if (and (file-readable-p file) (fboundp 'claude-transcript-open))
              (claude-transcript-open file)
            (user-error "No transcript for %s" (plist-get task :id))))
      (message "%s" (or (plist-get task :command) (plist-get task :desc))))))

(defvar claude-agent-tasks-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map special-mode-map)
    (define-key map (kbd "g") #'claude-agent-tasks-refresh)
    (define-key map (kbd "f") #'claude-agent-tasks-toggle-finished)
    (define-key map (kbd "RET") #'claude-agent-tasks-open)
    map))

(define-derived-mode claude-agent-tasks-mode special-mode "Claude-Tasks"
  "Background tasks of the main session.  RET open, f finished, g refresh; hold
stop to ask."
  (setq-local revert-buffer-function (lambda (&rest _) (claude-agent-tasks--draw)))
  (setq header-line-format (claude-header "Agent tasks" "RET open | f finished | gr refresh | q quit"))
  (widgetry-mode 1))

(defun claude-agent-tasks--tick (buffer)
  "Redraw BUFFER while it is visible."
  (when (and (buffer-live-p buffer) (get-buffer-window buffer t))
    (with-current-buffer buffer (claude-agent-tasks--draw))))

;;;###autoload
(defun claude-agent-tasks ()
  "List what the main session runs in the background, each with a stop button."
  (interactive)
  (let ((buffer (get-buffer-create claude-agent-tasks-buffer-name)))
    (with-current-buffer buffer
      (unless (derived-mode-p 'claude-agent-tasks-mode)
        (claude-agent-tasks-mode)
        (unless noninteractive
          (let ((timer (run-at-time claude-agent-interval claude-agent-interval
                                    #'claude-agent-tasks--tick buffer)))
            (add-hook 'kill-buffer-hook (lambda () (cancel-timer timer)) nil t))))
      (claude-agent-tasks--draw))
    (if noninteractive (set-buffer buffer) (pop-to-buffer buffer))
    buffer))

;;; Headless streams

(defun claude-agent-stream-send (dir message &optional done)
  "Write MESSAGE (an alist, one stream-json object) to the `in' FIFO of the
headless stream DIR.
Give up after 5 s (no broker reading); call DONE with nil, or the error text,
when it ends."
  (let* ((out (generate-new-buffer " *claude-stream-send*" t))
         (process (make-process
                   :name "claude-stream-send" :buffer out :noquery t :connection-type 'pipe
                   :coding 'utf-8-unix
                   :command (list "timeout" "5" "sh" "-c" "cat >\"$1\"" "send"
                                  (expand-file-name "in" dir))
                   :sentinel
                   (lambda (proc _event)
                     (unless (process-live-p proc)
                       (let ((status (process-exit-status proc))
                             (text (with-current-buffer out (string-trim (buffer-string)))))
                         (kill-buffer out)
                         (when done
                           (funcall done (unless (eql status 0)
                                           (if (string-empty-p text)
                                               (format "the stream is not reading (exit %s)" status)
                                             text))))))))))
    (process-send-string process (concat (json-serialize message) "\n"))
    (process-send-eof process)
    process))

(defun claude-agent-stream-user-turn (text)
  "The stream-json user turn carrying TEXT."
  `((type . "user") (message . ((role . "user") (content . [((type . "text") (text . ,text))])))))

(provide 'claude-agent)

;;; claude-agent.el ends here
