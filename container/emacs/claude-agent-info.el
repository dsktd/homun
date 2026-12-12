;;; claude-agent-info.el --- What one background agent is doing, read from files that exist -*- lexical-binding: t -*-

;; The data behind the agent detail of the board (desktop and phone): the goal (the first
;; lines of its brief), the live state (model, elapsed, the current or last tool call, the last
;; lines of output), what it touched (worktrees and the commits it made) and its result.  It
;; comes from the agent's own transcript under the session's subagents directory and its row
;; of the links store; nothing is stored here.  `claude-agent-info-json' is the same plist for
;; the phone, through the API entry `agent info'.  `claude-agent-info-request' is the one
;; message the Stop and Message actions send to the manager.

;;; Code:

(require 'neomoon-paths)

(require 'subr-x)
(require 'seq)
(require 'json)
(require 'claude-agent)
(require 'claude-agent-usage)
(require 'claude-links)
(declare-function claude-compose--main-file "claude-compose")

(defconst claude-agent-info-id-regexp "\\`[a-f0-9]\\{8,40\\}\\'"
  "What an agent id looks like: the hex of its transcript's file name.")

(defconst claude-agent-info-ops '("stop" "message")
  "The operations a request to the manager may name.")

(defconst claude-agent-info-text-max 4000 "Longest text a Message request carries.")

(defvar claude-agent-info-goal-lines 8 "Lines of the brief shown as the goal.")
(defvar claude-agent-info-output-lines 6 "Lines of the last output shown.")
(defvar claude-agent-info-bytes 1500000 "Bytes read from the end of a transcript.")

(defun claude-agent-info--transcript (agent row)
  "The transcript file of AGENT (a row of the store, or nil), or nil."
  (let ((session (alist-get 'session row)))
    (car (claude-agent--glob
          (format "*/%s/subagents/agent-%s.jsonl" (if (stringp session) session "*") agent)))))

(defun claude-agent-info--text (content)
  "The text of a message CONTENT, a string or a list of blocks."
  (cond ((stringp content) content)
        ((listp content)
         (string-join (delq nil (mapcar (lambda (b) (and (listp b) (equal (alist-get 'type b) "text")
                                                         (alist-get 'text b)))
                                        content))
                      "\n"))))

(defun claude-agent-info--lines (text n)
  "The first N non-empty lines of TEXT, each at most 200 characters."
  (mapcar (lambda (l) (truncate-string-to-width l 200 nil nil "…"))
          (seq-take (seq-remove #'string-empty-p (mapcar #'string-trim (split-string (or text "") "\n"))) n)))

(defun claude-agent-info--time (stamp)
  "Epoch seconds of the ISO STAMP, or nil."
  (when-let* ((time (neomoon-data-iso-time stamp))) (floor time)))

(defvar claude-agent-info--consumed 0
  "Byte offset after the last whole line `claude-agent-info--records' read.")

(defconst claude-agent-info--lean-regexp
  (concat "\"type\":\"\\(?:tool_use\\|text\\)\"\\|"
          "\\[[^] \n]+\\(?: [^] \n]+\\)* [0-9a-f]\\{7,40\\}\\] ")
  "What a transcript line has to contain for `claude-agent-info--scan' to need it:
a tool call, a text block or a commit line.")

(defun claude-agent-info--records (file head &optional from lean)
  "The parsed records of FILE: the first one alone when HEAD, else the tail, or
those from byte FROM (a line start) to the end.  With LEAN only the lines
`claude-agent-info--lean-regexp' matches are parsed.  Sets
`claude-agent-info--consumed' to the offset after the last whole line, where the
next read can start."
  (let* ((size (file-attribute-size (file-attributes file)))
         (start (cond (head 0) (from (min from size)) (t (max 0 (- size claude-agent-info-bytes))))))
    (with-temp-buffer
      (insert-file-contents file nil start (if head (min size 65536) size))
      (when (and (> start 0) (not head) (not from)) (forward-line 1))
      (let (records (done (point)))
        (while (and (not (eobp)) (not (and head records)))
          (let* ((bol (point))
                 (end (line-end-position))
                 (rec (and (or (not lean) (re-search-forward claude-agent-info--lean-regexp end t))
                           (progn (goto-char bol)
                                  (ignore-errors (json-parse-buffer :object-type 'alist
                                                                    :array-type 'list
                                                                    :null-object nil))))))
            ;; A last line without its newline counts only once it parses
            (when (or (< end (point-max)) rec)
              (setq done (min (point-max) (1+ end))))
            (when (listp rec) (push rec records))
            (goto-char end))
          (forward-line 1))
        (setq claude-agent-info--consumed
              (+ start (- (position-bytes done) (position-bytes (point-min)))))
        (nreverse records)))))

(defun claude-agent-info--worktree (path)
  "\"WORKSPACE/REPO\" when PATH is inside a worktree under ~/claude, else nil."
  (let ((root (neomoon-root-dir)))
    (when (and (stringp path) (string-prefix-p root path))
      (let ((parts (split-string (substring path (length root)) "/" t)))
        (and (>= (length parts) 3) (not (string-prefix-p "." (car parts)))
             (concat (car parts) "/" (cadr parts)))))))

(defun claude-agent-info--scan (records)
  "(:tool :tools :pending :text :worktrees :commits :last-time) from the transcript
RECORDS; :tools are the last three tool calls, oldest first."
  (let (tool tools pending text trees commits last-time commit-ids)
    (dolist (rec records)
      (when-let* ((time (claude-agent-info--time (alist-get 'timestamp rec)))) (setq last-time time))
      (let* ((message (alist-get 'message rec))
             (content (and (listp message) (alist-get 'content message))))
        (when (and (listp content) (not (stringp content)))
          (dolist (item content)
            (when (listp item)
              (pcase (alist-get 'type item)
                ("tool_use"
                 (let ((input (alist-get 'input item)))
                   (setq tool (format "%s%s" (alist-get 'name item)
                                      (if-let* ((target (and (listp input) (claude-agent--target input))))
                                          (concat ": " target) ""))
                         pending (alist-get 'id item)
                         tools (last (append tools (list tool)) 3))
                   (when-let* ((tree (and (listp input)
                                          (claude-agent-info--worktree (alist-get 'file_path input)))))
                     (setq trees (cons tree (delete tree trees))))
                   (when (and (listp input) (stringp (alist-get 'command input))
                              (string-match "git +\\(?:-C +\\([^ ]+\\) +\\)?commit" (alist-get 'command input)))
                     (when-let* ((tree (claude-agent-info--worktree
                                        (and (match-string 1 (alist-get 'command input))
                                             (expand-file-name (match-string 1 (alist-get 'command input)))))))
                       (setq trees (cons tree (delete tree trees)))))))
                ("tool_result"
                 (when (equal (alist-get 'tool_use_id item) pending) (setq pending nil))
                 (let ((out (claude-agent-info--text (alist-get 'content item))))
                   (when (and (stringp out) (not (eq (alist-get 'is_error item) t)))
                     (let ((start 0))
                       (while (string-match "^\\[[^] \n]+\\(?: [^] \n]+\\)* \\([0-9a-f]\\{7,40\\}\\)\\] \\(.+\\)$" out start)
                         (let ((id (match-string 1 out)) (subject (match-string 2 out)))
                           (unless (member id commit-ids)
                             (push id commit-ids)
                             (push (format "%s %s" id (truncate-string-to-width subject 100 nil nil "…")) commits)))
                         (setq start (match-end 0)))))))
                ("text" (when (and (equal (alist-get 'role message) "assistant")
                                   (not (string-empty-p (string-trim (or (alist-get 'text item) "")))))
                          (setq text (alist-get 'text item))))))))))
    (list :tool tool :tools tools :pending (and pending t) :text text :worktrees (nreverse trees)
          :commits (nreverse commits) :last-time last-time)))

(defun claude-agent-info--model (records meta)
  (or (seq-some (lambda (rec) (let ((m (alist-get 'message rec)))
                                (and (listp m) (alist-get 'model m))))
                (reverse records))
      (alist-get 'model meta)))

(defun claude-agent-info--status (row meta)
  "running, done, failed or stopped, from the store's ROW or the META of the
transcript."
  (let ((s (alist-get 'status row)))
    (cond ((member s '("running" "done" "failed" "stopped")) s)
          ((eq (alist-get 'finished meta) t) "done")
          ((eq (alist-get 'finished meta) :false) "running")
          (t "unknown"))))

(defun claude-agent-info (agent &optional now)
  "The detail plist of AGENT, an id: :agent :title :status :model :start :elapsed
:goal :usage :tool :pending :output :worktrees :commits :result :known.  NOW is
the time for elapsed and for :usage, the (OUT IN RATE) of `claude-agent-usage'
\(default: now).  A missing transcript or row leaves its keys out; :known is nil
when neither exists."
  (unless (and (stringp agent) (string-match-p claude-agent-info-id-regexp agent))
    (signal 'wrong-type-argument (list 'claude-agent-id agent)))
  (let* ((row (claude-links-row agent))
         (file (claude-agent-info--transcript agent row))
         (meta (and file (claude-agent--json-file (concat (file-name-sans-extension file) ".meta.json"))))
         (head (and file (claude-agent-info--records file t)))
         (records (and file (claude-agent-info--records file nil)))
         (scan (and records (claude-agent-info--scan records)))
         (status (claude-agent-info--status row meta))
         (running (equal status "running"))
         (start (or (alist-get 'start row)
                    (claude-agent-info--time (alist-get 'timestamp (car head)))))
         (end (or (alist-get 'end row) (and (not running) (plist-get scan :last-time))))
         (brief (and head (let ((m (alist-get 'message (car head)))) (and (listp m) (claude-agent-info--text (alist-get 'content m))))))
         (output (and scan (claude-agent-info--lines (plist-get scan :text) 1000)))
         (result (and (not running)
                      (or (and scan (plist-get scan :text))
                          (alist-get 'summary row)))))
    (list :agent agent :known (and (or row file) t)
          :title (or (alist-get 'desc row) (alist-get 'description meta) agent)
          :status status
          :model (and records (claude-agent-info--model records meta))
          :start start
          :elapsed (and start (max 0 (floor (- (or end (floor (float-time (or now (current-time))))) start))))
          :goal (and brief (claude-agent-info--lines brief claude-agent-info-goal-lines))
          :usage (claude-agent-usage file running now)
          :tool (plist-get scan :tool) :pending (plist-get scan :pending)
          :output (and output (last output claude-agent-info-output-lines))
          :messages (plist-get (seq-find (lambda (task) (equal (plist-get task :id) agent))
                                         (ignore-errors
                                           (claude-tasks--background (claude-compose--main-file))))
                               :messages)
          :worktrees (plist-get scan :worktrees) :commits (plist-get scan :commits)
          :result (and result (truncate-string-to-width result 4000 nil nil "…")))))

(defun claude-agent-info-json (agent)
  "`claude-agent-info' of AGENT as JSON: lists become arrays, absent keys are
left out."
  (let ((info (claude-agent-info agent)) out)
    (while info
      (let ((key (pop info)) (value (pop info)))
        (when value
          (setq out (append out (list key (cond ((eq value t) t)
                                                ((consp value) (vconcat value))
                                                (t value))))))))
    (json-serialize out)))

;;; What an agent did, read as its transcript grows

(defvar claude-agent-info-where-ttl 30
  "Seconds an answer of `claude-agent-info-where' is kept before a
grown file is read again.")

(defvar claude-agent-info-peek-ttl 5
  "Seconds an answer of `claude-agent-info-peek' is kept before a grown file
is read again.")

(defvar claude-agent-info--incr (make-hash-table :test #'equal)
  "Transcript file -> plist of what it said so far: :size :mtime :offset :checked
:tools :text :trees :branch.  Shared by `claude-agent-info-where' and `-peek'.")

(defun claude-agent-info--merge (old records)
  "The state plist OLD with the transcript RECORDS (the new ones only) folded in."
  (let* ((scan (claude-agent-info--scan records))
         (trees (plist-get old :trees)))
    (dolist (tree (plist-get scan :worktrees))
      (setq trees (append (delete tree trees) (list tree))))
    (plist-put
     (plist-put
      (plist-put
       (plist-put (copy-sequence old) :trees trees)
       :tools (last (append (plist-get old :tools) (plist-get scan :tools)) 3))
      :text (or (plist-get scan :text) (plist-get old :text)))
     :branch (or (seq-some (lambda (rec) (let ((b (alist-get 'gitBranch rec)))
                                           (and (stringp b) (not (member b '("" "HEAD"))) b)))
                           (reverse records))
                 (plist-get old :branch)))))

(defun claude-agent-info--refresh (file now)
  "Read what FILE gained since the last read, and return its state plist.
Only the bytes after the last whole line already seen are read; a file that
shrank is read from its tail again.  Nothing is read when size and mtime are as
they were."
  (when-let* ((attrs (file-attributes file)))
    (let* ((size (file-attribute-size attrs))
           (mtime (file-attribute-modification-time attrs))
           (hit (gethash file claude-agent-info--incr)))
      (cond
       ((and hit (= size (plist-get hit :size)) (equal mtime (plist-get hit :mtime)))
        (plist-put hit :checked now))
       (t
        (let* ((grown (and hit (>= size (plist-get hit :offset))))
               (records (ignore-errors
                          (claude-agent-info--records file nil (and grown (plist-get hit :offset)) t)))
               (state (claude-agent-info--merge (if grown hit nil) records)))
          (puthash file (plist-put (plist-put (plist-put (plist-put state :size size) :mtime mtime)
                                              :offset claude-agent-info--consumed)
                                   :checked now)
                   claude-agent-info--incr)))))))

(defun claude-agent-info--state (file now ttl)
  "The state of FILE: the last one while the file is as it was or was checked
less than TTL seconds before NOW, else read again."
  (when-let* ((attrs (and (stringp file) (file-attributes file))))
    (let ((hit (gethash file claude-agent-info--incr)))
      (if (and hit (or (= (file-attribute-size attrs) (plist-get hit :size))
                       (< (- now (plist-get hit :checked)) ttl)))
          hit
        (claude-agent-info--refresh file now)))))

(defun claude-agent-info--where-of (state)
  (or (car (last (plist-get state :trees))) (plist-get state :branch)))

(defun claude-agent-info-where (file &optional now)
  "Where the agent of the transcript FILE works: \"WORKSPACE/REPO\" of its
newest worktree, else its git branch, else nil.  Only the bytes the file gained
are read, and not before `claude-agent-info-where-ttl' seconds passed \(NOW
defaults to the current time)."
  (claude-agent-info--where-of (claude-agent-info--state file (or now (float-time))
                                                         claude-agent-info-where-ttl)))

(defun claude-agent-info--peek-of (state)
  (and state (list :text (plist-get state :text) :tools (plist-get state :tools))))

(defun claude-agent-info-peek (file &optional now)
  "(:text :tools) of the transcript FILE: the last output text and the last three
tool calls, nil for a file that is not there.  Only the bytes the file gained
are read, and not before `claude-agent-info-peek-ttl' seconds passed \(NOW
defaults to the current time)."
  (claude-agent-info--peek-of (claude-agent-info--state file (or now (float-time))
                                                        claude-agent-info-peek-ttl)))

(defun claude-agent-info-peek-cached (file)
  "`claude-agent-info-peek' of FILE from what was read so far; no file access."
  (claude-agent-info--peek-of (gethash file claude-agent-info--incr)))

;;; The request to the manager

(defun claude-agent-info-request (op agent &optional text from)
  "The (ALARM . MESSAGE) that asks the manager to do OP to AGENT, an id from the
store.  OP is \"stop\" or \"message\" (with TEXT).  The message is a JSON object
of exactly {op, agent, from[, text]}: the manager acts on the named agent and
nothing else.  FROM labels the sender, \"cockpit\" or \"device:NAME\".  The
manager acts only on a request that came over the bus as the user's (the user's
Neomoon or a paired device); one sent from a container role is refused."
  (unless (member op claude-agent-info-ops) (error "Unknown agent operation %s" op))
  (unless (and (stringp agent) (string-match-p claude-agent-info-id-regexp agent))
    (error "Not an agent id: %s" agent))
  (unless (claude-links-row agent) (error "Agent %s is not in the links store" agent))
  (when (equal op "message")
    (unless (and (stringp text) (not (string-empty-p (string-trim text)))
                 (<= (string-bytes text) claude-agent-info-text-max))
      (error "A message is 1 to %d bytes" claude-agent-info-text-max)))
  (cons (concat "agent-" op)
        (json-serialize (append (list :op op :agent agent :from (or from "cockpit")) (and (equal op "message") (list :text text))))))

(provide 'claude-agent-info)
;;; claude-agent-info.el ends here
