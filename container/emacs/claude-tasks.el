;;; claude-tasks.el --- Readers of running subagents, jobs and workers -*- coding: utf-8; lexical-binding: t -*-

;; The disk readers behind `claude-board' (the one list of running work):
;; subagents from the meta files under ~/.claude/projects (sessions touched in
;; the last two days), jobs, watch runs and claude-worker calls.  Disk only;
;; no model is involved.  `claude-tasks--stop' sends a `tasks-stop' request
;; to the manager on the bus; it acts on it, nothing is killed here.

(declare-function claude-bus-send "claude-bus")
(require 'neomoon-paths)
(require 'neomoon-sched)
(require 'neomoon-store)
(require 'neomoon-compat)
(require 'neomoon-backend)
(require 'claude)
(require 'claude-agent)
(require 'json)
(require 'seq)
(require 'subr-x)
(require 'neomoon-data)
(require 'neomoon-board-tree)

(defvar claude-tasks-session-days 2
  "Only sessions modified within this many days are read.")
(defvar claude-tasks-jobs-dir (neomoon-service-file "jobs/running/")
  "Where `claude-job' entries are.")
(defvar claude-tasks-watch-dir (neomoon-service-file "watch/runs/")
  "Where `homun watch' run records are.")
(defvar claude-tasks-ledger (neomoon-service-file "workers/ledger.jsonl")
  "The claude-worker ledger.")

;;; Reading

(defun claude-tasks--secs (time)
  "Return TIME, a time value, as epoch seconds."
  (float-time time))

;; A subagent that hands its report back ends its transcript on a tool result
;; marked `toolEndsTurn' (or an `end_turn' message); the meta file only says
;; `finished' later, if at all, and a write to the file (a restore, a copy) must
;; not bring a finished agent back to life.  A resumed agent appends after the
;; marker, so the last message record decides.

(defvar claude-tasks--ended (make-hash-table :test #'equal)
  "Transcript FILE -> ((SIZE . MTIME) ENDED . OFFSET), read again only when it
changed.  OFFSET is the start of the first line not yet whole when it was read.")

(defconst claude-tasks--message-regexp "\"type\":\"\\(?:user\\|assistant\\)\""
  "What a transcript line has to contain to be a user or assistant message.")

(defconst claude-tasks--end-regexp "\"toolEndsTurn\":true\\|\"stop_reason\":\"end_turn\""
  "What a message line has to contain to end its turn.")

(defvar claude-tasks-ended-bytes 65536
  "Bytes read from the end of a transcript to find its last message.")

(defun claude-tasks--read-ended (file size from)
  "(ENDED . OFFSET) for FILE of SIZE bytes, read from byte FROM (a line start).
ENDED is whether the last user or assistant record ends its turn, or `unknown'
when the bytes read hold none; OFFSET is where the next read can start.  At most
`claude-tasks-ended-bytes' are read, as bytes, and a line is parsed only when it
says it ends a turn.  A record cut by the start of the tail, or still being
written, is not an end."
  (let ((start (max from (- size claude-tasks-ended-bytes))))
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert-file-contents-literally file nil start size)
      (goto-char (point-max))
      (if (not (search-backward "\n" nil t))
          (cons 'unknown (if (= start from) from 0))
        (let ((whole (1+ (point))))
          (goto-char whole)
          (cons (catch 'done
                  (while (zerop (forward-line -1))
                    (unless (and (bobp) (> start from))
                      (let ((bol (point)) (eol (line-end-position)))
                        (when (re-search-forward claude-tasks--message-regexp eol t)
                          (goto-char bol)
                          (throw 'done
                                 (and (re-search-forward claude-tasks--end-regexp eol t)
                                      (progn (goto-char bol) t)
                                      (let ((entry (ignore-errors
                                                     (json-parse-buffer :object-type 'alist
                                                                        :array-type 'list))))
                                        (pcase (alist-get 'type entry)
                                          ("user" (eq (alist-get 'toolEndsTurn entry) t))
                                          ("assistant"
                                           (equal (alist-get 'stop_reason (alist-get 'message entry))
                                                  "end_turn"))))))))))
                  'unknown)
                (+ start whole -1)))))))

(defun claude-tasks--ended-p (file attrs)
  "Whether the last message of transcript FILE (attributes ATTRS) ended its turn.
A grown file is read from where the last read stopped."
  (let* ((size (file-attribute-size attrs))
         (stamp (cons size (file-attribute-modification-time attrs)))
         (hit (gethash file claude-tasks--ended)))
    (if (equal (car hit) stamp)
        (cadr hit)
      (let* ((from (if (and hit (>= size (cddr hit))) (cddr hit) 0))
             (read (or (ignore-errors (claude-tasks--read-ended file size from))
                       (cons nil from)))
             (ended (if (eq (car read) 'unknown) (and (> from 0) (cadr hit)) (car read))))
        (puthash file (cons stamp (cons ended (cdr read))) claude-tasks--ended)
        ended))))

(defvar claude-tasks--subagent-rows (make-hash-table :test #'equal)
  "Meta file -> ((META-INFO . TRANSCRIPT-MTIME-AND-SIZE) . ROW): the row is built
again only when the meta file's object or the transcript changed.")

(defvar claude-tasks-settled-seconds 3600
  "Idle seconds after which a finished subagent's row is not stat again.")

(defvar claude-tasks--subagent-checked (make-hash-table :test #'equal)
  "Meta file -> time its transcript was last stat, for settled rows.")

(defconst claude-tasks--settled-recheck 60
  "Seconds a settled row is kept before its transcript is stat again, so a
resumed agent shows up.")

(defun claude-tasks--subagent (meta)
  "Return the task plist of the subagent whose meta file is META, or nil.
The cached row itself: a caller that changes it copies it first."
  (or (when-let* ((row (cdr (gethash meta claude-tasks--subagent-rows)))
                  ((not (plist-get row :running)))
                  ((> (- (float-time) (plist-get row :active)) claude-tasks-settled-seconds))
                  ((< (- (float-time) (gethash meta claude-tasks--subagent-checked 0))
                      claude-tasks--settled-recheck)))
        row)
      (when-let* ((info (claude-agent--json-file meta))
                  (transcript (concat (string-remove-suffix ".meta.json" meta) ".jsonl"))
                  (attrs (file-attributes transcript)))
        (puthash meta (float-time) claude-tasks--subagent-checked)
        (let ((stamp (cons (file-attribute-modification-time attrs) (file-attribute-size attrs)))
              (hit (gethash meta claude-tasks--subagent-rows)))
          (if (and hit (eq (caar hit) info) (equal (cdar hit) stamp))
              (cdr hit)
            (let ((row (claude-tasks--subagent-build info transcript attrs)))
              (puthash meta (cons (cons info stamp) row) claude-tasks--subagent-rows)
              row))))))

(defun claude-tasks--subagent-build (info transcript attrs)
  "The task plist of the subagent with meta object INFO and TRANSCRIPT (ATTRS)."
  (list :kind 'subagent
        :id (string-remove-prefix "agent-" (file-name-base transcript))
        :desc (or (alist-get 'description info) "")
        :type (alist-get 'agentType info)
        :model (or (alist-get 'model info) (alist-get 'pickedEffortModel info))
        :started (claude-agent--first-time transcript)
        :active (claude-tasks--secs (file-attribute-modification-time attrs))
        :running (not (or (eq (alist-get 'finished info) t)
                          (claude-tasks--ended-p transcript attrs)))
        :parent-agent (alist-get 'parentAgentId info)
        :run (and (alist-get 'inWorkflowRun info) (file-name-directory transcript))
        :transcript transcript))

(defvar claude-tasks--meta-listings (make-hash-table :test #'equal)
  "Subagents directory -> (MTIME . meta files), read again when MTIME changes.")

(defun claude-tasks--metas (dir mtime)
  "The agent meta files of DIR (modified at MTIME), kept until MTIME changes."
  (let ((hit (gethash dir claude-tasks--meta-listings)))
    (if (equal (car hit) mtime)
        (cdr hit)
      (let ((files (claude-agent-glob (expand-file-name "agent-*.meta.json" dir))))
        (if (< (- (float-time) (float-time mtime)) claude-agent--listing-settle)
            (remhash dir claude-tasks--meta-listings)
          (puthash dir (cons mtime files) claude-tasks--meta-listings))
        files))))

(defun claude-tasks--subagents ()
  "The subagent tasks of recently modified sessions: old ones cost one stat each,
an unchanged directory keeps its file list."
  (let ((cutoff (- (float-time) (* claude-tasks-session-days 86400))))
    (seq-keep
     #'claude-tasks--subagent
     (seq-mapcat
      (lambda (dir)
        (when-let* ((mtime (file-attribute-modification-time (file-attributes dir)))
                    ((> (claude-tasks--secs mtime) cutoff)))
          (claude-tasks--metas dir mtime)))
      (append (claude-agent--glob "*/*/subagents")
              (claude-agent--glob "*/*/subagents/workflows/*"))))))

(defun claude-tasks--json-files (dir)
  "Return the parsed JSON objects of the .json files in DIR."
  (seq-keep #'claude-agent--json-file
            (and (file-directory-p dir) (directory-files dir t "\\.json\\'"))))

(defun claude-tasks--simple (kind rows name-key)
  "Return running task plists of KIND from the alists ROWS, named by NAME-KEY."
  (mapcar (lambda (row)
            (let ((since (or (alist-get 'since row) (alist-get 'ts row))))
              (list :kind kind :running t :id (format "%s" (alist-get name-key row))
                    :desc (format "%s" (or (alist-get name-key row) kind))
                    :type (symbol-name kind) :model (alist-get 'model row)
                    :started (and (numberp since) since)
                    :active (and (numberp since) since))))
          rows))

(defun claude-tasks--jobs ()
  "Return the running `claude-job' entries as tasks."
  (claude-tasks--simple 'job (claude-tasks--json-files claude-tasks-jobs-dir) 'name))

(defun claude-tasks--watches ()
  "Return the `homun watch' runs in state running as tasks."
  (claude-tasks--simple
   'watch
   (seq-filter (lambda (row) (equal (alist-get 'state row) "running"))
               (claude-tasks--json-files claude-tasks-watch-dir))
   'name))

(defun claude-tasks--workers ()
  "Return the claude-worker ledger rows with a null exit as tasks."
  (claude-tasks--simple 'worker (neomoon-store-file claude-tasks-ledger #'claude-tasks--open-workers)
                        'name))

(defun claude-tasks--open-workers ()
  "The ledger rows of this buffer with a null exit, the oldest first."
  (let (rows)
    (while (not (eobp))
      (when-let* ((row (claude-agent--json-line)))
        (when (and (listp row) (null (alist-get 'exit row)))
          (push row rows)))
      (forward-line 1))
    (nreverse rows)))

;;; Background tasks of a session
;; Shell commands and agents a session left running in the background are not
;; on disk anywhere this Emacs can see, so they are read from the session's own
;; transcript: a tool result with `backgroundTaskId' starts a shell job, one with
;; status `async_launched' an agent, and a `task-notification' entry ends either.
;; The file is read incrementally: only the bytes added since the last call, and
;; only the lines that can matter are parsed.

(defvar claude-tasks-sessions-dir (expand-file-name "~/.claude/sessions/")
  "Where Claude Code keeps one <pid>.json per running session process.")

(defvar claude-tasks--background (make-hash-table :test #'equal)
  "Transcript FILE -> (OFFSET TASKS CALLS): the bytes read so far, a hash table
of task id to plist, and one of tool use id to (DESCRIPTION . COMMAND).")

(defconst claude-tasks--background-regexp
  "backgroundTaskId\\|async_launched\\|task-notification\\|Successfully stopped task\\|\"run_in_background\"\\|\"name\":\"SendMessage\"\\|\"name\":\"Monitor\"\\|Monitor started"
  "What a transcript line has to contain to be parsed at all.")

(defalias 'claude-tasks--iso #'neomoon-data-iso-time)

(defun claude-tasks--xml (text tag)
  "The text of the first <TAG> element of TEXT, or nil."
  (when (string-match (format "<%s>\\(\\(?:.\\|\n\\)*?\\)</%s>" tag tag) text)
    (match-string 1 text)))

(defun claude-tasks--task-id (prompt)
  "The id on the first `task: ID' line of PROMPT, an agent's brief, or nil."
  (and (stringp prompt)
       (let ((case-fold-search t))
         (string-match "^[ \t]*task:[ \t]*\\([^ \t\n]+\\)[ \t]*$" prompt))
       (match-string 1 prompt)))

(defvar claude-tasks-unhandled-log (neomoon-state-service-file "tasks-unhandled.jsonl")
  "Where an end event of a background task that nothing here knows is appended.")

(defun claude-tasks--unhandled (kind id raw)
  "Append an unhandled end event of KIND for task ID (RAW: its text) to the log."
  (ignore-errors
    (make-directory (file-name-directory claude-tasks-unhandled-log) t)
    (write-region (concat (json-encode `((kind . ,kind) (id . ,id) (ts . ,(float-time))
                                         (raw . ,(substring raw 0 (min 2000 (length raw))))))
                          "\n")
                  nil claude-tasks-unhandled-log t 'silent)))

(defun claude-tasks--end (tasks id status time)
  "End the task ID of TASKS with STATUS at TIME, if it is known."
  (when-let* ((task (gethash id tasks)))
    (puthash id (plist-put (plist-put task :status status) :ended time) tasks)))

(defun claude-tasks--notification (entry)
  "The task notification text of the transcript ENTRY, or nil.
One arrives as a user entry between turns, or as a queued command during one."
  (let* ((content (alist-get 'content (alist-get 'message entry)))
         (text (cond
                ((equal (alist-get 'kind (alist-get 'origin entry)) "task-notification")
                 (if (stringp content)
                     content
                   (mapconcat (lambda (block) (or (alist-get 'text block) "")) content "")))
                ((equal (alist-get 'type (alist-get 'attachment entry)) "queued_command")
                 (alist-get 'prompt (alist-get 'attachment entry))))))
    (and (stringp text) (string-search "<task-notification>" text) text)))

(defun claude-tasks--messaged (tasks input time)
  "Record the SendMessage INPUT at TIME on the agent of TASKS it goes to.
It is kept as (:time TIME :summary SUMMARY) in :messages, and an agent that had
ended runs again."
  (when-let* ((task (gethash (alist-get 'to input) tasks))
              ((eq (plist-get task :kind) 'agent)))
    (let* ((summary (or (alist-get 'summary input) (alist-get 'message input)))
           (task (plist-put task :messages
                            (append (plist-get task :messages)
                                    (list (list :time time :summary (if (stringp summary) summary "")))))))
      (unless (eq (plist-get task :status) 'running)
        (setq task (plist-put (plist-put task :status 'running) :ended nil)))
      (puthash (plist-get task :id) task tasks))))

(defun claude-tasks--command-label (command)
  "A short one-line label for the shell COMMAND: its program and first argument.
Only the first line counts, a heredoc body never does, and redirections, pipes
and options end the label."
  (let* ((line (car (split-string (or command "") "[\n\r]" t "[ \t]+")))
         (words (split-string (or line "") "[ \t]+" t))
         (words (seq-take-while (lambda (w) (not (string-match-p "\\`[<>|&;]" w))) words))
         (words (seq-remove (lambda (w) (string-prefix-p "-" w)) words)))
    (truncate-string-to-width (string-join (seq-take words 2) " ") 40 nil nil "…")))

(defun claude-tasks--background-entry(entry tasks calls)
  "Record what the transcript ENTRY says about background work in TASKS and CALLS."
  (let* ((message (alist-get 'message entry))
         (content (alist-get 'content message))
         (result (alist-get 'toolUseResult entry))
         (result (and (listp result) (not (stringp (car-safe result))) result))
         (time (claude-tasks--iso (alist-get 'timestamp entry))))
    (cond
     ;; A call that asks for the background: remember what it was
     ((equal (alist-get 'type entry) "assistant")
      (dolist (block (and (listp content) content))
        (when (equal (alist-get 'name block) "SendMessage")
          (claude-tasks--messaged tasks (alist-get 'input block) time))
        (when (and (equal (alist-get 'type block) "tool_use")
                   (or (equal (alist-get 'name block) "Monitor")
                       (eq (alist-get 'run_in_background (alist-get 'input block)) t)))
          (let ((input (alist-get 'input block)))
            (puthash (alist-get 'id block)
                     (cons (alist-get 'description input) (alist-get 'command input))
                     calls)))))
     ;; The end of a task
     ((claude-tasks--notification entry)
      (let* ((text (claude-tasks--notification entry))
             (id (claude-tasks--xml text "task-id"))
             (status (claude-tasks--xml text "status")))
        (when-let* ((task (gethash id tasks))
                    ((string-match "exit code:? \\([0-9]+\\)" text)))
          (puthash id (plist-put task :exit (string-to-number (match-string 1 text))) tasks))
        (claude-tasks--end tasks id
                           (pcase status
                             ("completed" 'done) ("failed" 'failed) ("killed" 'stopped)
                             ("stopped" 'stopped)
                             (_ (claude-tasks--unhandled "notification-status" id text) 'done))
                           time)))
     ;; TaskStop's result
     ((and (stringp (alist-get 'message result))
           (string-prefix-p "Successfully stopped task:" (alist-get 'message result)))
      (claude-tasks--end tasks (alist-get 'task_id result) 'stopped time))
     ;; A shell command left in the background
     ((stringp (alist-get 'backgroundTaskId result))
      (let* ((id (alist-get 'backgroundTaskId result))
             (call (gethash (alist-get 'tool_use_id (car-safe content)) calls)))
        (puthash id (list :kind 'shell :id id :status 'running :started time
                          :desc (or (car call)
                                   (and (cdr call) (claude-tasks--command-label (cdr call)))
                                   (format "shell %s" id))
                          :command (cdr call))
                 tasks)))
     ;; A monitor
     ((and (stringp (alist-get 'taskId result))
           (string-search "Monitor started" (format "%s" (alist-get 'content (car-safe content)))))
      (let* ((id (alist-get 'taskId result))
             (call (gethash (alist-get 'tool_use_id (car-safe content)) calls)))
        (puthash id (list :kind 'monitor :id id :status 'running :started time
                          :desc (or (car call) (and (cdr call) (claude-tasks--command-label (cdr call)))
                                    (format "monitor %s" id))
                          :command (cdr call))
                 tasks)))
     ;; An agent started in the background
     ((equal (alist-get 'status result) "async_launched")
      (when-let* ((id (alist-get 'agentId result)))
        (puthash id (list :kind 'agent :id id :status 'running :started time
                          :desc (or (alist-get 'description result) (format "agent %s" id))
                          :task (claude-tasks--task-id (alist-get 'prompt result))
                          :model (alist-get 'resolvedModel result)
                          :output (alist-get 'outputFile result))
                 tasks))))))

(defconst claude-tasks--tail-chunk 2000000
  "Bytes `claude-tasks--tail' reads at most in one call, so the first read of a
transcript of many megabytes takes several short ones, not one long freeze.")

(defun claude-tasks--tail (file from regexp function)
  "Call FUNCTION with each JSON entry of FILE after byte FROM whose line matches
REGEXP.
Only whole lines are read: the last one may still be written.  At most
`claude-tasks--tail-chunk' bytes are read (more for one longer line), so the
offset returned, after the last whole line, may be short of the size."
  (let ((size (or (file-attribute-size (file-attributes file)) 0)))
    (if (<= size from)
        from
      (with-temp-buffer
        (set-buffer-multibyte nil)
        (insert-file-contents-literally file nil from (min size (+ from claude-tasks--tail-chunk)))
        (goto-char (point-max))
        (let ((end (if (search-backward "\n" nil t) (1+ (point)) (point-min))))
          (when (and (= end (point-min)) (< (+ from claude-tasks--tail-chunk) size))
            ;; One line longer than a chunk: read up to the end for it
            (erase-buffer)
            (insert-file-contents-literally file nil from size)
            (goto-char (point-max))
            (setq end (if (search-backward "\n" nil t) (1+ (point)) (point-min))))
          (goto-char (point-min))
          (while (re-search-forward regexp end t)
            (let ((eol (line-end-position)))
              (goto-char (line-beginning-position))
              (when-let* ((entry (ignore-errors
                                   (json-parse-buffer :object-type 'alist :array-type 'list))))
                (save-excursion (funcall function entry)))
              (goto-char eol))
            (forward-line 1))
          (+ from (1- end)))))))

(defvar claude-tasks--more (make-hash-table :test #'equal)
  "Transcript FILE -> the idle timer of its next chunk, while one is due.")

(defvar claude-tasks-changed-hook nil
  "Run when `claude-tasks--background-more' read another chunk of a transcript.")

(defun claude-tasks--background-read (file)
  "Bring the state of FILE in `claude-tasks--background' up to date; return it."
  (let* ((fresh (lambda () (puthash file (list 0 (make-hash-table :test #'equal)
                                               (make-hash-table :test #'equal))
                                    claude-tasks--background)))
         (state (or (gethash file claude-tasks--background) (funcall fresh))))
    ;; A file that shrank is another file: start over
    (when (< (or (file-attribute-size (file-attributes file)) 0) (car state))
      (setq state (funcall fresh)))
    (setcar state (claude-tasks--tail
                   file (car state) claude-tasks--background-regexp
                   (lambda (entry)
                     (claude-tasks--background-entry entry (nth 1 state) (nth 2 state)))))
    ;; A long first read comes in chunks: the rest follows when Emacs is idle
    (when (and (< (car state) (or (file-attribute-size (file-attributes file)) 0))
               (not (gethash file claude-tasks--more)))
      (puthash file t claude-tasks--more)
      (neomoon-sched-after-idle 0.2 (lambda () (claude-tasks--background-more file))
                                (cons 'tasks-more file)))
    state))

(defvar claude-tasks--background-recent)

(defun claude-tasks--background-more (file)
  "Read the next chunk of FILE, drop the short-lived answer and tell the hook."
  (remhash file claude-tasks--more)
  (remhash file claude-tasks--background-recent)
  (neomoon-sched-guard "tasks-background-more" (claude-tasks--background-read file))
  (run-hooks 'claude-tasks-changed-hook))

(defvar claude-tasks--session-starts nil
  "(MTIME . TABLE): session id to `claude-tasks--session-start', for the
sessions directory at MTIME.  A process file is added, replaced or removed by
name, which moves the directory's mtime.")

(defun claude-tasks--session-start (session)
  "Epoch seconds at which the newest process of SESSION started, or nil.
Read again only when the sessions directory changed."
  (let ((mtime (file-attribute-modification-time (file-attributes claude-tasks-sessions-dir))))
    (unless (and mtime (equal mtime (car claude-tasks--session-starts)))
      (setq claude-tasks--session-starts (cons mtime (make-hash-table :test #'equal))))
    (let ((table (cdr claude-tasks--session-starts)))
      (pcase (gethash session table 'none)
        ('none (puthash session (claude-tasks--session-start-read session) table))
        (hit hit)))))

(defun claude-tasks--session-start-read (session)
  "`claude-tasks--session-start', read now."
  (let (latest)
    (dolist (file (and (file-directory-p claude-tasks-sessions-dir)
                       (directory-files claude-tasks-sessions-dir t "\\`[0-9]+\\.json\\'")))
      (when-let* ((info (claude-agent--json-file file))
                  ((equal (alist-get 'sessionId info) session))
                  (started (alist-get 'startedAt info))
                  ((numberp started)))
        (setq latest (max (or latest 0) (/ started 1000.0)))))
    latest))

(defvar claude-tasks--background-recent (make-hash-table :test #'equal)
  "Transcript FILE -> (TIME . TASKS): the answer of the last two seconds, since
a board redraw asks once per row.")

(defun claude-tasks--background (file)
  "The background tasks of the session transcript FILE, oldest first: plists of
:kind (`shell' or `agent'), :id, :desc, :command, :task (an agent's `task:' id),
:output (an agent's output file),
:started, :ended, :session and :status (`running', `done', `failed' or
`stopped').  A task without an end that started before the session's current
process is `stopped': a restart ends shell jobs without saying so.  That is an
inference, not a record."
  (when (and file (file-readable-p file))
    (let ((hit (gethash file claude-tasks--background-recent)))
      (if (and hit (< (abs (- (float-time) (car hit))) 2))
          (cdr hit)
        (cdr (puthash file (cons (float-time) (claude-tasks--background-now file))
                      claude-tasks--background-recent))))))

(defun claude-tasks--background-now (file)
  "The background tasks of FILE, read now."
  (progn
    (let* ((session (file-name-base file))
           (boot (claude-tasks--session-start session))
           (tasks nil))
      (maphash (lambda (_id task)
                 (let ((task (copy-sequence task)))
                   (when (and (eq (plist-get task :status) 'running) boot
                              (< (or (plist-get task :started) 0) boot))
                     (setq task (plist-put task :status 'stopped)))
                   (push (plist-put task :session session) tasks)))
               (nth 1 (claude-tasks--background-read file)))
      (sort tasks (lambda (a b) (< (or (plist-get a :started) 0) (or (plist-get b :started) 0)))))))

;;; Background tasks of headless sessions
;; A headless session's broker (container/session-broker) keeps tasks.json: the list Claude Code
;; itself gives of the session's background tasks, those of its subagents included, which no
;; transcript says.  Agents in it are left out here: they are found as subagents already.

(defvar claude-tasks-headless-globs (list (neomoon-service-file "*/stream/tasks.json")
                                      (neomoon-service-file "x1/tasks.json"))
  "Where the brokers of headless sessions keep their task lists.")

(defun claude-tasks--headless ()
  "The running background shells and monitors of the headless sessions, as tasks."
  (seq-mapcat
   (lambda (file)
     (let ((listed (claude-agent--json-file file)))
       (seq-keep
        (lambda (task)
          (let-alist task
            (unless (equal .task_type "local_agent")
              (list :kind 'shell :id .task_id :running t :status 'running
                    :type (if .parent_task_id "shell (subagent)" "shell")
                    :desc (or (and .description (claude-tasks--command-label .description))
                              (format "shell %s" .task_id))
                    :command .description :parent .parent_task_id
                    :started .started :active .started
                    :session (alist-get 'session listed)
                    :stream (file-name-directory file)))))
        (append (alist-get 'tasks listed) nil))))
   (claude-tasks--headless-files)))

(defvar claude-tasks-child-keep 3600
  "Seconds a finished shell or monitor of a running subagent stays listed.")

(defun claude-tasks--agent-children (rows)
  "Child rows for the shells and monitors of the running subagents in ROWS.
Each is a row of :kind `shell' or `monitor' with :parent-agent the agent's id,
so the board nests it under the agent; :running says whether it still runs and
its :desc carries the exit code once known.  Only a running agent's transcript
is read."
  (seq-mapcat
   (lambda (row)
     (when-let* (((eq (plist-get row :kind) 'subagent))
                 ((plist-get row :running))
                 (file (plist-get row :transcript)))
       (seq-keep
        (lambda (task)
          (let ((running (eq (plist-get task :status) 'running))
                (ended (plist-get task :ended)))
            (when (and (memq (plist-get task :kind) '(shell monitor))
                       (or running (and (numberp ended) (< (- (float-time) ended) claude-tasks-child-keep))))
              (list :kind (plist-get task :kind) :id (format "%s/%s" (plist-get row :id) (plist-get task :id))
                    :desc (concat (or (plist-get task :desc) "")
                                  (cond (running "")
                                        ((plist-get task :exit) (format " · exit %d" (plist-get task :exit)))
                                        (t (format " · %s" (plist-get task :status)))))
                    :command (plist-get task :command) :status (plist-get task :status)
                    :running running :started (plist-get task :started) :active (plist-get task :started)
                    :parent-agent (plist-get row :id)
                    :session (neomoon-board-tree-session row)))))
        (neomoon-sched-guard "tasks-background" (claude-tasks--background file)))))
   rows))

(defvar claude-tasks--headless-files nil
  "(TIME GLOBS . FILES): `claude-tasks-headless-globs' as last matched.")

(defconst claude-tasks--headless-files-age 30
  "Seconds a match of `claude-tasks-headless-globs' is kept: walking `.services'
for the streams costs 44 kB each time, and a new stream may be noticed late.")

(defun claude-tasks--headless-files ()
  "The files matching `claude-tasks-headless-globs', matched again after
`claude-tasks--headless-files-age' seconds."
  (let ((now (float-time)))
    (unless (and claude-tasks--headless-files
                 (equal (cadr claude-tasks--headless-files) claude-tasks-headless-globs)
                 (< (- now (car claude-tasks--headless-files)) claude-tasks--headless-files-age))
      (setq claude-tasks--headless-files
            (cons now (cons claude-tasks-headless-globs
                            (seq-mapcat #'claude-agent-glob claude-tasks-headless-globs)))))
    (cddr claude-tasks--headless-files)))

;;; Activity of a transcript
;; What a session did last, one event per thing it did: a thought, a piece of
;; text, a tool call, an error.  `claude-tasks-activity-classify' turns one
;; transcript entry into events; `claude-tasks-activity' keeps the newest of a
;; file, reading only the bytes added since its last call.

(defvar claude-tasks-activity-tools
  '(("Read" . read) ("Grep" . read) ("Glob" . read) ("LS" . read)
    ("WebFetch" . read) ("WebSearch" . read) ("ToolSearch" . read)
    ("Edit" . edit) ("Write" . edit) ("NotebookEdit" . edit) ("MultiEdit" . edit)
    ("Bash" . bash)
    ("Agent" . agent) ("Task" . agent) ("SendMessage" . agent)
    ("AskUserQuestion" . wait))
  "Tool name to the kind of its activity event; a tool not listed runs something:
`bash'.")

(defvar claude-tasks-activity-keep 32 "Events kept per transcript.")

(defvar claude-tasks-activity-first-read 262144
  "Bytes read from the end of a transcript seen for the first time.")

(defun claude-tasks-activity-kind (tool)
  "The kind of an event for a call of TOOL."
  (alist-get tool claude-tasks-activity-tools 'bash nil #'equal))

(defun claude-tasks--activity-short (text)
  "TEXT on one line, cut to 40 characters; nil when it is not a string or blank."
  (when (and (stringp text) (not (string-blank-p text)))
    (truncate-string-to-width (string-trim (replace-regexp-in-string "[ \t\n\r]+" " " text))
                              40 nil nil "…")))

(defun claude-tasks--activity-summary (input)
  "A few words on the tool INPUT: the file's name, else what it describes or runs."
  (let ((file (alist-get 'file_path input))
        (question (alist-get 'question (car-safe (alist-get 'questions input)))))
    (claude-tasks--activity-short
     (cond ((stringp file) (file-name-nondirectory file))
           ((stringp question) question)
           (t (seq-some (lambda (key) (let ((value (alist-get key input)))
                                        (and (stringp value) (not (string-blank-p value)) value)))
                        '(description command pattern query prompt url skill)))))))

(defun claude-tasks-activity-classify (entry)
  "The activity events of the transcript ENTRY (an alist), in order.
An event is a plist of :kind (`think', `text', `read', `edit', `bash', `agent',
`wait' or `err'), :time (epoch seconds or nil) and, where known, :tool,
:summary and :id (the tool use it belongs to).  A question to the user is a
`wait' with :pending t.  A tool result is not an event of its own: one that
failed gives an `err', any other an `answer' carrying only the :id, which
says the call returned."
  (let* ((time (claude-tasks--iso (alist-get 'timestamp entry)))
         (message (alist-get 'message entry))
         (content (alist-get 'content message))
         (blocks (and (listp content) content))
         (type (alist-get 'type entry)))
    (cond
     ((or (eq (alist-get 'isApiErrorMessage entry) t)
          (and (equal type "system") (equal (alist-get 'subtype entry) "api_error")))
      (list (list :kind 'err :time time :tool "API"
                  :summary (claude-tasks--activity-short
                            (or (alist-get 'text (car-safe blocks))
                                (and (stringp (alist-get 'content entry)) (alist-get 'content entry))
                                "API error")))))
     ((equal type "assistant")
      (seq-keep
       (lambda (block)
         (pcase (alist-get 'type block)
           ("thinking" (list :kind 'think :time time))
           ("text" (when-let* ((text (claude-tasks--activity-short (alist-get 'text block))))
                     (list :kind 'text :time time :summary text)))
           ("tool_use"
            (let* ((tool (alist-get 'name block))
                   (kind (claude-tasks-activity-kind tool)))
              (append (list :kind kind :time time :tool tool :id (alist-get 'id block)
                            :summary (claude-tasks--activity-summary (alist-get 'input block)))
                      (and (eq kind 'wait) (list :pending t)))))))
       blocks))
     ((equal type "user")
      (seq-keep
       (lambda (block)
         (when (equal (alist-get 'type block) "tool_result")
           (if (eq (alist-get 'is_error block) t)
               (list :kind 'err :time time :id (alist-get 'tool_use_id block))
             (list :kind 'answer :id (alist-get 'tool_use_id block)))))
       blocks)))))

(defvar claude-tasks--activity (make-hash-table :test #'equal)
  "Transcript FILE -> (OFFSET EVENTS CALLS): the bytes read so far, the newest
events newest first, and a hash table of tool use id to the event of a call
that has not returned.")

(defun claude-tasks--activity-add (state event)
  "Put EVENT, as `claude-tasks-activity-classify' gives it, into STATE."
  (let* ((calls (nth 2 state))
         (id (plist-get event :id))
         (call (and id (gethash id calls))))
    (pcase (plist-get event :kind)
      ((or 'answer 'err)
       ;; The call returned: a question is answered, an error names its tool
       (when call
         (plist-put call :pending nil)
         (remhash id calls))
       (when (eq (plist-get event :kind) 'err)
         (push (append event (and call (list :tool (plist-get call :tool)
                                             :summary (plist-get call :summary))))
               (nth 1 state))))
      (_ (when id (puthash id event calls))
         (push event (nth 1 state))))
    (when (> (length (nth 1 state)) claude-tasks-activity-keep)
      (setf (nth 1 state) (seq-take (nth 1 state) claude-tasks-activity-keep)))))

(defun claude-tasks--activity-read (file)
  "Bring the state of FILE in `claude-tasks--activity' up to date; return it."
  (let* ((size (or (file-attribute-size (file-attributes file)) 0))
         (fresh (lambda () (puthash file (list nil nil (make-hash-table :test #'equal))
                                    claude-tasks--activity)))
         (state (or (gethash file claude-tasks--activity) (funcall fresh))))
    ;; A file that shrank is another file: start over
    (when (and (car state) (< size (car state)))
      (setq state (funcall fresh)))
    (let* ((first (null (car state)))
           (from (or (car state) (max 0 (- size claude-tasks-activity-first-read)))))
      (when first (setcar state from))
      (when (> size from)
        (with-temp-buffer
          (set-buffer-multibyte nil)
          (insert-file-contents-literally file nil from size)
          (goto-char (point-max))
          ;; Only whole lines: the last one may still be written
          (let ((end (if (search-backward "\n" nil t) (1+ (point)) (point-min))))
            (setcar state (+ from (1- end)))
            (goto-char (point-min))
            ;; A first read that starts inside the file starts inside a line
            (when (and first (> from 0)) (forward-line 1))
            (while (< (point) end)
              (when-let* ((entry (ignore-errors
                                   (json-parse-string
                                    (decode-coding-string
                                     (buffer-substring (point) (line-end-position)) 'utf-8)
                                    :object-type 'alist :array-type 'list))))
                (dolist (event (claude-tasks-activity-classify entry))
                  (claude-tasks--activity-add state event)))
              (forward-line 1))))))
    state))

(defun claude-tasks-activity (file)
  "The newest activity events of the transcript FILE, oldest first; nil without
one.
At most `claude-tasks-activity-keep' of them.  Only what was added to FILE
since the last call is read."
  (when (and file (file-readable-p file))
    (reverse (nth 1 (claude-tasks--activity-read file)))))

(defvar claude-tasks--day nil
  "(MIDNIGHT . NEXT-MIDNIGHT) in epoch seconds of the day last asked about.")

(defun claude-tasks--midnight ()
  "Epoch seconds of this day's start.  The two decode and encode calls cost
1.5 ms, and a board draw asks once per task, so the day is kept until it ends."
  (let ((now (float-time)))
    (unless (and claude-tasks--day (>= now (car claude-tasks--day)) (< now (cdr claude-tasks--day)))
      (let* ((date (nthcdr 3 (decode-time)))
             (midnight (float-time (apply #'encode-time (append '(0 0 0) date)))))
        (setq claude-tasks--day
              (cons midnight
                    (float-time (encode-time (append '(0 0 0) (list (1+ (car date))) (cdr date))))))))
    (car claude-tasks--day)))

(defun claude-tasks--today-p (task)
  "Return non-nil when TASK was last active today."
  (>= (or (plist-get task :active) 0) (claude-tasks--midnight)))

(defun claude-tasks--stop (task)
  "Stop TASK: a headless one by a `stop_task' control request on its stream, else
ask the manager."
  (if-let* ((dir (plist-get task :stream)))
      (progn
        (claude-agent-stream-send dir `((type . "control_request")
                                        (request . ((subtype . "stop_task")
                                                    (task_id . ,(plist-get task :id))))))
        (message "Stopped %s" (plist-get task :id)))
    (claude-tasks--ask-stop task)))

(defun claude-tasks--ask-stop (task)
  "Ask the manager, on the bus, to stop TASK."
  (neomoon-agent-op 'stop (plist-get task :id) (plist-get task :desc))
  (message "Asked %s to stop %s" claude-agent-name (plist-get task :id)))

(provide 'claude-tasks)
;;; claude-tasks.el ends here
