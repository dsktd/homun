;;; claude-links.el --- Agents tied to tasks: the links store and its events -*- lexical-binding: t -*-

;; An agent is linked to a task for as long as it runs: a heading of the main
;; session's todos (`claude-todos-file') or a tracker item.  The links are in
;; `claude-links-file', one JSON row per agent, written only by the
;; claude-task-links script; this file tells it what happened and reads the rows.
;;
;; The events come from what is on disk already: the main session's transcript
;; (the background agents `claude-tasks--background' finds) and the streams of
;; headless sessions (`task_started' and `task_notification' lines).  Every
;; `claude-links-interval' seconds the agents found are compared with the store:
;; a running agent without a row starts a link, an ended one with an open row
;; ends it.  Nothing is remembered here, so a restart of Emacs repeats nothing.
;;
;; `claude-links-open-todo' goes from an agent to its heading, and the
;; homun-agent: links the script writes into the heading's :AGENT: property
;; come back with `claude-links-open-agent'.

(require 'neomoon-paths)
(require 'neomoon-sched)
(require 'neomoon-dir)
(require 'claude)
(require 'claude-agent)
(require 'claude-tasks)
(require 'claude-todos)
(require 'ol)
(declare-function claude-board-request-refresh "claude-board")
(declare-function org-back-to-heading "org")
(defvar claude-links--drawn nil "Stamp of the store at the last redraw it asked for.")
(defvar claude-links-changed-hook nil "Run after the writer changed the store.")

(defvar claude-links-file (neomoon-service-file "tasks/links.jsonl")
  "The links store: one JSON row per agent.")

(defvar claude-links-command nil
  "The writer of the store, as a command; nil for the script of this Elisp's
checkout.
It reads events from stdin, one JSON object per line.")

(defun claude-links--command ()
  "The command of the writer: the script next to this library's directory.
Found when called, so the two always come from one checkout."
  (or claude-links-command
      (list "python3"
            (expand-file-name "../claude-task-links"
                              neomoon-cockpit-dir)
            "apply")))

(defvar claude-links-stream-globs (list (neomoon-service-file "*/stream/stream.jsonl")
                                    (neomoon-service-file "x1/stream.jsonl"))
  "Where the brokers of headless sessions write their streams.")

(defvar claude-links-interval 10 "Seconds between two comparisons of the agents with the store.")

;;; The store

(defvar claude-links--rows nil "(MTIME . TABLE): the store as last read, agent id to its row.")

(defun claude-links-rows ()
  "The store as a hash table of agent id to its row (an alist); read when it
changed."
  (let ((mtime (file-attribute-modification-time (file-attributes claude-links-file))))
    (unless (and claude-links--rows (equal mtime (car claude-links--rows)))
      (let ((table (make-hash-table :test #'equal)))
        (when mtime
          (with-temp-buffer
            (insert-file-contents claude-links-file)
            (while (not (eobp))
              (when-let* ((row (ignore-errors
                                 (json-parse-string
                                  (buffer-substring (point) (line-end-position))
                                  :object-type 'alist :array-type 'list :null-object nil))))
                (puthash (alist-get 'agent row) row table))
              (forward-line 1))))
        (setq claude-links--rows (cons mtime table))))
    (cdr claude-links--rows)))

(defun claude-links-row (agent)
  "The row of the agent with id AGENT, or nil."
  (gethash agent (claude-links-rows)))

;;; Agents of headless streams

(defvar claude-links--streams (make-hash-table :test #'equal)
  "Stream FILE -> (OFFSET . TASKS): the bytes read so far and agent id to plist.")

(defun claude-links--stream-entry (entry tasks)
  "Record in TASKS what the stream ENTRY says about an agent."
  (let-alist entry
    (pcase .subtype
      ((and "task_started" (guard (equal .task_type "local_agent")))
       (puthash .task_id (list :id .task_id :status 'running :session .session_id
                               :desc (or .description (format "agent %s" .task_id))
                               :task (claude-tasks--task-id .prompt))
                tasks))
      ;; A stream is rotated, so the start of an agent may be gone: its end still counts
      ("task_notification"
       (puthash .task_id
                (append (list :id .task_id :summary .summary :session .session_id
                              :status (pcase .status
                                        ("completed" 'done) ("failed" 'failed) (_ 'stopped)))
                        (gethash .task_id tasks))
                tasks)))))

(defun claude-links--stream-agents (file)
  "The agents the headless stream FILE has named so far, as task plists."
  (let* ((fresh (lambda () (puthash file (cons 0 (make-hash-table :test #'equal))
                                    claude-links--streams)))
         (state (or (gethash file claude-links--streams) (funcall fresh))))
    (when (< (or (file-attribute-size (file-attributes file)) 0) (car state))
      (setq state (funcall fresh)))
    (setcar state (claude-tasks--tail
                   file (car state) "\"task_started\"\\|\"task_notification\""
                   (lambda (entry) (claude-links--stream-entry entry (cdr state)))))
    (hash-table-values (cdr state))))

;;; Events

(defun claude-links--agents ()
  "Every agent the main session's transcript and the headless streams name."
  (append
   (when-let* ((id (claude-main-session-id))
               (main (claude-agent--session-transcript id)))
     (seq-filter (lambda (task) (eq (plist-get task :kind) 'agent))
                 (claude-tasks--background main)))
   (seq-mapcat #'claude-links--stream-agents
               (seq-mapcat (lambda (glob) (file-expand-wildcards (expand-file-name glob)))
                           claude-links-stream-globs))))

(defun claude-links--transcript (agent)
  "The transcript file of the agent with id AGENT, or nil."
  (car (claude-agent--glob (format "*/*/subagents/agent-%s.jsonl" agent))))

(defun claude-links-events (agents)
  "The events that bring the store up to date with AGENTS, a list of task plists.
A running agent the store does not know starts; one that ended while its row
is open ends.  An agent that ended before it was ever stored is left out."
  (let ((todos (claude-todos-file))
        ;; One stat of the store for all agents, not one per agent
        (rows (claude-links-rows)))
    (seq-keep
     (lambda (task)
       (let* ((id (plist-get task :id))
              (row (gethash id rows))
              (status (plist-get task :status))
              (time (lambda (key) (and (plist-get task key) (floor (plist-get task key))))))
         (cond
          ((and (null row) (eq status 'running))
           `((event . "start") (agent . ,id) (desc . ,(plist-get task :desc))
             (task . ,(plist-get task :task)) (at . ,(funcall time :started))
             (session . ,(plist-get task :session)) (todos . ,todos)))
          ((and row (null (alist-get 'end row)) (not (eq status 'running)))
           `((event . "end") (agent . ,id) (status . ,(symbol-name status))
             (at . ,(funcall time :ended)) (summary . ,(plist-get task :summary))
             (transcript . ,(claude-links--transcript id)) (todos . ,todos))))))
     agents)))

(defvar claude-links--process nil "The running writer, or nil.")

(defun claude-links--stamp (file)
  "(MTIME . SIZE) of FILE, or nil."
  (when-let* ((attributes (file-attributes file)))
    (cons (file-attribute-modification-time attributes) (file-attribute-size attributes))))

(defconst claude-links--paths-age 60
  "Seconds the paths of `claude-links--paths' are kept while the pin, the store
and the sessions are unchanged: a new stream is noticed within that.")

(defvar claude-links--paths nil
  "(TIME KEY . FILES): the files found by globbing, at TIME for KEY, the stamps
of the pin, the store and the sessions directory.")

(defun claude-links--paths (key)
  "The main transcript, the streams and the project directory of each session
with an open row (a new transcript there is what ends its agents); globbed
again only when KEY changed or the last glob is old."
  (if (and (equal key (cadr claude-links--paths))
           (< (- (float-time) (car claude-links--paths)) claude-links--paths-age))
      (cddr claude-links--paths)
    (let ((files (append
                  (when-let* ((id (claude-main-session-id)))
                    (ensure-list (claude-agent--session-transcript id)))
                  (seq-mapcat #'claude-agent-glob claude-links-stream-globs)
                  (let (dirs)
                    (maphash (lambda (_ row)
                               (when-let* (((null (alist-get 'end row)))
                                           (session (alist-get 'session row))
                                           (file (claude-agent--session-transcript session)))
                                 (push (file-name-directory file) dirs)))
                             (claude-links-rows))
                    (delete-dups dirs)))))
      (cddr (setq claude-links--paths (cons (float-time) (cons key files)))))))

(defun claude-links--inputs ()
  "The mtime and size of everything a comparison reads, one stat each.
Equal from one call to the next while nothing it reads changed: the pin, the
store, the sessions, and `claude-links--paths'."
  (let ((key (mapcar #'claude-links--stamp
                     (list claude-main-session-file claude-links-file claude-tasks-sessions-dir))))
    (cons key (mapcar #'claude-links--stamp (claude-links--paths key)))))

(defvar claude-links--synced nil
  "`claude-links--inputs' at the last comparison: equal inputs need none.")

(defun claude-links-sync ()
  "Send the writer what changed since the store was written; redraw the board
after.  Nothing is read again while `claude-links--inputs' is unchanged."
  (unless (or (process-live-p claude-links--process)
              (equal claude-links--synced
                     (setq claude-links--synced (claude-links--inputs))))
    (when-let* ((events (append (claude-links-events (claude-links--agents))
                                ;; no agent: the writer only reaps lost sessions' rows
                                (and (seq-some (lambda (row) (null (alist-get 'end row)))
                                               (hash-table-values (claude-links-rows)))
                                     '(((event . "reap")))))))
      (setq claude-links--process
            (make-process
             :name "claude-task-links" :noquery t :buffer nil :connection-type 'pipe
             :command (claude-links--command)
             :sentinel (lambda (process _event)
                         (unless (process-live-p process)
                           (let ((stamp (claude-links--stamp claude-links-file)))
                             (unless (equal stamp claude-links--drawn)
                               (setq claude-links--drawn stamp)
                               (run-hooks 'claude-links-changed-hook)
                               (when (fboundp 'claude-board-request-refresh)
                                 (claude-board-request-refresh))))))))
      (process-send-string
       claude-links--process
       (mapconcat (lambda (event)
                    (concat (json-serialize (seq-filter #'cdr event)) "\n"))
                  events))
      (process-send-eof claude-links--process))))

(defun claude-links-start ()
  "Compare the agents with the store every `claude-links-interval' seconds."
  (neomoon-sched-cancel 'claude-links)
  ;; The phone has no python3 and no local agents: no writer, no timer.
  (when (executable-find (car (claude-links--command)))
    (neomoon-sched-every claude-links-interval
                         (lambda () (with-demoted-errors "claude-links: %S" (claude-links-sync)))
                         'claude-links)))

(unless noninteractive (claude-links-start))

;;; Between an agent and its heading

(defun claude-links-open-todo (agent)
  "Show the todo heading the agent with id AGENT is linked to."
  (claude-todos)
  (let ((found (save-excursion
                 (goto-char (point-min))
                 (and (search-forward (format "[[homun-agent:%s]]" agent) nil t)
                      (progn (org-back-to-heading t) (point))))))
    (unless found
      (user-error "No todo is linked to this agent%s"
                  (if-let* ((row (claude-links-row agent))
                            ((equal (alist-get 'kind row) "tracker")))
                      (format " (tracker item %s)" (alist-get 'task row))
                    "")))
    (goto-char found)
    (org-fold-show-context 'agenda)
    (recenter 2)))

(declare-function claude-transcript-open "claude-transcript")

(defun claude-links-open-agent (agent &optional _prefix)
  "Go to the board's row of the agent with id AGENT, or open its transcript without
one."
  (let* ((board (get-buffer "*claude-board*"))
         (window (and board (get-buffer-window board)))
         (row (and window
                   (with-selected-window window
                     (goto-char (point-min))
                     (text-property-search-forward
                      'claude-board-task agent
                      (lambda (id task) (equal id (plist-get task :id))))))))
    (cond
     (row (select-window window)
          (goto-char (prop-match-beginning row)))
     ((claude-links--transcript agent)
      (require 'claude-transcript)
      (claude-transcript-open (claude-links--transcript agent)))
     (t (user-error "Agent %s has no row and no transcript" agent)))))

(org-link-set-parameters "homun-agent" :follow #'claude-links-open-agent)

(provide 'claude-links)
;;; claude-links.el ends here
