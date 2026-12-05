;;; claude-board.el --- What needs the user now: approvals, stalled agents -*- coding: utf-8; lexical-binding: t -*-

;; `claude-board' lists only what needs the user now: agents that failed, stalled or wait
;; on a permission (a `vtable' over the readers of `claude-tasks'), and the meters.  With nothing to do it is one quiet line with the running count.
;; Every running agent and job is on the Work page (`neomoon-work'), whose rows take
;; the same keys (RET open, x stop, t todo, i detail).  A file watcher on the task
;; directories redraws the board through a throttle.

(require 'neomoon-paths)
(require 'neomoon-sched)
(require 'neomoon-dir)
(require 'neomoon-clock)
(require 'neomoon-usage)
(require 'claude)
(require 'claude-tasks)
(require 'neomoon-menu)
(require 'transient)
(require 'neomoon-apps)
(require 'claude-links)
(require 'filenotify)
(require 'pulse)
(require 'timeout)
(require 'cl-lib)
(require 'json)

;; Special before any `let' below binds it: a lexical binding would hide it from the lookup.
(defvar claude-transcript--file)
(defvar-local claude-board--timer nil "When the clock last redrew this board, or nil before it watches.")
(defvar claude-board-main-dir)
(defvar claude-board-visible-columns)
(require 'vtable)
(require 'claude-agent)
(require 'claude-agent-usage)
(require 'claude-agent-info)
(require 'claude-update)
(require 'claude-board-waiting)
(require 'claude-approve)
(require 'neomoon-layout)

(let ((dir (expand-file-name "widgetry" neomoon-cockpit-dir)))
  (when (file-directory-p dir) (add-to-list 'load-path dir t)))
(require 'widgetry-meter)
(require 'widgetry-button)
(require 'widgetry-buttons)
(require 'widgetry-chips)
(require 'widgetry-activity)
(require 'neomoon-view)
(require 'neomoon-events)

(defvar claude-board-throttle 3 "Seconds between redraws, however many files change.")

(defvar claude-board-interval 5
  "Seconds between redraws of a visible board.
Agent transcripts and ages change without touching the watched directories.")

(defvar-local claude-board--watches nil)
(defvar claude-board-mode-map)
(declare-function claude-task-detail-open "claude-task-detail")

(defvar claude-board-quiet-after 600
  "Seconds without a write after which a subagent is taken as gone.")

(defun claude-board--live-p (task)
  "Whether TASK is running and, for a subagent, still being written to."
  (and (plist-get task :running)
       (or (not (eq (plist-get task :kind) 'subagent))
           (< (- (float-time) (or (plist-get task :active) 0)) claude-board-quiet-after))))

(defvar claude-board--finished nil "Non-nil when `claude-board--tasks' also lists today's finished subagents.")

(defun claude-board--shown-p (task)
  "Whether TASK is live, or a subagent finished today while
`claude-board--finished'."
  (or (claude-board--live-p task)
      (eq (plist-get task :kind) 'cmd)
      (and claude-board--finished
           (eq (plist-get task :kind) 'subagent)
           (claude-tasks--today-p task))
      (and (eq (plist-get task :kind) 'workflow) (claude-tasks--today-p task))))

(defun claude-board--shells ()
  "The shell commands the Manager's session left running in the background, as
tasks."
  (when-let* ((main (neomoon-sched-guard "board-main-file" (claude-board--role-file 'manager claude-board-main-dir))))
    (seq-keep (lambda (task)
                (when (and (eq (plist-get task :kind) 'shell)
                           (eq (plist-get task :status) 'running))
                  (append (list :running t :type "shell" :active (plist-get task :started))
                          task)))
              (neomoon-sched-guard "board-background" (claude-tasks--background main)))))

(defun claude-board--before-p (a b)
  "Whether task A starts before B; a tie goes by transcript then description.
Nothing here depends on activity or state, so rows keep their place and a new
one appends at the end of its group."
  (let ((sa (or (plist-get a :started) most-positive-fixnum))
        (sb (or (plist-get b :started) most-positive-fixnum)))
    (if (= sa sb)
        (string< (format "%s%s" (or (plist-get a :transcript) "") (or (plist-get a :desc) ""))
                 (format "%s%s" (or (plist-get b :transcript) "") (or (plist-get b :desc) "")))
      (< sa sb))))

(defun claude-board--collect ()
  "The running tasks in a stable order: the oldest first."
  (let* ((claude-agent--shared-globs (make-hash-table :test #'equal)) (headless (claude-tasks--headless))
         (mine (seq-remove (lambda (task) (plist-get task :parent)) headless))
         (kids (seq-filter (lambda (task) (plist-get task :parent)) headless))
         (rows (seq-filter #'claude-board--shown-p
                           (append (claude-tasks--subagents) (claude-tasks--jobs)
                                   (claude-tasks--watches) (claude-tasks--workers)
                                   (claude-board--shells) mine
                                   (apply #'append (neomoon-apps-collect 'board-rows))))))
    (setq rows (append rows (claude-tasks--agent-children rows)))
    ;; A headless subagent's shells are no rows: a count on the parent's row.
    (dolist (kid kids)
      (when-let* ((row (seq-find (lambda (r) (equal (plist-get r :id) (plist-get kid :parent)))
                                 rows)))
        (setcar (memq row rows) (setq row (copy-sequence row))) ; rows may be cached
        (plist-put row :shell-commands
                   (append (plist-get row :shell-commands)
                           (list (or (plist-get kid :command) (plist-get kid :desc)))))))
    (sort rows #'claude-board--before-p)))

(defvar claude-board--data nil
  "The rows `claude-board--tasks-read' found last, set by the data tick.")

(defvar claude-board--data-live nil
  "Non-nil while the event log tells the board when to read.
`claude-board--data' is then fresh.")

(defvar claude-board--peeks)

(defvar claude-board-cold-budget 0.1
  "Seconds one read spends on transcripts it has not read before.")

(defvar claude-agent-info--incr)

(defun claude-board--tasks-read ()
  "The board's rows, the oldest first: `claude-board--collect' with :where added,
the worktree or branch of the task's transcript.  Reads files: not for a draw."
  (let ((deadline (+ (float-time) claude-board-cold-budget)) cut)
    (prog1 (mapcar (lambda (task)
                     (let ((file (plist-get task :transcript)))
                       ;; A transcript not read yet costs up to 1.5 MB: only while the
                       ;; budget lasts, the rest follows in the next read
                       (if-let* (((or (< (float-time) deadline)
                                      (not (stringp file))
                                      (gethash file claude-agent-info--incr)
                                      (setq cut t) nil))
                                 (where (ignore-errors (claude-agent-info-where file))))
                           (plist-put (copy-sequence task) :where where)
                         task)))
                   (claude-board--collect))
      (when cut (claude-board--cmds-changed)))))

(defun claude-board--data-tick ()
  "Read the rows and the open peeks again, off the draw path; return the boards.
With no board buffer left, drop the subscription and the rows."
  (let ((boards (seq-filter (lambda (b) (eq (buffer-local-value 'major-mode b) 'claude-board-mode))
                            (buffer-list))))
    (if (null boards)
        (progn (neomoon-events-unsubscribe 'claude-board)
               (setq claude-board--data-live nil claude-board--data nil))
      (let ((claude-board--finished t))
        (setq claude-board--data (claude-board--tasks-read)
              claude-board--data-stale nil))
      (dolist (buffer boards)
        (dolist (peek (buffer-local-value 'claude-board--peeks buffer))
          (claude-agent-info-peek (cdr peek)))))
    boards))

(defvar claude-board--data-stale nil
  "Non-nil when events came while no board was on screen: the next draw reads.")

(defun claude-board--shown ()
  "Non-nil when a board buffer is in a window."
  (seq-some (lambda (b) (and (eq (buffer-local-value 'major-mode b) 'claude-board-mode)
                             (get-buffer-window b t)))
            (buffer-list)))

(defun claude-board--data-run ()
  "The coalesced read after events: read, then redraw the boards.
With no board on screen, only mark the rows stale."
  (if (claude-board--shown)
      (when (claude-board--data-tick) (claude-board-request-refresh))
    (setq claude-board--data-stale t)))

(defun claude-board--event (&optional _event)
  "Subscriber of the event log, and of a cmd task that changed: one read shortly."
  (neomoon-sched-after-idle 0 #'claude-board--data-run 'board-data :wait 0.2))

(defalias 'claude-board--cmds-changed #'claude-board--event)

(defun claude-board--data-start ()
  "Have the rows read when the event log says so, so a draw touches no file.
Without events in the running homund the rows are read at each draw."
  (unless claude-board--data-live
    (neomoon-apps-run 'cmds-watch #'claude-board--cmds-changed)
    (add-hook 'claude-tasks-changed-hook #'claude-board--cmds-changed)
    (setq claude-board--data-live
          (and (neomoon-events-subscribe 'claude-board #'claude-board--event) t))))

(defun claude-board--tasks ()
  "The board's rows: what the last event-driven read found while the log is
followed (a draw does no file access), else read now."
  (when (and claude-board--data-live claude-board--data-stale)
    (claude-board--data-tick))
  (if (and claude-board--data-live claude-board--data)
      ;; The data tick reads with `claude-board--finished' on, for the board's own
      ;; draw: every other caller gets what is shown under its own setting.
      (seq-filter #'claude-board--shown-p claude-board--data)
    (claude-board--tasks-read)))

;;; Context and plan usage

(defvar claude-board-window-small 200000 "Context window of a model without the 1M variant.")
(defvar claude-board-window-large 1000000 "Context window of the 1M variant.")

(defun claude-board-context-tokens (usage)
  "Tokens in context according to USAGE, a message.usage hash table: input
plus cache read plus cache creation tokens; nil when USAGE has none of them."
  (let ((keys '("input_tokens" "cache_read_input_tokens" "cache_creation_input_tokens")))
    (when (seq-some (lambda (k) (numberp (gethash k usage))) keys)
      (apply #'+ (mapcar (lambda (k) (let ((v (gethash k usage))) (if (numberp v) v 0))) keys)))))

(defun claude-board-window (model tokens)
  "Context window for MODEL (an id or nil) holding TOKENS: the 1M window when
the id says 1m (\"[1m]\", \"-1m\") or TOKENS exceed the 200k one, else 200k."
  (if (or (and (stringp model) (string-match-p "[-[]1m\\b" model))
          (> tokens claude-board-window-small))
      claude-board-window-large
    claude-board-window-small))

(defvar claude-board--window-cache (make-hash-table :test #'equal)
  "(session . ID) or (model . ID) -> (TIME . WINDOW or nil), kept for 60 s.")

(defun claude-board--window-query (key sql value)
  "The context window SQL gives for VALUE, cached under KEY for 60 s; nil if none."
  (let ((hit (gethash key claude-board--window-cache)))
    (if (and hit (< (- (float-time) (car hit)) 60))
        (cdr hit)
      (let ((window (ignore-errors (caar (claude-agent--select sql value)))))
        (puthash key (cons (float-time) (and (integerp window) (> window 0) window))
                 claude-board--window-cache)
        (cdr (gethash key claude-board--window-cache))))))

(defun claude-board--window-size (session model tokens)
  "Context window of SESSION (an id or nil) running MODEL with TOKENS in context.
The window Claude Code last reported for the session; without one (a subagent),
the one it last reported for the model, which is an estimate; else the guess of
`claude-board-window'."
  (or (and session
           (claude-board--window-query
            (cons 'session session)
            "select context_window_size from samples where session_id = ?1
             and context_window_size is not null order by ts desc limit 1"
            session))
      (and (stringp model)
           (claude-board--window-query
            (cons 'model model)
            "select context_window_size from samples where model = ?1
             and context_window_size is not null order by ts desc limit 1"
            model))
      (claude-board-window model tokens)))

(defun claude-board--fmt-window (window)
  "WINDOW tokens as a short label: \"1M\", \"200k\"."
  (if (and (>= window 1000000) (zerop (% window 1000000)))
      (format "%dM" (/ window 1000000))
    (format "%dk" (/ window 1000))))

(defvar claude-board--context-cache (make-hash-table :test #'equal)
  "Transcript file -> ((SIZE . MTIME) . (TOKENS MODEL)) or nil.")

(defun claude-board--context-read (file)
  "(TOKENS MODEL) from the last assistant usage in the last 64 KB of FILE, or nil."
  (with-temp-buffer
    (insert-file-contents file nil (max 0 (- (file-attribute-size (file-attributes file)) 65536)))
    (goto-char (point-max))
    (let (found)
      (while (and (not found) (zerop (forward-line -1)))
        (when (looking-at-p ".*\"usage\"")
          (setq found (ignore-errors
                        (let* ((message (gethash "message" (json-parse-string
                                                            (buffer-substring (point) (line-end-position)))))
                               (tokens (claude-board-context-tokens (gethash "usage" message))))
                          (and tokens (list tokens (let ((model (gethash "model" message)))
                                                     (and (stringp model) model)))))))))
      found)))

(defun claude-board--context (file)
  "(TOKENS WINDOW) of the transcript FILE, cached per size and mtime; nil if
unknown."
  (when-let* ((attrs (and file (file-attributes file)))
              (stamp (cons (file-attribute-size attrs) (file-attribute-modification-time attrs))))
    (let ((hit (gethash file claude-board--context-cache)))
      (if (and hit (equal (car hit) stamp))
          (claude-board--context-window file (cdr hit))
        (let ((value (ignore-errors (claude-board--context-read file))))
          (puthash file (cons stamp value) claude-board--context-cache)
          (claude-board--context-window file value))))))

(defun claude-board--context-window (file read)
  "(TOKENS WINDOW) for READ, the (TOKENS MODEL) of the transcript FILE, or nil.
A top-level transcript is named after its session; a subagent's has none."
  (when read
    (list (car read)
          (claude-board--window-size
           (and (not (string-search "/subagents/" file)) (file-name-base file))
           (cadr read) (car read)))))

(defun claude-board--context-cell (task)
  "A small bar and percent of the context of TASK, coloured by level; \"\" if
unknown."
  (if-let* ((ctx (claude-board--context (plist-get task :transcript)))
            (fraction (min 1.0 (/ (float (car ctx)) (cadr ctx)))))
      (concat (widgetry-meter-string fraction 5) (format " %3d%%" (round (* fraction 100))))
    ""))

(defun claude-board--usage ()
  "(FIVE-USED FIVE-RESET SEVEN-USED SEVEN-RESET) of the shared usage cache
(`neomoon-usage-data'; percent, epoch), or nil."
  (when-let* ((d (neomoon-usage-data)) ((numberp (plist-get d :five))))
    (list (plist-get d :five) (plist-get d :five-reset) (plist-get d :seven) (plist-get d :seven-reset))))

(defvar claude-board-controls-inline 110
  "Window width in characters from which the controls share the Context line;
narrower, they get their own line above the meters, so nothing wraps.")

(defvar claude-board-stack-below 50
  "Window width in characters below which a meter's label is stacked above its bar.")

(defun claude-board-meter-width (chars text-length)
  "Bar width for a window CHARS wide with TEXT-LENGTH characters of text after it.
Between 6 and 24; in a window under `claude-board-stack-below' the label sits
above the bar, so only the margins are taken off."
  (max 6 (min 24 (if (< chars claude-board-stack-below)
                     (- chars 4)
                   (- chars 11 1 text-length 1)))))

(defun claude-board--meter (label fraction text &optional after)
  "Insert a read-only meter: LABEL, a bar for FRACTION, then TEXT.
Wide: one line, then AFTER (a function inserting at the end of it).
Narrow: LABEL and TEXT on a line, the bar under it, AFTER not called."
  (let* ((chars (claude-board--chars))
         (stacked (< chars claude-board-stack-below))
         (width (claude-board-meter-width chars (length text))))
    (if stacked
        (insert (propertize (format "  %s" label) 'face 'shadow) " " text "\n  ")
      (insert (propertize (format "  %-9s" label) 'face 'shadow)))
    (widget-create 'widgetry-meter :read-only t :width width :tag "" :value fraction
                   :fill-face (widgetry-meter-level-face fraction))
    (insert (if stacked "" (concat " " text)))
    (when (and after (not stacked)) (funcall after))
    (insert "\n")))

(defun claude-board--compacting-p ()
  "Non-nil while the manager compacts, by the transcript's compaction reader."
  (and (fboundp 'claude-transcript--compact-status)
       (when-let* ((text (claude-transcript--compact-status)))
         (string-match-p "Compacting" text))))

(defun claude-board--homun-state (main)
  "What the manager does, as text and a face: \"Bash 12s\", \"idle\" or \"compacting…\"."
  (if (claude-board--compacting-p)
      (cons "compacting…" 'warning)
    (let ((state (and (fboundp 'claude-transcript-busy-state)
                      (let ((claude-transcript--file (plist-get main :transcript)))
                        (neomoon-sched-guard "board-busy-state" (claude-transcript-busy-state))))))
      (if state
          (let* ((tool (alist-get 'tool state))
                 (label (claude-transcript-busy-label state)))
            (cons (format "%s %ds"
                          (if (and tool (not (string-empty-p tool))) tool "thinking")
                          (cdr label))
                  'warning))
        (cons "idle" 'shadow)))))

(defun claude-board--controls ()
  "Insert the Toggles and Settings group at the right edge
of the line.  The update's Recreate lives on the Updates page
\(`neomoon-updates')."
  (let ((spacer (point)))
    (insert " ")
    (let* ((group (widget-create
                   'widgetry-buttons
                   :buttons (append
                                  (list (list :label "Toggles"
                                        :key '("s" . claude-board-toggles-menu)
                                        :notify (lambda (&rest _) (call-interactively #'claude-board-toggles-menu)))
                                  (list :label "Settings"
                                        :notify (lambda (&rest _) (claude-settings)))))))
           (_ (claude-update-help-echo group))
           (_ (setq claude-update--group group))
           (_ (claude-update--spin-start)))
      (put-text-property
       spacer (1+ spacer) 'display
       ;; A terminal keeps its last column for the wrap mark: stay clear of it
       `(space :align-to (- right-fringe ,(+ (widgetry-buttons-width group) 1
                                             (if (display-graphic-p) 0 1))))))))

(defun claude-board--meters (main)
  "Insert the meter block: context of MAIN with the controls at the end of its
line, then what the manager is doing.  Plan usage is on the status line."
  (setq widget-field-list nil widget-field-new nil)
  (let ((narrow (< (claude-board--chars) claude-board-controls-inline)))
    (when narrow (claude-board--controls) (insert "\n"))
    (if-let* ((ctx (claude-board--context (plist-get main :transcript))))
        (claude-board--meter "Context" (min 1.0 (/ (float (car ctx)) (cadr ctx)))
                             (format "%dk of %s tokens" (/ (car ctx) 1000)
                                     (claude-board--fmt-window (cadr ctx)))
                             (unless narrow #'claude-board--controls))
      (insert (propertize "  Context   unknown" 'face 'shadow))
      (unless narrow (claude-board--controls))
      (insert "\n")))
  (when (require 'claude-transcript nil t)
    (let ((state (claude-board--homun-state main)))
      (insert (propertize (format "  %-9s" claude-agent-name) 'face 'shadow)
              (propertize (car state) 'face (cdr state)) "\n")))
  (widget-setup))

;; The main session's transcript is the newest top-level jsonl; subagent ones live in
;; <session>/subagents/, so it is never listed twice.
(defun claude-board--project-dir ()
  "The Manager\='s transcript directory: Claude Code names it after ~/claude with /
as -."
  (expand-file-name
   (concat "~/.claude/projects/"
           (replace-regexp-in-string "/" "-" neomoon-root)
           "/")))

(defvar claude-board-main-dir (claude-board--project-dir)
  "Directory holding the transcript of the main session.")

(defvar claude-board-role-dirs
  `((manager . ,(claude-board--project-dir))
    (mechanic . "/mnt/mechanic-claude/projects/"))
  "Each role's transcripts: a project directory, or a projects directory whose
subdirectories are searched.  Roles whose directory is missing are skipped.")

(defvar claude-board--role-files nil
  "While a draw runs, a table of (ROLE . DIR) to the file `claude-board--role-file'
found, so the draw's 1000 calls (one per subagent row) look once.")

(defun claude-board--role-file (role dir)
  "The current session transcript of ROLE under DIR, or nil.
The Manager's pinned session (~/.claude/manager-session) when it exists, else
the newest top-level transcript."
  (if-let* ((table claude-board--role-files))
      (let* ((key (cons role dir)) (hit (gethash key table 'none)))
        (if (eq hit 'none)
            (puthash key (claude-board--role-file-read role dir) table)
          hit))
    (claude-board--role-file-read role dir)))

(defun claude-board--role-file-read (role dir)
  "`claude-board--role-file' without the table."
  (let* ((dir (expand-file-name dir))
         (id (if (eq role 'manager)
                 (claude-main-session-id)
               (ignore-errors
                 (string-trim (neomoon-data-slurp (expand-file-name (format "~/.claude/%s-session" role)))))))
         (pinned (and id (expand-file-name (concat id ".jsonl") dir))))
    (cond
     ((and pinned (file-readable-p pinned)) pinned)
     ;; A remote Neomoon has no local transcripts
     ((file-directory-p dir)
      ;; Listings are reused while each directory's mtime holds; every transcript is
      ;; stat once, since appending to one changes no directory
      (claude-agent-newest (append (claude-agent-glob (concat (file-name-as-directory dir) "*.jsonl"))
                                   (claude-agent-glob (concat (file-name-as-directory dir) "*/*.jsonl"))))))))

(defun claude-board--mains ()
  "A main row for each role whose transcripts are visible here."
  (delq nil
        (mapcar (lambda (entry)
                  (pcase-let ((`(,role . ,dir) entry))
                    (when-let* (((file-directory-p (expand-file-name dir)))
                                (file (claude-board--role-file role dir)))
                      (let ((speaker (and (fboundp 'neomoon-tools-role-style)
                                          (neomoon-tools-role-style (symbol-name role)))))
                        (list :kind 'main :role role :name (plist-get speaker :name)
                              :desc (string-trim (concat (plist-get speaker :emoji) " "
                                                         (or (plist-get speaker :name)
                                                             (symbol-name role))))
                              :running t :transcript file
                              :model (claude-board--main-model file)
                              :started (claude-board--main-start file))))))
                claude-board-role-dirs)))

(defun claude-board--main (&optional tasks)
  "The main row of the Manager among TASKS (default: the main rows, read again), or
nil."
  (seq-find (lambda (task) (eq (plist-get task :role) 'manager))
            (or tasks (claude-board--mains))))

(defun claude-board--main-start (file)
  "Epoch seconds of the first timestamp in the head of FILE, or nil."
  (with-temp-buffer
    (insert-file-contents file nil 0 200000)
    (when (re-search-forward "\"timestamp\":\"\\([^\"]+\\)\"" nil t)
      (neomoon-data-iso-time (match-string 1)))))

(defun claude-board--main-model (file)
  "The model named in the tail of FILE, or nil."
  (with-temp-buffer
    (insert-file-contents file nil (max 0 (- (file-attribute-size (file-attributes file)) 65536)))
    (goto-char (point-max))
    (when (re-search-backward "\"model\":\"\\([^\"]+\\)\"" nil t)
      (match-string 1))))

(defun claude-board--summary (entry)
  "One line for ENTRY: its assistant text, or \"tool: NAME detail\"; nil when empty."
  (when (equal (gethash "type" entry) "assistant")
    (let* ((content (gethash "content" (or (gethash "message" entry) #s(hash-table))))
           (blocks (if (vectorp content) (append content nil)))
           (text (seq-some (lambda (b) (and (equal (gethash "type" b) "text")
                                            (gethash "text" b)))
                           blocks))
           (tool (seq-find (lambda (b) (equal (gethash "type" b) "tool_use")) blocks)))
      (cond ((and text (not (string-blank-p text))) (string-trim text))
            (tool (let* ((input (or (gethash "input" tool) #s(hash-table)))
                         (detail (seq-some (lambda (k) (let ((v (gethash k input))) (and (stringp v) v)))
                                           '("description" "command" "file_path" "path" "pattern" "query"))))
                    (format "tool: %s %s" (gethash "name" tool) (or detail ""))))))))

(defvar claude-board--last-line-cache (make-hash-table :test #'equal)
  "File to ((SIZE . MTIME) . LINE): the last line is read again only when the file
changed.")

(defun claude-board--last-line (task)
  "The newest meaningful entry of the transcript of TASK as plain text on one line."
  (let* ((file (plist-get task :transcript))
         (attrs (and file (file-attributes file)))
         (stamp (and attrs (cons (file-attribute-size attrs) (file-attribute-modification-time attrs))))
         (hit (and stamp (gethash file claude-board--last-line-cache))))
    (if (and hit (equal (car hit) stamp))
        (cdr hit)
      (let ((line (claude-board--last-line-read task)))
        (when stamp (puthash file (cons stamp line) claude-board--last-line-cache))
        line))))

(defun claude-board--last-line-read (task)
  "The newest meaningful entry of the transcript of TASK, read from the file."
  (or (when-let* ((file (plist-get task :transcript))
                  ((file-readable-p file)))
        (with-temp-buffer
          (insert-file-contents file nil (max 0 (- (file-attribute-size (file-attributes file)) 65536)))
          (goto-char (point-max))
          (let (found)
            (while (and (not found) (zerop (forward-line -1)) (not (bobp)))
              (setq found (ignore-errors
                            (claude-board--summary
                             (json-parse-string (buffer-substring (line-beginning-position)
                                                                  (line-end-position)))))))
            (and found (replace-regexp-in-string "[ \t\n]+" " " found)))))
      ""))

(defun claude-board--age (task)
  "Age of TASK as `neomoon-stage-age' shows it."
  (if-let* ((started (plist-get task :started)))
      (neomoon-stage-age (- (float-time) (if (numberp started) started (float-time started))))
    ""))

(defvar claude-board--rows nil "While drawing: task to its row, so each row is built once.")

(defvar claude-board--memo (make-hash-table :test #'equal)
  "Results of earlier draws, by (what task requests transcript-mtime 30 s bucket).")
(defvar claude-board--requests)
(defmacro claude-board--keep (what task &rest body)
  "BODY's value for WHAT of TASK, from an earlier draw while TASK, the requests and
its transcript are as they were and under 30 s have passed."
  `(let* ((file (plist-get ,task :transcript))
          (key (list ,what ,task claude-board--requests
                     (and (stringp file) (ignore-errors (file-attribute-modification-time (file-attributes file))))
                     (floor (float-time) 30))))
     (when (> (hash-table-count claude-board--memo) 600) (clrhash claude-board--memo))
     (pcase (gethash key claude-board--memo 'none)
       ('none (car (puthash key (list (progn ,@body)) claude-board--memo)))
       (`(,value) value))))

(defun claude-board--row (task)
  "The vtable row (list of cells) of TASK, built once per draw."
  (if claude-board--rows
      (or (gethash task claude-board--rows)
          (puthash task (claude-board--keep 'row task (claude-board--row-build task)) claude-board--rows))
    (claude-board--row-build task)))

(defun claude-board--background-status (task)
  "The status a task notification in the Manager's transcript gave the agent TASK,
or nil.
A status only inferred from a restart is left out: the agent's own meta file
knows better."
  (when-let* (((eq (plist-get task :kind) 'subagent))
              (id (plist-get task :id))
              (main (neomoon-sched-guard "board-main-file" (claude-board--role-file 'manager claude-board-main-dir)))
              (found (seq-find (lambda (other) (equal (plist-get other :id) id))
                               (neomoon-sched-guard "board-background" (claude-tasks--background main)))))
    (and (plist-get found :ended) (plist-get found :status))))

(defun claude-board--state (task &optional status)
  "The state of TASK: `running', `done', `failed' or `stopped'.
STATUS is what a task notification said of it, when one did.  Live work is
running; a notification decides the rest; without one a subagent whose meta
file says finished is done, and one that only went quiet is stopped."
  (cond ((eq (plist-get task :kind) 'cmd)
         (pcase (plist-get (plist-get task :cmd) :state)
           ((or "running" "queued") 'running) ("done" 'done) ("failed" 'failed) (_ 'stopped)))
        ((claude-board--live-p task) 'running)
        ((and (memq (plist-get task :kind) '(shell monitor)) (memq (plist-get task :status) '(failed stopped)))
         (plist-get task :status))
        ((memq status '(done failed stopped)) status)
        ((plist-get task :running) 'stopped)
        (t 'done)))

(defconst claude-board--state-faces
  '((running . widgetry-status-pending) (done . widgetry-status-done)
    (failed . widgetry-status-failed) (stopped . widgetry-status-stopped))
  "The face of a row's state dot.")

(defun claude-board--emoji-slot (emoji)
  "A blank as wide as EMOJI and the space after it, or the empty string."
  (if (string-empty-p emoji)
      ""
    (propertize " " 'display
                `(space :width ,(/ (float (string-pixel-width (concat emoji " "))) (default-font-width))))))

(defvar claude-board-kind-labels
  '(("implementer" . "impl") ("general-purpose" . "agent") ("researcher" . "research")
    ("reviewer" . "review"))
  "Agent types as the Status column calls them.")

(defun claude-board--kind-label (task)
  "A word, at most 8 characters, for the kind of TASK: an agent's type (short),
else what the work is (main, job, shell, ...)."
  (let ((label (if (eq (plist-get task :kind) 'subagent)
                   (let ((type (downcase (or (plist-get task :type) ""))))
                     (cond ((string-empty-p type) "agent")
                           ((cdr (assoc type claude-board-kind-labels)))
                           (t type)))
                 (pcase (plist-get task :kind)
                   ('workflow "flow")
                   ('nil "task")
                   (kind (symbol-name kind))))))
    (truncate-string-to-width label 8 nil nil "…")))

(defun claude-board--status-cell (task)
  "The state dot of TASK, in the colour of its state, and its kind: \"● impl\".
Work that is no agent (a job, a shell, a watch) has the hollow dot.  The short
form of a narrow column is the dot and four letters.  A cmd task shows its
state's glyph and, once ended, its result word, dimmed after the fade."
  (if-let* ((cell (and (plist-get task :cmd) (neomoon-apps-first 'board-status-cell task))))
      cell
  (let* ((state (claude-board--state task (claude-board--background-status task)))
         (face (alist-get state claude-board--state-faces))
         (agent (not (memq (plist-get task :kind) '(job shell monitor watch worker headless container done))))
         ;; An agent's dot is an LED on the GPU (`board-status-dot'), the text mark otherwise
         (dot (propertize (or (and agent (neomoon-apps-first
                                          'board-status-dot
                                          (pcase state
                                            ('running (if (claude-board--waiting-p task) 'waiting 'running))
                                            ('stopped 'queued)
                                            (_ state))))
                              (if agent "●" "◌"))
                          'face face
                          'help-echo (symbol-name state)))
         (label (claude-board--kind-label task)))
    (propertize (concat dot " " label)
                'claude-board-narrow (concat dot " " (truncate-string-to-width label 4))))))

(defun claude-board--task-cell (task)
  "The description of TASK, indented by its :depth: a row under a session starts
after a blank the width of the session's emoji (two spaces without one), each
deeper level two spaces further in.  A row below the first level is dimmed."
  (let* ((depth (plist-get task :depth))
         (indent (if depth
                     (concat (claude-board--emoji-slot (or (plist-get task :emoji) ""))
                             (if (string-empty-p (or (plist-get task :emoji) "")) "  " "")
                             (make-string (* 2 (1- depth)) ?\s))
                   ""))
         (desc (or (and (plist-get task :cmd) (neomoon-apps-first 'board-desc task))
                   (plist-get task :desc) ""))
         (desc (if (and (eq (plist-get task :kind) 'shell)
                        (not (string-prefix-p "$ " desc)))
                   (concat "$ " desc)
                 desc))
         (desc (replace-regexp-in-string "[\n\r]+" " " desc))
         (shells (plist-get task :shell-commands)))
    (when shells
      (setq desc (propertize (format "%s · %d shell%s" desc (length shells)
                                     (if (cdr shells) "s" ""))
                             'help-echo (string-join shells "\n"))))
    (let ((text (concat desc (if (eq (plist-get task :kind) 'subagent) " ›" "")
                        (if (plist-get task :children)
                            (concat " " (claude-board--fold-marker task))
                          ""))))
      (when (or (and depth (> depth 1)) (eq (plist-get task :kind) 'done))
        (add-face-text-property 0 (length text) 'shadow t text))
      (concat indent text))))

;;; Activity
;; What a row's session did last, one cell an event (`widgetry-activity-strip'),
;; from the transcript reader of claude-tasks and the permission requests that
;; wait for the user.  Nothing here has a timer: the cells change when a redraw
;; finds the transcript longer.

(defvar claude-board-activity-cells 14 "Cells of a row's activity strip.")

(defconst claude-board--latest-width 12
  "Cells of a row's latest activity: \"● wait input\" is the longest.")

(defun claude-board--latest (events)
  "The newest of EVENTS as a dot and its kind, `claude-board--latest-width' cells;
a request nobody has answered reads \"wait input\".  Every row, whatever its
state, has it."
  (let ((latest (widgetry-activity-latest events)))
    (string-pad (if (plist-get (car (last events)) :pending)
                    (concat (or (neomoon-apps-first 'board-fx-glyph 'glow(get-text-property 0 'face latest))
                                (substring latest 0 1))
                            " "
                            (propertize "wait input" 'face (get-text-property 2 'face latest)))
                  latest)
                claude-board--latest-width)))

(defun claude-board--activity-width ()
  "Characters of the Activity column: the strip alone."
  claude-board-activity-cells)

(declare-function neomoon-work-page "neomoon-work")

(defvar claude-board-clear-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'claude-board-work)
    map)
  "Keys of the quiet line.")

(defun claude-board-work ()
  "Open the Work page: every running agent and job, by group."
  (interactive)
  (require 'neomoon-work)
  (pop-to-buffer (neomoon-work-page)))

(defun claude-board--waiting-p (task)
  "Whether TASK waits on the user: a permission request is pending."
  (seq-some (lambda (event) (plist-get event :pending)) (claude-board--activity task)))

(defun claude-board--attention (task)
  "Why TASK needs the user now: `failed', `stopped' (stalled), `input', or nil.
Running work that needs nothing, and finished work, is the Work page's."
  (claude-board--keep 'attention task
    (let ((state (if (claude-board--live-p task) 'running
                   (claude-board--state task (claude-board--background-status task)))))
      (cond ((memq state '(failed stopped)) state)
            ;; only running work can wait; a finished transcript is never read for it
            ((and (eq state 'running) (claude-board--waiting-p task)) 'input)))))

(defun claude-board--needs-cal-p (task all)
  "Whether TASK, one of ALL, needs the user now.  A subagent that went quiet in a
session none of ALL is (an ended one) is gone, not stalled: nothing is left to
unstick."
  (when-let* ((why (claude-board--attention task)))
    (or (not (and (eq why 'stopped) (eq (plist-get task :kind) 'subagent)))
        (member (claude-board--session-of task)
                (mapcar #'claude-board--session-of
                        (seq-filter (lambda (other) (eq (plist-get other :kind) 'main)) all))))))

(defun claude-board--running-count (tasks)
  "How many of TASKS are agents or jobs running (a main session is not counted)."
  (seq-count (lambda (task) (and (not (memq (plist-get task :kind) '(main)))
                                 (claude-board--live-p task)))
             tasks))

(defun claude-board-activity-text (task)
  "The live activity of TASK: its strip, then its latest kind; \"\" without a
transcript."
  (if (and (plist-get task :transcript) (not (eq (plist-get task :kind) 'workflow)))
      (let ((events (claude-board--activity task)))
        (concat (claude-board--activity-strip events)
                " " (claude-board--latest events)))
    ""))

(defun claude-board--activity-strip (events)
  "The strip of EVENTS, its cells as text."
  (widgetry-activity-strip events claude-board-activity-cells))

(defun claude-board--all-clear (running)
  "Insert the quiet line: nothing needs the user, RUNNING agents do."
  (insert (propertize (format (if (< (claude-board--chars) 48)
                                  "\n  All clear · %d running · w: Work\n"
                                "\n  All clear · %d running · w or RET: Work page\n")
                              running)
                      'face 'shadow 'keymap claude-board-clear-map 'mouse-face 'highlight
                      'help-echo "w or RET: the Work page lists every agent")))

(defvar claude-approve-dir)
(declare-function claude-approve--requests "claude-approve")

(defun claude-board--read-requests ()
  "The pending permission requests, or nil when approvals are not loaded."
  (and (fboundp 'claude-approve--requests) (ignore-errors (claude-approve--requests))))

(defvar claude-board--requests 'unread
  "While drawing: the pending permission requests, read once for all rows.
`unread' outside a draw, where they are read when asked for.")

(defun claude-board--permission-waits (task)
  "A pending `wait' event for each permission request TASK waits on.
A request names the subagent that asks; one that names none is the Manager's."
  (seq-keep (lambda (request)
              (let* ((agent (alist-get 'agent request))
                     (id (and (listp agent) (alist-get 'id agent))))
                (when (if id
                          (and (eq (plist-get task :kind) 'subagent) (equal id (plist-get task :id)))
                        (eq (plist-get task :role) 'manager))
                  (list :kind 'wait :pending t :tool (alist-get 'tool request)
                        :summary (let ((summary (alist-get 'summary request)))
                                   (and (stringp summary) (claude-board--clip summary 40)))
                        :time (let ((since (alist-get 'since request)))
                                (and (numberp since) since))))))
            (if (eq claude-board--requests 'unread)
                (claude-board--read-requests)
              claude-board--requests)))

(defun claude-board--activity (task)
  "The activity events of TASK, oldest first; nil for a task without a transcript."
  (when-let* ((file (plist-get task :transcript)))
    (let* ((events (ignore-errors (claude-tasks-activity file)))
           (newest (apply #'max 0 (delq nil (mapcar (lambda (e) (plist-get e :time)) events)))))
      ;; A request the transcript has moved past (an event more than 2 s after it) was
      ;; answered or belongs to another caller: the session is working, not waiting.
      (append events
              (seq-remove (lambda (wait)
                            (let ((time (plist-get wait :time)))
                              (and time (> newest (+ time 2)))))
                          (claude-board--permission-waits task))))))

(defun claude-board--activity-cell (task)
  "The activity strip of TASK, the one the Work page draws
(`claude-board--activity-strip').  A cmd task's cell is its progress bar.  \"\"
for a task without a transcript."
  (cond
   ((and (plist-get task :cmd)
         (neomoon-apps-first 'board-activity task (max 4 (- claude-board-activity-cells 6)))))
   ((and (plist-get task :transcript) (not (eq (plist-get task :kind) 'workflow)))
    (claude-board--activity-strip (claude-board--activity task)))
   (t "")))

(defun claude-board--latest-cell (task)
  "The latest activity of TASK as a dot and its kind (the Latest column); \"\" for
a task without a transcript."
  (if (and (plist-get task :transcript) (not (eq (plist-get task :kind) 'workflow)))
      (claude-board--latest (claude-board--activity task))
    ""))

(defun claude-board-tokens (task)
  "(OUT IN RATE) of the agent TASK (see `claude-agent-usage'); nil for other work."
  (and (eq (plist-get task :kind) 'subagent)
       (claude-agent-usage (plist-get task :transcript) (claude-board--live-p task))))

(defun claude-board--tokens-cell (task)
  "The output tokens of the agent TASK and, while it runs, its rate, right-aligned
(see `claude-agent-usage-cell'); the count alone is the short form a narrow
column shows.  \"\" for other work."
  (if-let* ((usage (claude-board-tokens task)))
      (let ((running (claude-board--live-p task)))
        (propertize (claude-agent-usage-cell usage running)
                    'claude-board-narrow (claude-agent-usage-cell usage running t)))
    ""))

(defun claude-board--fit (cell width)
  "CELL for a column WIDTH characters wide: its short form when it has one and is
too long, cut with an ellipsis otherwise."
  (claude-board--clip (or (and (> (string-width cell) width)
                               (get-text-property 0 'claude-board-narrow cell))
                          cell)
                      width))

(defvar claude-board-where-width 16
  "Characters of the Where column: the workspace and repo, or the branch.")

(defun claude-board--where-cell (task)
  "Where TASK's agent works (its :where), dim \"–\" when unknown."
  (if-let* ((where (plist-get task :where)))
      where
    (propertize "–" 'face 'shadow)))

(defun claude-board--row-build (task)
  (or (and (eq (plist-get task :kind) 'queued) (neomoon-apps-first 'board-queued-row task))
      (claude-board--row-cells task)))

(defun claude-board--row-cells (task)
  (list(claude-board--task-cell task)
        (or (plist-get task :type) "") (claude-agent-model-short (plist-get task :model))
        (claude-board--age task) (claude-board--context-cell task)
        (claude-board--activity-cell task) (claude-board--tokens-cell task) (claude-board--where-cell task)
        (claude-board--status-cell task) (claude-board--latest-cell task)))

(defun claude-board--cell (task col)
  "Cell COL of TASK; the age is secondary, so it is shadowed."
  (let ((text (nth col (claude-board--row task))))
    (cond ((eq col 3) (propertize text 'face 'shadow))
          ((eq col 0) (claude-board--with-tooltip task text))
          (t text))))

(defun claude-board--tooltip (task)
  "The last line of TASK, wrapped to about 80 characters; nil when there is none."
  (let ((line (or (and (plist-get task :cmd) (neomoon-apps-first 'board-tooltip task))
                  (claude-board--last-line task)))
        (fill-column 80))
    (when (and line (not (string-empty-p line)))
      (with-temp-buffer
        (insert line)
        (fill-region (point-min) (point-max))
        (buffer-string)))))

(defun claude-board--with-tooltip (task cell)
  "CELL with the tooltip of TASK."
  (let ((cell (copy-sequence cell))
        (tip (claude-board--tooltip task)))
    (when (and tip (> (length cell) 0))
      (put-text-property 0 (length cell) 'help-echo tip cell))
    cell))

(defun claude-board-row-go ()
  "S on a row: an app's go-now (the queue's, on a queued agent)."
  (interactive)
  (neomoon-apps-run 'board-line-go))

;; The vtable puts its keymap on the text, above evil's states: only RET goes
;; there, so evil's motions (k, j, gg, ...) reach the buffer.
(defvar claude-board-row-map
  (let ((map (make-sparse-keymap)))
    ;; The board keeps its own order: no sort key and no header click sorts it
    (define-key map (kbd "S") #'claude-board-row-go)
    (define-key map [header-line mouse-1] #'ignore)
    (define-key map [header-line mouse-2] #'ignore)
    map))

;; A click on a row only moves point; RET opens its detail as i does (o its
;; transcript).  Outside the `defvar', so that a reload replaces what an existing
;; map had
(define-key claude-board-row-map [mouse-1] #'mouse-set-point)
(define-key claude-board-row-map (kbd "RET") #'claude-board-focus)
(define-key claude-board-row-map (kbd "TAB") #'claude-board-toggle-peek)
(require 'widgetry-click)
(require 'neomoon-data)
(widgetry-click-bind claude-board-row-map)

(require 'neomoon-board-tree)
(defalias 'claude-board--session-of #'neomoon-board-tree-session)

(defconst claude-board--legend-kinds
  '((think . "think") (text . "text") (read . "read") (edit . "edit") (bash . "command")
    (agent . "agent") (wait . "waiting") (err . "error") (idle . "idle"))
  "The kinds of the Activity legend with the word each goes by.")

(defun claude-board--legend ()
  "The Activity legend: each kind's glyph in its colour and a word, dim, one line."
  (mapconcat (lambda (kind)
               (concat (propertize (widgetry-activity-glyph (car kind))
                                   'face (widgetry-activity-face (car kind)))
                       (propertize (concat " " (cdr kind)) 'face 'shadow)))
             claude-board--legend-kinds "  "))

(defalias 'claude-board--emoji-of #'neomoon-board-tree-emoji)

(defvar claude-board--open-done nil
  "The keys of the \"N done\" rows opened with RET (`neomoon-board-tree-rows').")

(defvar claude-board--unfolded nil
  "Ids of the agents whose shell, monitor and cmd rows TAB opened.")

(defun claude-board--tree (tasks)
  "TASKS as the board's rows: container, session, subagents under their parent,
running first, the finished children of each parent one \"N done\" row."
  (neomoon-board-tree-rows (neomoon-board-tree tasks #'claude-board--live-p)
                           claude-board--open-done claude-board--unfolded))

(defvar-local claude-board--selected nil
  "The :transcript of the row last selected; point returns to that task after a
redraw.")

(defvar claude-board-select-functions nil
  "Functions called with a task when the board's selection moves to its row.")

(defun claude-board--remember ()
  "Remember the task at point (post-command hook): by its transcript, not its line.
A move to another row runs `claude-board-select-functions' with its task."
  (when-let* ((task (claude-board--task-at-point))
              (file (plist-get task :transcript)))
    (unless (equal file claude-board--selected)
      (setq claude-board--selected file)
      (run-hook-with-args 'claude-board-select-functions task))))

;; Point motion on the board selects: every unpinned panel follows the row at point, once
;; point has rested `claude-board-follow-delay' seconds (no redraw per key repeat).
(defvar claude-board-follow-delay 0.15
  "Idle seconds the board's point rests on a row before the panels follow it.")

(defvar claude-board--followed nil
  "What point motion last moved the panels to: a transcript file, `main' or `all'.")

(defun claude-board--follow-target (task)
  "What the panels follow for TASK: `all', `main', a subagent's file, else nil."
  (let ((file (plist-get task :transcript)))
    (cond ((plist-get task :all) 'all)
          ((plist-get task :action))
          ((and (eq (plist-get task :kind) 'main) (eq (plist-get task :role) 'manager)) 'main)
          ((and file (string-search "/subagents/" file) (not (eq (plist-get task :kind) 'done))) file))))

;; Each row RET focuses has a gutter strip, a thin bar in the left margin in the agent's
;; colour (a margin string on an overlay: no text column, the table never shifts).  It only
;; shows: bold when the panels follow the row, dim otherwise.  No click focuses.

(defun claude-board--gutter-colour (task)
  "TASK's strip colour: its role's, the wisp's for a subagent, else neutral."
  (let ((role (plist-get task :role)))
    (or (and (eq (plist-get task :kind) 'queued) (facep 'neomoon-wisp-agent)
             (face-foreground 'neomoon-wisp-agent nil t))
        (and role (eq (plist-get task :kind) 'main) (fboundp 'neomoon-tools-role-style)
             (plist-get (ignore-errors (neomoon-tools-role-style (format "%s" role))) :color))
        (and (stringp (claude-board--follow-target task))
             (face-foreground (if (facep 'neomoon-wisp-agent) 'neomoon-wisp-agent 'font-lock-type-face) nil t))
        (face-foreground 'shadow nil t))))

(defun claude-board--gutter-string (task)
  "The margin string of TASK's strip: bold when the panels follow its row."
  (let* ((colour (claude-board--gutter-colour task))
         (lit (and claude-board--followed (equal (claude-board--follow-target task) claude-board--followed)))
         (dim (or (ignore-errors
                    (apply #'color-rgb-to-hex
                           (append (cl-mapcar (lambda (f b) (+ (* 0.4 f) (* 0.6 b)))
                                              (color-name-to-rgb colour)
                                              (color-name-to-rgb (face-background 'default nil t)))
                                   '(2))))
                  colour)))
    (if-let* ((spec (neomoon-apps-first 'board-gutter-spec colour lit)))
        ;; The GPU draws the bar (a still shader surface).
        (propertize " " 'display spec 'help-echo "Focused row (RET focuses)")
      (propertize " " 'display
                  `((margin left-margin)
                    ,(propertize "▎" 'face (if lit `(:foreground ,colour :weight bold) `(:foreground ,dim))
                                 'help-echo "Focused row (RET focuses)"))))))

(defun claude-board--mark-focus ()
  "Draw the gutter strips of the focusable rows, lit for the followed one."
  (let ((inhibit-read-only t))
    (remove-overlays (point-min) (point-max) 'claude-board-gutter t)
    (setq-local left-margin-width 1)
    (dolist (w (get-buffer-window-list nil nil t))
      (set-window-margins w 1 (cdr (window-margins w))))
    (save-excursion
      (goto-char (point-min))
      (while (not (eobp))
        (when-let* ((task (get-text-property (point) 'claude-board-task))
                    ((or (claude-board--follow-target task) (eq (plist-get task :kind) 'queued))))
          (let ((ov (make-overlay (point) (point))))
            (overlay-put ov 'claude-board-gutter t)
            (overlay-put ov 'before-string (claude-board--gutter-string task))))
        (forward-line 1)))))

(defun claude-board--follow-now (buffer)
  "Move the panels to the row at point in BUFFER when it is a new subject."
  (when (and (buffer-live-p buffer) (eq (window-buffer (selected-window)) buffer))
    (when-let* ((target (with-current-buffer buffer
                          (claude-board--follow-target (claude-board--task-at-point))))
                ((not (equal target claude-board--followed))))
      (setq claude-board--followed target)
      (with-current-buffer buffer (claude-board--mark-focus))
      (save-selected-window
        (pcase target
          ('all (claude-agent-view-focus-all))
          ('main (claude-agent-view-leave))
          ((pred functionp) (funcall target))
          (_ (claude-agent-view-open target)))))))

(defun claude-board--follow-soon ()
  "Post-command hook: schedule one follow; while one is pending this does nothing.
A mouse click only moves point: its row's focus button is what focuses."
  (let ((buffer (current-buffer)))
    (unless (mouse-event-p last-command-event)
      (neomoon-sched-after-idle claude-board-follow-delay
                                (lambda () (claude-board--follow-now buffer))
                                'claude-board-follow))))

(defun claude-board--goto-selected (tasks)
  "Put point on the row of the remembered task among TASKS, else on the first row."
  (let ((task (or (seq-find (lambda (task) (equal (plist-get task :transcript) claude-board--selected))
                            (and claude-board--selected tasks))
                  ;; never rest on an app's row: it would act at the first draw
                  (seq-find (lambda (task) (not (plist-get task :action))) tasks)
                  (car tasks))))
    (goto-char (point-min))
    (when (and task (text-property-search-forward 'vtable-object task #'eq))
      (forward-line -1))))

(defvar claude-board-columns
  `(("Status" 8 10 9) ("Activity" 5 14 8) ("Latest" 9 ,claude-board--latest-width 2)
    ("Tokens" 6 14 7) ("Task" 0 22 nil)
    ("Where" 7 ,claude-board-where-width 1) ("Type" 1 10 3) ("Model" 2 16 5)
    ("Age" 3 6 4) ("Context" 4 10 6))
  "Board columns as (NAME CELL-INDEX WIDTH DROP-RANK), in display order: what is
going on first (Status, Activity, Tokens), then Task, then the rest.
WIDTH is in characters: the width of a fixed column, the minimum of Task.
A column with a DROP-RANK is dropped, lowest rank first, when the window is
too narrow, so Task keeps its width first; Task (no rank) is never dropped and
takes every character the others leave.  Status, Activity and Tokens have a
short form and are shortened before any other column but Where is dropped.")

(defvar claude-board-column-gap 1 "Characters between columns, as the table spaces them.")

(defvar claude-board-tokens-narrow 6
  "Characters of the Tokens column when the window cannot hold its long form:
the output count alone, as in \"  123k\".")

(defvar claude-board-status-narrow 6
  "Characters of the Status column when the window cannot hold its long form:
the dot and four letters of the kind, as in \"● impl\".")

(defconst claude-board-optional-columns '(type model age context activity latest tokens where)
  "The columns `claude-board-visible-columns' can hide; Task stays.")

(defvar claude-board-visible-columns claude-board-optional-columns
  "The optional columns the board shows (symbols of
`claude-board-optional-columns').
A hidden column gives its width to Task.  Set from the settings page or `c' on
the board.")

(defun claude-board--columns ()
  "`claude-board-columns' that are visible, with Activity as wide as its strip is
now."
  (delq nil
        (mapcar (lambda (col)
                  (let ((key (intern (downcase (car col)))))
                    (cond ((and (memq key claude-board-optional-columns)
                                (not (memq key claude-board-visible-columns)))
                           nil)
                          ((equal (car col) "Activity")
                           (list (car col) (cadr col) (claude-board--activity-width) (cadddr col)))
                          (t col))))
                claude-board-columns)))

(defvar claude-board-narrow-chars 70
  "Under this many characters the board is Status in full and Task: a kind such
as \"watch\" is read whole, not cut to four letters.")

(defun claude-board-layout (chars)
  "Columns shown in a window CHARS wide, as (NAME CELL-INDEX WIDTH).
Under `claude-board-narrow-chars' only Status (long form) and Task are shown.
See `claude-board-columns' for what is dropped; Where goes first, then Status,
Activity and Tokens go to their short forms before any other column is dropped.
Task takes the spare width."
  (let ((cols (claude-board--columns)))
    (when (< chars claude-board-narrow-chars)
      (setq cols (seq-filter (lambda (col) (member (car col) '("Status" "Task"))) cols)))
    (cl-flet ((need () (+ (apply #'+ (mapcar #'caddr cols))
                          (* claude-board-column-gap (1- (length cols))))))
      ;; Where goes before anything else gives way, the long forms included
      (when (> (need) chars)
        (setq cols (seq-remove (lambda (col) (equal (car col) "Where")) cols)))
      (when (and (> (need) chars) (>= chars claude-board-narrow-chars))
        (setq cols (mapcar (lambda (col)
                             (let ((short (pcase (car col)
                                            ("Tokens" claude-board-tokens-narrow)
                                            ("Status" claude-board-status-narrow)
                                            ("Activity" claude-board-activity-cells))))
                               (if short (list (car col) (cadr col) (min short (caddr col)) (cadddr col)) col)))
                           cols)))
      (while (and (> (need) chars) (seq-some #'cadddr cols))
        (setq cols (remq (car (sort (seq-filter #'cadddr cols)
                                    (lambda (a b) (< (cadddr a) (cadddr b)))))
                         cols)))
      (let ((spare (max 0 (- chars (need)))))
        (mapcar (lambda (col)
                  (list (car col) (cadr col)
                        (if (equal (car col) "Task") (+ (caddr col) spare) (caddr col))))
                cols)))))

(defun claude-board-pixel-widths (layout body char &optional natural)
  "Pixel widths of the columns of LAYOUT that fill BODY pixels to the pixel.
CHAR is the pixel width of a character.  NATURAL, when given, holds for each
column the pixel width of its widest cell, or nil: a column other than Task
whose cells hold glyphs wider than a character (a fallback font, an emoji) is
widened to it, so they are not cut.  Task takes what is left; it keeps two
characters at least."
  (let* ((fixed (seq-map-indexed
                 (lambda (col index)
                   (if (equal (car col) "Task")
                       0
                     (max (* (caddr col) char) (or (nth index natural) 0))))
                 layout))
         (gaps (* claude-board-column-gap char (1- (length layout))))
         (rest (max (* 2 char) (- body gaps (apply #'+ fixed)))))
    (seq-map-indexed (lambda (col index)
                       (if (equal (car col) "Task") rest (nth index fixed)))
                     layout)))

(defun claude-board--body-pixels ()
  "Pixels a line of the board may fill: the body of its window, less one
character in a terminal, whose last column holds the truncation mark."
  (if-let* ((window (get-buffer-window nil t)))
      (- (window-body-width window t) (if (display-graphic-p (window-frame window)) (default-font-width) 1))
    (* 120 (default-font-width))))

(defun claude-board--edge ()
  "A space that fills the line to the window's edge.
In a terminal one column short: a line that fills the last column shows the
truncation mark there."
  (propertize " " 'display `(space :align-to ,(if (display-graphic-p) 'right '(- right 1)))))

(defun claude-board--chars ()
  "Width in characters of the board's window; 120 when it has none."
  (if-let* ((window (get-buffer-window nil t)))
      (floor (window-body-width window t) (default-font-width))
    120))

(defvar-local claude-board--height nil "Body height in lines of the window at the last redraw.")
(defvar-local claude-board--width nil"Body width in pixels of the window at the last redraw.")

(defun claude-board--clip (text width)
  "TEXT cut to WIDTH characters with an ellipsis."
  (truncate-string-to-width text width nil nil "…"))

;; A row pulses when its transcript grows (new activity), at most once a second a row
;; and never on the first draw that sees it.  It honours `widgetry-flash-style': nil turns it off.
;; pulse.el fades it, one row at a time (it supports no simultaneous pulses).

(defvar claude-board--seen (make-hash-table :test #'equal)
  "Transcript file to (SIZE . TIME of its last pulse).")

(defvar claude-board-pulse-interval 1.0 "Seconds between pulses of one row at most.")

(defface claude-board-pulse '((t :inherit highlight))
  "The start of a row's pulse; its background is set from the theme when it pulses."
  :group 'claude)

(defvar claude-board-pulse-iterations 10 "Steps of a row's fade.")
(defvar claude-board-pulse-delay 0.05 "Seconds between the steps of a row's fade.")
(defvar claude-board-pulse-strength 0.18 "Share of the accent in the start colour of the fade.")

(defun claude-board--pulse-color ()
  "The default background blended a little toward the accent, or nil without
colours."
  (let ((bg (ignore-errors (color-name-to-rgb (face-background 'default nil t))))
        (fg (ignore-errors (color-name-to-rgb (face-foreground 'font-lock-keyword-face nil t)))))
    (when (and bg fg)
      (apply #'color-rgb-to-hex
             (append (cl-mapcar (lambda (b f) (+ (* (- 1 claude-board-pulse-strength) b)
                                                 (* claude-board-pulse-strength f)))
                                bg fg)
                     '(2))))))

(defun claude-board--pulse-row (task)
  "Fade a faint accent out of the row of TASK over about half a second (pulse.el).
The cell of what it just did stays lit a little longer than the row."
  (save-excursion
    (goto-char (point-min))
    (when (text-property-search-forward
           'vtable-object task
           (lambda (a b) (equal (plist-get a :transcript) (plist-get b :transcript))))
      (let ((start (line-beginning-position 0)) (end (line-end-position 0))
            (color (claude-board--pulse-color))
            (pulse-flag t)
            (pulse-iterations claude-board-pulse-iterations)
            (pulse-delay claude-board-pulse-delay))
        ;; The GPU pulses the row when an app can (`board-row-region-pulse'); pulse.el otherwise.
        (unless (neomoon-apps-first 'board-row-region-pulse start end)
          (when color (set-face-background 'claude-board-pulse color))
          (pulse-momentary-highlight-region start end 'claude-board-pulse))
        (widgetry-activity-pulse start end)))))

(defun claude-board--pulse (tasks)
  "Pulse the rows of TASKS whose transcript grew since the last draw."
  (let ((now (float-time)))
    (dolist (task tasks)
      (when-let* ((file (plist-get task :transcript))
                  (attrs (file-attributes file)))
        (let* ((size (file-attribute-size attrs))
               (seen (gethash file claude-board--seen))
               (pulse (and seen (> size (car seen)) widgetry-flash-style
                           (> (- now (cdr seen)) claude-board-pulse-interval))))
          (puthash file (cons size (if (or pulse (null seen)) now (cdr seen)))
                   claude-board--seen)
          (when pulse
            (claude-board--pulse-row task)
            (neomoon-apps-run 'board-row-pulse task)))))))

;;; Row tags
;; Each row carries its task as a text property, tagged after the table is drawn:
;; the tag, not vtable's row lookup, tells every command which task point is on.

(defun claude-board--tag-rows (tasks start)
  "Tag each row of TASKS with its task, searching from START."
  (save-excursion
    (goto-char start)
    (dolist (task tasks)
      (when-let* ((match (text-property-search-forward 'vtable-object task #'eq)))
        (add-text-properties (prop-match-beginning match) (prop-match-end match)
                             (list 'claude-board-task task))))))

(defun claude-board--task-at-point ()
  "The task of the row at point, or nil (also on a blank line)."
  (or (get-text-property (point) 'claude-board-task)
      (and (not (bolp)) (eolp) (get-text-property (1- (point)) 'claude-board-task))))

(defface claude-board-container
  '((t :inherit (header-line bold) :extend t))
  "The divider line of a container on the board: a band across the window."
  :group 'claude)

(defface claude-board-session
  '((t :inherit bold :overline t :extend t))
  "The divider line of a session on the board: bold, a rule above it."
  :group 'claude)

(defun claude-board--parent-p (task)
  "Whether TASK is a parent drawn as a divider line: a container or a session."
  (memq (plist-get task :kind) '(container main)))

(defun claude-board--section-line (task &optional merged)
  "The divider line of the parent TASK: its name from column 0, a session's model
and status after it, in a face across the window, ending in a newline.  It
carries TASK and the row keymap, so RET and the row commands work on it.
MERGED says the session is its container's only one: its line takes the
container's band and stands for both."
  (let* ((session (eq (plist-get task :kind) 'main))
         (extra (and session
                     (delete "" (mapcar (lambda (col) (string-trim (substring-no-properties
                                                                    (or (nth col (claude-board--row task)) ""))))
                                        '(2 8)))))
         (line (concat (or (plist-get task :desc) "")
                       (and extra (propertize (concat "  " (string-join extra " · ")) 'face 'shadow))
                       (claude-board--edge)
                       "\n")))
    (add-face-text-property 0 (length line)
                            (if (and session (not merged)) 'claude-board-session 'claude-board-container) t line)
    (add-text-properties 0 (length line)
                         (list 'vtable-object task 'claude-board-task task
                               'keymap claude-board-row-map)
                         line)
    line))

(defun claude-board--sections (tasks start)
  "Insert the divider line of each parent among TASKS into the table drawn from
START, before the rows of its children.  The table holds the other TASKS, in
order, one line each after its header line."
  (save-excursion
    (goto-char start)
    (forward-line 1)
    (let ((rest tasks) (merged nil))
      (while rest
        (let ((task (pop rest)))
          (cond
           ((eq (plist-get task :kind) 'container)
            ;; a container of one session is drawn as that session's line alone
            (let ((own (seq-take-while (lambda (next) (not (eq (plist-get next :kind) 'container))) rest)))
              (setq merged (= 1 (seq-count (lambda (next) (eq (plist-get next :kind) 'main)) own)))
              (unless merged (insert (claude-board--section-line task)))))
           ((claude-board--parent-p task)
            (insert (claude-board--section-line task merged)))
           (t (forward-line 1))))))))

(defun claude-board--table (tasks layout)
  "Insert the table of TASKS with the columns of LAYOUT, as wide as the window in
pixels.  A container or session is no table row but a divider line across the
window (`claude-board--sections'); the columns are those of the rows under it."
  (let* ((all tasks)
         (tasks (seq-remove #'claude-board--parent-p tasks))
         (char (default-font-width))
         (cells (lambda (task spec)
                  (claude-board--fit (claude-board--cell task (cadr spec)) (caddr spec))))
         (natural (mapcar (lambda (spec)
                            (unless (equal (car spec) "Task")
                              (apply #'max 0 (mapcar (lambda (task)
                                                       (string-pixel-width (funcall cells task spec)
                                                                           (current-buffer)))
                                                     tasks))))
                          layout))
         (widths (claude-board-pixel-widths layout (claude-board--body-pixels) char natural))
         ;; Task is cut to its pixels by the table; this only keeps a long line short
         (layout (cl-mapcar (lambda (spec width)
                              (if (equal (car spec) "Task")
                                  (list (car spec) (cadr spec) (ceiling width char))
                                spec))
                            layout widths))
         (start (point)))
    (make-vtable
     ;; In a terminal a width in px is scaled by the table; there a pixel is a character
     :columns (cl-mapcar (lambda (col width)
                           (list :name (if (equal (car col) "Activity")
                                           (propertize (car col) 'help-echo
                                                       (concat "Activity, newest at the right: "
                                                               (substring-no-properties (claude-board--legend))))
                                         (car col))
                                 :width (if (display-graphic-p) (format "%dpx" width) width)))
                         layout widths)
     :objects tasks
     :getter (lambda (task col _table) (funcall cells task (nth col layout)))
     :separator-width claude-board-column-gap
     :sort-by nil :keymap claude-board-row-map :use-header-line nil)
    ;; The header rounds each column down a little: carry its face to the window's edge
    (save-excursion
      (goto-char start)
      (end-of-line)
      (insert (propertize (claude-board--edge) 'face 'header-line)))
    (claude-board--sections all start)
    (claude-board--tag-rows tasks start)
    (claude-board--mark-focus)))

;; The toggles away from their default show after the header hint: text a draw computes,
;; since a header line is evaluated at every redisplay (`claude-board--header-status').
(defvar-local claude-board--header-status nil "The toggle state as of the last draw.")

(defvar claude-board-heartbeat t
  "Non-nil shows the time since the largest stall and the error count in the label.
No spinner: the stall dot shows liveness, and a 4 Hz spinner redrew the mode
lines of the whole frame four times a second.")

(defvar neomoon-freeze-watch-largest-gap)
(declare-function claude-errwatch-count-1h "claude-errwatch")
(declare-function claude-errwatch-failed-count "claude-errwatch")
(defvar claude-board--heartbeat-string "" "The heartbeat as the header line shows it.")

(defun claude-board--heartbeat-text ()
  "The age of the largest stall and the error count, from memory."
  (concat (when-let* ((gap (bound-and-true-p neomoon-freeze-watch-largest-gap)))
            (format " largest stall %s (%.1f s)"
                    (claude-board--stall-age (- (float-time) (car gap))) (cdr gap)))
          (when-let* (((fboundp 'claude-errwatch-failed-count))
                      (n (claude-errwatch-count-1h))
                      ((> n 0)))
            (propertize (format " · %d Emacs error%s (1h)" n (if (= n 1) "" "s"))
                        'face (if (> (claude-errwatch-failed-count) 0) 'error 'warning)))))

(defun claude-board--stall-age (seconds)
  "SECONDS as 12s, 3m, 2h or 4d."
  (cond ((< seconds 60) (format "%ds" seconds))
        ((< seconds 3600) (format "%dm" (/ seconds 60)))
        ((< seconds 86400) (format "%dh" (/ seconds 3600)))
        (t (format "%dd" (/ seconds 86400)))))

(defun claude-board--heartbeat-tick (&optional window)
  "Rebuild the heartbeat; redraw WINDOW's mode line only when the text changed."
  (let ((string (claude-board--heartbeat-text)))
    (unless (equal-including-properties string claude-board--heartbeat-string)
      (setq claude-board--heartbeat-string string)
      (when window (force-mode-line-update)))))

(defun claude-board--heartbeat-frame (_snap)
  "Clock client: tick while the board is visible; non-nil to go on."
  (when-let* ((claude-board-heartbeat)
              (window (get-buffer-window "*claude-board*" t)))
    (with-selected-window window (claude-board--heartbeat-tick window))
    t))

(defun claude-board--header ()
  "The board's `header-line-format': none; its state goes to `neomoon-label-state'."
  (claude-header "Agent board" "RET/click/i detail · o transcript · t todo · TAB fold · z fold all · x stop · d latest · w Work page · gr redraw · ? help")
  (setq neomoon-label-state
        (append neomoon-label-state
                '((:eval claude-board--header-status)
                  (:eval (and claude-board-heartbeat claude-board--heartbeat-string)))))
  ;; the plan usage, where the frame has no tab bar to carry it
  (and (neomoon-usage-header-p) '(:eval (neomoon-usage-header))))

(defvar-local claude-board--signature nil "What the last draw showed, to skip a draw that would show the same.")

(defun claude-board--signature (tasks layout main running)
  "Everything the board shows, as data: equal data means a redraw would change
nothing.  TASKS are the rows, MAIN the Manager's, RUNNING the count of the quiet
line.
Call it inside a draw, where the rows are cached."
  (list layout (claude-board--pixels) running
          claude-board-visible-columns
          ;; a cmd task's fade changes faces only: its glance form says so
          (mapcar (lambda (task) (list (claude-board--row task) (claude-board--last-line task)
                                       (plist-get task :cmd)))
                  tasks)
          (and main (claude-board--context (plist-get main :transcript)))
          (and main (claude-board--homun-state main))
          claude-board--requests (claude-board--header-status)))

(defun claude-board--draw (&optional force)
  "Redraw the board, keeping point and every window's top on their task rows.
Nothing happens when what it shows is as it was, unless FORCE.
A draw asked for while one renders (a hook of a state change) waits for it
(`neomoon-view-draw')."
  (let* ((claude-board--role-files (make-hash-table :test #'equal))
         (all (append (claude-board--mains)
                      (let ((claude-board--finished t)) (claude-board--tasks)))) ; failed work too
         (fresh (or force (= (point-min) (point-max))))
         (inhibit-read-only t)
         (layout (claude-board-layout (claude-board--chars)))
         (claude-board--requests (claude-board--read-requests))
         (claude-board--rows (make-hash-table :test #'eq))
         ;; The tree of the rows shown, so a branch never hangs off a hidden session
         (needs (seq-filter (lambda (task) (claude-board--needs-cal-p task all)) all))
         ;; Every row as a tree: container, session, its agents, finished ones folded.
         ;; "All agents" comes first (RET: the feed of every agent), an app's `board-top-rows' above it
         (tasks (let ((tree (claude-board--tree all)))
                  ;; An app's queued agents (`board-queued-rows', a divider and the rows) come last
                  (append (if tree
                              (append (neomoon-apps-collect 'board-top-rows)
                                      (cons (list :kind 'container :all t :running t :desc "All agents") tree))
                            tree)
                          (apply #'append (neomoon-apps-collect 'board-queued-rows)))))
         (main (claude-board--main all))
         (running (claude-board--running-count all))
         (now (float-time))
         (waiting (and (boundp 'claude-approve-dir)
                       (ignore-errors
                         (claude-waiting-items claude-board--requests all
                                               (plist-get main :transcript) now))))
         (modes (and waiting (claude-waiting-modes now)))
         (signature (list (claude-board--signature tasks layout main running)
                          (claude-waiting-signature waiting modes now))))
    (when waiting (claude-waiting--alert waiting now))
    (setq claude-board--width (claude-board--pixels)
          claude-board--header-status (claude-board--header-status)
          ;; The header names the board and the Activity heading's help holds the legend
          mode-line-format nil)
    (claude-board--watch (current-buffer))
    (neomoon-apps-run 'board-watch)
    (claude-board--app-keys)
    (claude-touch) ; found current: the header's time and stale badge count from here
    (setq claude-stale-after (* 6 claude-board-interval))
    (if (and (not force) (equal-including-properties signature claude-board--signature))
        (progn (claude-board--peek-refresh) (claude-board--note-height)
               (claude-board--pulse tasks))
      (setq claude-board--signature signature)
      (when force (neomoon-view-reset))
      ;; Two nodes: the meters with the controls, and the table; a new row redraws only the table.
      (neomoon-view-draw
         (append
          (and waiting
               (list (list 'waiting (cons (< (claude-board--chars) claude-board-narrow-chars)
                                    (claude-waiting-signature waiting modes now))
                           (lambda () (claude-waiting-insert waiting modes now)))))
          (list
               (list 'meters (list (claude-board--chars)
                                   (and main (claude-board--context (plist-get main :transcript)))
                                   (and main (claude-board--homun-state main))
                                   (claude-board--compacting-p))
                     (lambda () (claude-board--meters main))))
          ;; An app's nodes go above the table (`board-head-node') and below it (`board-tail-node')
          (neomoon-apps-collect 'board-head-node)
          (list
               (list 'table (list layout claude-board--width claude-board-visible-columns
                                  claude-board--requests running
                                  (mapcar (lambda (task) (list (claude-board--row task)
                                                               (claude-board--last-line task)))
                                          tasks))
                     (lambda ()
                       (unless needs (claude-board--all-clear running))
                       (when tasks (claude-board--table tasks layout)))))
          (neomoon-apps-collect 'board-tail-node))
         #'funcall)
      ;; Only a first or forced draw puts point on the selected task: later ones keep it
      (when fresh (claude-board--goto-selected tasks))
      (claude-board--peek-apply)
      (claude-board--note-height)
      (claude-board--pulse tasks)
      (widgetry-activity-blink)
      (when fresh
        (dolist (w (get-buffer-window-list nil nil t))
          (neomoon-layout-point w (point)))))))

(defvar claude-board--last 0.0 "When `claude-board--refresh' last drew.")

(defun claude-board--refresh (buffer)
  (when (and (buffer-live-p buffer) (get-buffer-window buffer t))
    (setq claude-board--last (float-time))
    (with-current-buffer buffer (claude-board--draw))))

(defun claude-board-request-refresh ()
  "One redraw a second after the last, however many events ask for it."
  (neomoon-sched-after-idle
   0 (lambda () (when-let* ((board (get-buffer "*claude-board*"))) (claude-board--refresh board)))
   'board-refresh :wait (max 0.05 (- (+ claude-board--last 1.0) (float-time)))))

;; The timed redraw is a client of `neomoon-clock': it redraws a shown board every interval.
(defvar claude-board--mtimes nil "Transcript mtimes at the last timed read.")
(defun claude-board--frame (buffer)
  "The clock client of the board BUFFER: redraw it when its interval passed.
Return non-nil while the buffer lives."
  (when (buffer-live-p buffer)
    (let ((now (float-time)))
      (when (>= (- now (buffer-local-value 'claude-board--timer buffer)) claude-board-interval)
        (with-current-buffer buffer (setq claude-board--timer now))
        (if (not (get-buffer-window buffer t))
            (setq claude-board--data-stale t)
          (let ((before claude-board--data) (times (mapcar (lambda (task) (ignore-errors (file-attribute-modification-time (file-attributes (plist-get task :transcript))))) claude-board--data)))
            (unless (and claude-board--data-live before (equal times claude-board--mtimes)) ; no transcript grew: no read
              (when claude-board--data-live (setq claude-board--mtimes times) (claude-board--data-tick))
              (if (and before (equal before claude-board--data))
                  (with-current-buffer buffer (setq claude-board--timer (+ now (* 5 claude-board-interval))))
                (claude-board--refresh buffer)))))))
    t))

(defun claude-board--watch (buffer)
  "Have the clock redraw BUFFER every `claude-board-interval' seconds."
  (neomoon-clock-register 'claude-board-heartbeat #'claude-board--heartbeat-frame 1.0)
  (claude-board--data-start)
  (unless (buffer-local-value 'claude-board--timer buffer)
    (with-current-buffer buffer (setq claude-board--timer (float-time)))
    (neomoon-clock-register (cons 'claude-board buffer) (lambda (_snap) (claude-board--frame buffer)) claude-board-interval)))

(defun claude-board--task ()
  "The task of the row at point."
  (or (claude-board--task-at-point) (user-error "No task here")))

(declare-function neomoon-cockpit "neomoon-tools")
(declare-function claude-transcript-buffer "claude-transcript")
(autoload 'claude-settings "claude-settings" "Show the settings page." t)

(defun claude-board--kill-agent-transcripts (keep)
  "Kill the transcript buffers of agents other than the one in file KEEP: one is
open at a time."
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when (and (claude-transcript-buffer-p)
                 (stringp (claude-transcript-file))
                 (string-match-p "/subagents/" (claude-transcript-file))
                 (not (equal (claude-transcript-file) keep))
                 (not (get-buffer-window buffer t)))
        (kill-buffer buffer)))))

(autoload 'claude-agent-view-open "claude-agent-view")
(autoload 'claude-agent-view-leave "claude-agent-view" nil t)
(autoload 'claude-agent-view-focus-all "claude-agent-view" nil t)

(cl-defun claude-board-open ()
  "Show the transcript (claude-transcript viewer) of the task at point."
  (interactive)
  (claude-board--remember)
  (unless (claude-board--task)
    (claude-board-work)
    (cl-return-from claude-board-open))
  (when (neomoon-apps-first 'board-open (claude-board--task))
    (cl-return-from claude-board-open))
  (let ((file (plist-get (claude-board--task) :transcript)))
    (unless file (user-error "This task has no transcript"))
    ;; A subagent's transcript in the transcript window
    (when (string-search "/subagents/" file)
      (claude-agent-view-open file)
      (cl-return-from claude-board-open))
    (claude-agent-view-leave)
    (require 'claude-transcript nil t)
    (if (fboundp 'claude-transcript-open)
        ;; Into the window already showing a transcript, keeping the user's layout;
        ;; the default preset (neomoon-cockpit) only when there is none yet
        (if-let* ((window (seq-find (lambda (window)
                                      (with-current-buffer (window-buffer window)
                                        (claude-transcript-buffer-p)))
                                    (window-list nil 'no-minibuf))))
            (select-window (neomoon-layout-show (claude-transcript-buffer file) window))
          (neomoon-cockpit file))
      (user-error "claude-transcript is not loaded"))
    (claude-board--kill-agent-transcripts file)))

(defun claude-board-detail ()
  "Show the detail of the task at point: its tracker item and agent run."
  (interactive)
  (require 'claude-task-detail)
  (claude-board--remember)
  (pcase (plist-get (claude-board--task) :kind)
    ('container nil)
    ('cmd (neomoon-apps-run 'board-detail (claude-board--task)))
    ('done (let ((key (plist-get (claude-board--task) :key)))
             (setq claude-board--open-done (if (member key claude-board--open-done)
                                               (remove key claude-board--open-done)
                                             (cons key claude-board--open-done)))
             (claude-board--draw)))
    (_ (claude-task-detail-open (claude-board--task)))))

(cl-defun claude-board-focus ()
  "Focus every session panel on the row at point, in place.
A subagent's row shows it, the manager's brings the manager back; others act
as `claude-board-detail'."
  (interactive)
  (when (neomoon-apps-first 'board-line-open)
    (cl-return-from claude-board-focus))
  (let* ((task (claude-board--task))
         (file (plist-get task :transcript)))
    (cond ((plist-get task :all)
           (claude-board--remember)
           (claude-agent-view-focus-all))
          ((plist-get task :action) (funcall (plist-get task :action)))
          ((and (eq (plist-get task :kind) 'main) (eq (plist-get task :role) 'manager))
           (claude-board--remember)
           (claude-agent-view-leave))
          ((and file (string-search "/subagents/" file) (not (eq (plist-get task :kind) 'done)))
           (claude-board--remember)
           (claude-agent-view-open file))
          (t (claude-board-detail)))))

(cl-defun claude-board-stop ()
  "Stop the task at point: a headless one over its stream, else ask the manager."
  (interactive)
  (when (neomoon-apps-first 'board-line-stop)
    (cl-return-from claude-board-stop))
  (let ((task (claude-board--task)))
    (when (claude-confirm (if (plist-get task :stream)
                              (format "Stop %s? " (plist-get task :desc))
                            (format "Ask %s to stop %s? " claude-agent-name (plist-get task :desc))))
      (claude-tasks--stop task))))

(defun claude-board-open-todo ()
  "Show the todo heading the agent at point is linked to."
  (interactive)
  (claude-links-open-todo (plist-get (claude-board--task) :id)))

;;; The peek: TAB on a row shows what its agent said and did last, under the row

(defvar-local claude-board--peeks nil
  "The open peeks of this board: (KEY . TRANSCRIPT) of each task, newest first.")

(defvar-local claude-board--peek-shown nil
  "The peeks as the last `claude-board--peek-apply' showed them, to see a change.")

(defvar claude-board-peek-text-lines 4 "Lines of an agent's last output a peek shows.")

(defun claude-board--peek-key (task)
  "What names TASK across redraws, which rebuild its plist."
  (or (plist-get task :id) (plist-get task :transcript) (plist-get task :desc)))

(defun claude-board--peek-string (transcript)
  "The peek of the agent whose transcript is TRANSCRIPT as the lines under its
row: its last output wrapped to the window, then its last three tool calls, dim.
Read from the cache of `claude-agent-info-peek', never from the file here."
  (let* ((width (max 20 (- (claude-board--chars) 4)))
         (peek (and transcript (claude-agent-info-peek-cached transcript)))
         (text (and (plist-get peek :text)
                    (with-temp-buffer
                      (let ((fill-column width))
                        (insert (string-trim (plist-get peek :text)))
                        (fill-region (point-min) (point-max))
                        (last (split-string (buffer-string) "\n" t) claude-board-peek-text-lines)))))
         (lines (append (or text (list (if transcript "(no output yet)" "(no transcript)")))
                        (mapcar (lambda (tool) (concat "⚙ " tool)) (plist-get peek :tools)))))
    (propertize (mapconcat (lambda (line) (concat "\n  " (truncate-string-to-width line width nil nil "…")))
                           lines "")
                'face 'shadow)))

(defun claude-board--peek-data ()
  "The cached peek of every open one, to compare with what is shown."
  (mapcar (lambda (peek) (cons (car peek) (claude-agent-info-peek-cached (cdr peek)))) claude-board--peeks))

(defun claude-board--peek-apply ()
  "Show the open peeks under their rows and nothing else.  The rows are found by
the task tag of their text, so a redraw that rewrote the buffer is followed."
  (dolist (overlay (overlays-in (point-min) (point-max)))
    (when (overlay-get overlay 'claude-board-peek) (delete-overlay overlay)))
  (when claude-board--peeks
    (save-excursion
      (goto-char (point-min))
      (while-let ((match (text-property-search-forward
                          'claude-board-task nil (lambda (_nil value) value))))
        (when-let* ((peek (assoc (claude-board--peek-key (prop-match-value match)) claude-board--peeks)))
          (goto-char (prop-match-beginning match))
          (let* ((eol (line-end-position))
                 (overlay (make-overlay eol (min (1+ eol) (point-max)))))
            (overlay-put overlay 'claude-board-peek (car peek))
            (overlay-put overlay 'before-string (claude-board--peek-string (cdr peek)))
            (overlay-put overlay 'evaporate t))
          (goto-char (prop-match-end match))))))
  (setq claude-board--peek-shown (claude-board--peek-data)))

(defun claude-board--peek-refresh ()
  "Show the peeks again when what they hold changed, from the cache."
  (when (and (or claude-board--peeks claude-board--peek-shown)
             (not (equal claude-board--peek-shown (claude-board--peek-data))))
    (claude-board--peek-apply)))

(defun claude-board-fold-click (event)
  "Fold or open the child rows of the agent whose fold marker EVENT clicked."
  (interactive "e")
  (mouse-set-point event)
  (when-let* ((task (claude-board--task-at-point))
              ((plist-get task :children)))
    (claude-board-toggle-children task)))

(defvar claude-board-fold-map
  (let ((map (make-sparse-keymap)))
    (define-key map [mouse-1] #'claude-board-fold-click)
    map))

(defun claude-board--fold-marker (task)
  "TASK's ▸N or ⌄N fold marker, a button: mouse-1 folds or opens its child rows."
  (propertize (format "%s%d" (if (plist-get task :unfolded) "⌄" "▸") (plist-get task :children))
              'keymap claude-board-fold-map 'mouse-face 'highlight
              'help-echo "mouse-1 or TAB: fold or open the child rows"))

(defun claude-board-toggle-children (task)
  "Fold or open the child rows under the agent TASK, remembered per agent."
  (let ((id (plist-get task :id)))
    (setq claude-board--unfolded (if (member id claude-board--unfolded)
                                     (remove id claude-board--unfolded)
                                   (cons id claude-board--unfolded)))
    (claude-board--draw)))

(cl-defun claude-board-toggle-peek ()
  "Open or fold the peek under the row at point: its agent's last output (a few
lines, wrapped, dim) and its last three tool calls.  Other rows keep theirs."
  (interactive)
  (when (neomoon-apps-first 'board-line-fold)
    (cl-return-from claude-board-toggle-peek))
  (when-let* ((task (claude-board--task-at-point))
              ((plist-get task :children)))
    (claude-board-toggle-children task)
    (cl-return-from claude-board-toggle-peek))
  (let* ((task (or (claude-board--task-at-point) (user-error "No agent on this row")))
         (key (claude-board--peek-key task)))
    (setq claude-board--peeks
          (if (assoc key claude-board--peeks)
              (assoc-delete-all key claude-board--peeks)
            (cons (cons key (plist-get task :transcript)) claude-board--peeks)))
    ;; The one read outside the timer: a peek just opened has nothing cached yet
    (when-let* ((file (plist-get task :transcript))) (claude-agent-info-peek file))
    (claude-board--peek-apply)))

(declare-function claude-settings-set "claude-settings")

;;; Board toggles: the transient on `s', SPC m s and the ? menu

(defvar claude-board-toggles
  '(("h" claude-board-visible-columns "Activity history"
     "the board's Latest column shows each row's latest activity")
    ("t" claude-transcript-follow-preference "Tail transcripts"
     "a transcript opens following its newest entries")
    ("c" claude-compose-auto-open "Compose with main"
     "showing the main transcript also opens the compose box")
    ("d" claude-approve-auto-deny "Auto-deny"
     "every permission request is refused at once, telling the agent to use an MCP tool"))
  "The core switches of `claude-board-toggles-menu' as (KEY VARIABLE LABEL HELP).
Apps add theirs at `board-toggles' (a row may end with the FEATURE that
defines its variable), after the first row (`claude-board--toggle-rows').
HELP says what the switch does when it is on.  Each is applied and saved
through `claude-settings-set', like the Settings page; the activity history
is the Latest column of `claude-board-visible-columns'.")

(declare-function claude-settings--default-of "claude-settings")

(defun claude-board--toggle-rows ()
  "The rows of `claude-board-toggles' and the apps' rows, their features loaded."
  (let ((apps (neomoon-apps-data 'board-toggles)))
    (dolist (row apps) (when (nth 4 row) (require (nth 4 row) nil t)))
    (append (list (car claude-board-toggles)) apps (cdr claude-board-toggles))))

(defun claude-board--toggle-bool (var value)
  "Whether VALUE of VAR counts as on."
  (and (if (eq var 'claude-board-visible-columns) (memq 'latest value) value) t))

(defun claude-board--toggle-on-p (var)
  "Non-nil when the setting VAR is on."
  (claude-board--toggle-bool var (default-value var)))

(defun claude-board--toggle-changed ()
  "The rows of `claude-board-toggles' whose setting is not at its default."
  (dolist (feature '(claude-approve claude-compose claude-transcript))
    (require feature nil t))
  (require 'claude-settings)
  (seq-filter (lambda (row)
                (let ((var (nth 1 row)))
                  (and (boundp var)
                       (not (eq (claude-board--toggle-on-p var)
                                (claude-board--toggle-bool
                                 var (claude-settings--default-of var)))))))
              (claude-board--toggle-rows)))

(defun claude-board--header-status ()
  "The toggles that are not at their default, for the header line; \"\" when none."
  (if-let* ((rows (claude-board--toggle-changed)))
      (propertize (concat " · "
                          (mapconcat (lambda (row)
                                       (format "%s %s" (nth 2 row)
                                               (if (claude-board--toggle-on-p (nth 1 row)) "on" "off")))
                                     rows ", "))
                  'face 'warning)
    ""))

(defun claude-board--toggle-description (row)
  "The menu line of ROW: its label, whether it is on, and what it does."
  (format "%-19s %s  %s" (nth 2 row)
          (if (claude-board--toggle-on-p (nth 1 row))
              (propertize "on " 'face 'success)
            (propertize "off" 'face 'shadow))
          (propertize (nth 3 row) 'face 'shadow)))

(defun claude-board--toggle-command (row)
  "The command that flips ROW's setting, made once."
  (let ((name (intern (format "claude-board-toggle/%s" (nth 1 row))))
        (var (nth 1 row)))
    (unless (fboundp name)
      (defalias name
        (lambda ()
          (interactive)
          (require 'claude-settings)
          (if (eq var 'claude-board-visible-columns)
              (claude-board-toggle-activity-detail)
            (when (eq var 'claude-approve-auto-deny) (require 'claude-approve))
            (claude-settings-set var (not (default-value var)))))
        (format "Flip the setting `%s'." var)))
    name))

(defun claude-board--toggle-children (_prefix)
  "The suffixes of `claude-board-toggles-menu': a toggle for each row of
`claude-board-toggles'."
  (dolist (feature '(claude-approve claude-compose claude-transcript))
    (require feature nil t))
  (mapcar (lambda (row)
            (transient-parse-suffix
             'claude-board-toggles-menu
             (list (car row) (claude-board--toggle-command row)
                   :description (lambda () (claude-board--toggle-description row))
                   :transient t)))
          (seq-filter (lambda (row) (boundp (nth 1 row))) (claude-board--toggle-rows))))

;;;###autoload (autoload 'claude-board-toggles-menu "claude-board" nil t)
(transient-define-prefix claude-board-toggles-menu ()
  "The board's toggles, each with its state; a key flips it and the menu stays."
  [:class transient-column :description "Board toggles"
   :setup-children claude-board--toggle-children])

;; The Toggles button shows its key only while the key works; widgetry settles
;; that for the one button (`widgetry-button--sync'), never the whole board.
;; A reload keeps the hooks of the file it replaces: drop the ones an older version added.
(remove-hook 'window-selection-change-functions 'claude-board--key-refresh)
(dolist (hook '(evil-normal-state-entry-hook evil-insert-state-entry-hook
                evil-emacs-state-entry-hook evil-motion-state-entry-hook
                evil-visual-state-entry-hook))
  (remove-hook hook 'claude-board--key-refresh))

(defun claude-board--note-height ()
  "Remember what this draw was made for: the window's height."
  (setq claude-board--height (and (get-buffer-window nil t)
                                  (window-body-height (get-buffer-window nil t)))))

(defun claude-board-toggle-activity-detail ()
  "Show or hide the Latest column, each row's latest activity.
The choice is part of the setting `claude-board-visible-columns' and is kept."
  (interactive)
  ;; Setting it redraws the board
  (require 'claude-settings)
  (claude-settings-set 'claude-board-visible-columns
                       (if (memq 'latest claude-board-visible-columns)
                           (delq 'latest (copy-sequence claude-board-visible-columns))
                         (seq-filter (lambda (c) (or (eq c 'latest) (memq c claude-board-visible-columns)))
                                     claude-board-optional-columns))))

(defun claude-board-toggle-column ()
  "Ask which optional column to show or hide; the choice is a setting and is kept."
  (interactive)
  (require 'claude-settings)
  (let* ((keys '((?t "type" "Type" type) (?m "model" "Model" model) (?a "age" "Age" age)
                 (?c "context" "Context" context) (?v "activity" "Activity" activity) (?l "latest" "Latest" latest)
                 (?k "tokens" "Tokens" tokens) (?w "where" "Where" where)))
         (choice (read-multiple-choice
                  (format "Toggle column (shown: %s)"
                          (mapconcat #'symbol-name claude-board-visible-columns " "))
                  (mapcar (lambda (k) (list (car k) (cadr k))) keys)))
         (column (nth 3 (assq (car choice) keys))))
    (claude-settings-set 'claude-board-visible-columns
                         (seq-filter (lambda (c) (if (eq c column)
                                                     (not (memq c claude-board-visible-columns))
                                                   (memq c claude-board-visible-columns)))
                                     claude-board-optional-columns))))

(defvar claude-board-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'claude-board-focus)
    (define-key map (kbd "TAB") #'claude-board-toggle-peek)
    (define-key map "o" #'claude-board-open)
    (define-key map "d" #'claude-board-toggle-activity-detail)
    (define-key map "c" #'claude-board-toggle-column)
    (define-key map "w" #'claude-board-work)
    (define-key map "s" #'claude-board-toggles-menu)
    (define-key map "x" #'claude-board-stop)
    (define-key map "t" #'claude-board-open-todo)
    (define-key map "i" #'claude-board-detail)
    (define-key map "a" #'neomoon-activity-board)
    (define-key map "U" #'neomoon-updates)
    (neomoon-bind-common map #'revert-buffer)
    (define-key map "?" #'neomoon-menu-board)
    map))

(declare-function evil-define-key* "evil-core")
(defun claude-board--app-keys ()
  "Bind the keys apps declare at `board-keys', a list of (KEY . COMMAND)."
  (pcase-dolist (`(,key . ,command) (neomoon-apps-data 'board-keys))
    (define-key claude-board-mode-map (kbd key) command)
    (when (fboundp 'evil-define-key*)
      (evil-define-key* '(normal motion) claude-board-mode-map (kbd key) command))))

(with-eval-after-load 'evil
  (evil-define-key* '(normal motion) claude-board-mode-map
    (kbd "RET") #'claude-board-focus
    (kbd "TAB") #'claude-board-toggle-peek
    (kbd "o") #'claude-board-open
    (kbd "x") #'claude-board-stop
    (kbd "t") #'claude-board-open-todo
    (kbd "i") #'claude-board-detail
    (kbd "a") #'neomoon-activity-board
    (kbd "d") #'claude-board-toggle-activity-detail
    (kbd "c") #'claude-board-toggle-column
    (kbd "D") #'claude-board-stop
    (kbd "U") #'neomoon-updates
    (kbd "?") #'neomoon-menu-board)
  (evil-define-key* '(normal motion) claude-board-mode-map (kbd "w") #'claude-board-work
    (kbd "s") #'claude-board-toggles-menu)
  (neomoon-bind-leader 'claude-board-mode 'claude-board-mode-map
                     '(("u" . neomoon-updates) ("s" . claude-board-toggles-menu))))

;;;; C-j / C-k from any Neomoon buffer: select the next or previous agent on the board

(defun claude-board--other-row (direction)
  "In the board buffer: the position of the row DIRECTION (1 or -1) away from the
selected one, or nil."
  (let* ((window (get-buffer-window (current-buffer) t))
         (pos (if window (window-point window) (point)))
         (here (save-excursion (goto-char pos) (claude-board--task-at-point))))
    (save-excursion
      (goto-char pos)
      (let (found)
        (while (and (not found) (zerop (forward-line direction)))
          (let ((task (claude-board--task-at-point)))
            (when (and task (not (eq task here)) (plist-get task :transcript))
              (setq found (point)))))
        found))))

(defun claude-board--follow-selection (task)
  "Show TASK in the side agent view or the transcript window, if one is on screen;
no focus change."
  (let ((file (plist-get task :transcript))
        (agent (seq-some (lambda (w) (string-prefix-p "*stage agent-" (buffer-name (window-buffer w))))
                         (window-list nil 'never))))
    (save-selected-window
      (cond ((and file (string-search "/subagents/" file))
             (when agent
               (neomoon-apps-run 'stage-agent-open file)))
            ((and file
                  (require 'claude-transcript nil t)
                  (fboundp 'claude-transcript-open))
             (when-let* ((window (seq-find (lambda (w)
                                             (with-current-buffer (window-buffer w)
                                               (claude-transcript-buffer-p)))
                                           (window-list nil 'no-minibuf))))
               (neomoon-layout-show (claude-transcript-buffer file) window)))))))

(defun claude-board-select (direction)
  "Move the board's selected row DIRECTION (1 down, -1 up) from any buffer; no
focus change."
  (let ((buffer (get-buffer "*claude-board*")))
    (unless buffer (user-error "No board"))
    (with-current-buffer buffer
      (if-let* ((pos (claude-board--other-row direction)))
          (let ((window (get-buffer-window buffer t)))
            (goto-char pos)
            (when window
              (neomoon-layout-point window pos)
              (with-selected-window window (recenter nil) (redisplay)))
            (claude-board--remember)
            (when-let* ((task (claude-board--task-at-point)))
              (claude-board--follow-selection task)))
        (message "No %s agent" (if (> direction 0) "next" "previous"))))))

(defun claude-board-select-next ()
  "Select the next agent down the board, from any Neomoon buffer."
  (interactive)
  (claude-board-select 1))

(defun claude-board-select-previous ()
  "Select the previous agent up the board, from any Neomoon buffer."
  (interactive)
  (claude-board-select -1))

(defvar claude-board-select-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-j") #'claude-board-select-next)
    (define-key map (kbd "C-k") #'claude-board-select-previous)
    map))

(define-minor-mode claude-board-select-mode
  "C-j and C-k select the next and previous agent on the board."
  :lighter nil :keymap claude-board-select-mode-map)

(declare-function evil-define-minor-mode-key "evil-core")
(with-eval-after-load 'evil
  (evil-define-minor-mode-key '(normal motion insert) 'claude-board-select-mode
    (kbd "C-j") #'claude-board-select-next
    (kbd "C-k") #'claude-board-select-previous))

(defconst claude-board-select-modes
  '(claude-transcript-mode claude-compose-mode claude-board-mode neomoon-stage-mode
    claude-agent-mode claude-agent-tasks-mode
    claude-update-mode
    claude-events-mode)
  "Core's modes that get `claude-board-select-mode'.
Apps add theirs at `board-select-modes'.")

(defun claude-board--select-modes ()
  "The modes that get `claude-board-select-mode': core's and the apps'."
  (append claude-board-select-modes (neomoon-apps-data 'board-select-modes)))

(dolist (mode (claude-board--select-modes))
  (add-hook (intern (format "%s-hook" mode)) #'claude-board-select-mode))
(dolist (buffer (buffer-list))
  (with-current-buffer buffer
    (when (apply #'derived-mode-p (claude-board--select-modes))
      (claude-board-select-mode 1))
    (when (and (boundp 'claude-compose-mode) claude-compose-mode)
      (claude-board-select-mode 1))))

;; The throttle is per board (made once in `claude-board--watch-files').
(defvar-local claude-board--redraw nil "Throttled redraw of this board.")

;; A change of the window's width redraws the board, but never from inside the
;; hook: that runs during redisplay, where a redraw can change the window again
;; and call the hook again.  The hook only starts one idle timer, and the timer
;; redraws when the body width in pixels still differs from the last draw.
(defvar claude-board-resize-delay 0.1 "Idle seconds after a resize before the board redraws.")

(defun claude-board--pixels ()
  "Body width in pixels of the board's window, or nil without one."
  (when-let* ((window (get-buffer-window nil t)))
    (window-body-width window t)))

(defun claude-board--resized-p ()
  "Non-nil when the board's window is not as wide as at the last draw."
  (when-let* ((pixels (claude-board--pixels)))
    (or (not (eql pixels claude-board--width))
        (not (eql (window-body-height (get-buffer-window nil t))
                  claude-board--height)))))

(defun claude-board--resized (&rest _)
  "Schedule one redraw when the board's window changed width (a local
`window-size-change-functions' hook).  Nothing is drawn here."
  (when (claude-board--resized-p)
    (let ((buffer (current-buffer)))
      (neomoon-sched-after-idle
       claude-board-resize-delay (lambda () (claude-board--resize-redraw buffer))
       (cons 'board-resize buffer)))))

(defun claude-board--resize-redraw (buffer)
  "Redraw the board BUFFER if its window still differs from the last draw."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (claude-board--resized-p)
        (claude-board--draw)))))

(define-derived-mode claude-board-mode special-mode "Board"
  "What needs the user: approvals, alarms, agents stalled, failed or asking.
C-j/C-k select the next/previous agent (from any Neomoon buffer), RET or i its
detail, o its transcript, t the agent's todo, x or D stop (asks first),
d Latest column, c columns, TAB fold the last line, z fold all,
SPC m f gr redraw.  w opens the Work page, where every running agent is."
  (add-hook 'post-command-hook #'claude-board--remember nil t)
  (add-hook 'post-command-hook #'claude-board--follow-soon nil t)
  ;; A redraw keeps point and window starts on their task rows (`neomoon-view-call-keeping-point')
  (setq-local neomoon-view-id-function
              (lambda (pos) (plist-get (get-text-property pos 'claude-board-task) :transcript)))
  (setq-local bidi-paragraph-direction 'left-to-right bidi-inhibit-bpa t
              ;; One line per row at any width: a full-width window (the phone's) is not
              ;; caught by `truncate-partial-width-windows' and would wrap rows into fragments
              truncate-lines t)
  (add-hook 'window-size-change-functions #'claude-board--resized nil t)
  (setq-local revert-buffer-function (lambda (&rest _) (claude-board--draw t))
              header-line-format (claude-board--header)))

(defun claude-board--watch-files (buffer)
  "Redraw BUFFER, throttled, when files under the task directories change.
Once per buffer: a second call does nothing, so watches and throttles never pile
up."
  (unless (buffer-local-value 'claude-board--redraw buffer)
  (let ((redraw (timeout-throttled-func
                 (lambda () (claude-board--refresh buffer)) claude-board-throttle)))
    (with-current-buffer buffer
      (setq claude-board--redraw redraw)
      (dolist (dir (list claude-tasks-jobs-dir claude-tasks-watch-dir
                         (file-name-directory claude-tasks-ledger)
                         ;; A permission request shows as a wait in its row's activity
                         (expand-file-name "requests/" (bound-and-true-p claude-approve-dir))))
        (when (file-directory-p dir)
          (push (file-notify-add-watch dir '(change) (lambda (_) (funcall redraw)))
                claude-board--watches)))
      (add-hook 'kill-buffer-hook
                (lambda () (mapc #'file-notify-rm-watch claude-board--watches))
                nil t)))))

;;;###autoload
(defun claude-board ()
  "Show the running agents and jobs in a live table."
  (interactive)
  (let ((buffer (get-buffer-create "*claude-board*")))
    (with-current-buffer buffer
      (unless (derived-mode-p 'claude-board-mode)
        (claude-board-mode)
        (claude-board--watch-files buffer))
      (claude-board--draw))
    (pop-to-buffer buffer)))

;; A reload gives a board that is already open the header as it is now
(when-let* ((buffer (get-buffer "*claude-board*")))
  (with-current-buffer buffer
    (when (derived-mode-p 'claude-board-mode)
      (setq header-line-format (claude-board--header)))))

(autoload 'neomoon-updates "neomoon-updates" nil t)
(autoload 'neomoon-activity-board "neomoon-activity" nil t)

(provide 'claude-board)
;;; claude-board.el ends here
