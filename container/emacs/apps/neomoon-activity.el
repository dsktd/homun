;;; neomoon-activity.el --- What one agent is looking at, live -*- lexical-binding: t -*-

;; The `*homun: activity*' buffer follows one agent (the main session by default, or one picked on
;; the board or in an agent's detail) and lists each tool call the moment its transcript line is
;; written: Read with the file and lines, Edit and Write with a short diff, Grep and Glob with the
;; hit count, Bash with its description and command, web fetches and MCP calls; any other tool
;; with its name, so nothing is dropped.  The newest call that names a file is shown in the preview
;; buffer `*homun: activity file*': the region of that file, from the buffer visiting it when there
;; is one (a mirror of what Emacs has), else the file, else the text the transcript carries (the
;; phone has no files).  The feed is grouped in turns (a header with the local time, the
;; prompt's first words, the tool count and duration; older turns folded, TAB folds or opens);
;; an entry has a status and duration column, its headline, the whole command wrapped and the
;; first line of its output.  Durations are the tool_result's timestamp minus the tool_use's.
;; RET opens the full input and output in a buffer, `f' the file at its line.
;;
;; The events are read here, independently of the transcript view: `neomoon-activity-entries' turns
;; transcript records into entries, `neomoon-activity-step' adds one record to a state.  A local
;; transcript is followed with file-notify, reading only the bytes added; on the phone the main
;; session's file is the one the gateway streams, and a background agent's entries come from the
;; API entry `agent activity', fetched again whenever a glance record arrives.  The seconds of a running entry turn
;; with the shared spinner timer of the stream row, only while the feed is visible.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'time-date)
(require 'filenotify)
(require 'text-property-search)
(require 'neomoon-view)
(require 'neomoon-clock)
(require 'neomoon-apps)

(declare-function widgetry-click-bind "widgetry-click")
(declare-function claude-transcript-stream--spin-ensure "claude-transcript-stream")
(declare-function claude-compose--main-file "claude-compose")
(declare-function claude-transcript-resolve-speaker "claude-transcript")
(declare-function claude-board--task "claude-board")
(declare-function claude-board--tasks "claude-board")
(declare-function claude-agent-info--transcript "claude-agent-info")
(declare-function claude-links-row "claude-links")
(declare-function claude-remote-transcript-file "claude-remote")
(declare-function claude-remote-act "claude-remote")
(declare-function claude-remote-home-api-body "claude-remote-home")
(declare-function neomoon-layout-detail-open "neomoon-layout")
(declare-function neomoon-layout-detail-back "neomoon-layout")
(declare-function neomoon-layout-width-class "neomoon-layout")
(declare-function neomoon-layout-beside "neomoon-layout")
(declare-function neomoon-bind-common "claude")
(defvar claude-agent-name)
(defvar claude-agent-emoji)
(defvar claude-remote-record-functions)

(defgroup neomoon-activity nil "The live feed of one agent's tool calls." :group 'convenience)

(defvar neomoon-activity-max 200 "Entries kept in the feed; older ones are dropped from the top.")
(defvar neomoon-activity-backlog 400000 "Bytes of a transcript read when the feed opens.")
(defvar neomoon-activity-all-max 300 "Entries kept in the merged feed of all agents.")
(defvar neomoon-activity-all-backlog 100000 "Bytes read from each transcript when the merged feed opens.")
(declare-function claude-board--mains "claude-board")
(defvar neomoon-activity--focus-all nil "Non-nil while the board's \"All agents\" row is the focus.")
(defvar neomoon-activity-diff-lines 6 "Diff lines shown under an Edit or Write.")
(defvar neomoon-activity-context 12 "Lines of the file shown above and below the focus.")

(defconst neomoon-activity-buffer "*homun: activity*")
(defconst neomoon-activity-preview-buffer "*homun: activity file*")

(defface neomoon-activity-tool '((t :inherit font-lock-keyword-face)) "The tool name of an entry.")
(defface neomoon-activity-running '((t :inherit shadow)) "An entry whose result has not come yet.")
(defface neomoon-activity-error '((t :inherit error)) "An entry whose tool failed.")
(defface neomoon-activity-command '((t :inherit fixed-pitch)) "The command of a Bash entry.")
(defface neomoon-activity-output '((t :inherit shadow)) "The output line of an entry.")
(defface neomoon-activity-header '((t :inherit (bold shadow))) "A turn's header line.")
(defface neomoon-activity-ok '((t :inherit success)) "The status mark of a finished entry.")
(defface neomoon-activity-focus '((t :inherit region :extend t)) "The lines the agent is on, in the preview.")

;;;; Parsing: records to entries

(defun neomoon-activity--get (alist &rest keys)
  "The value at KEYS, a path of symbols, in the parsed JSON ALIST."
  (while (and keys (listp alist))
    (setq alist (alist-get (pop keys) alist)))
  (and (null keys) alist))

(defun neomoon-activity--clip (s n)
  (truncate-string-to-width (string-trim (replace-regexp-in-string "[\n\t ]+" " " (or s ""))) n nil nil "…"))

(defun neomoon-activity--short (file)
  "FILE as the feed names it: its file name; the row's help-echo has the full path."
  (and (stringp file) (file-name-nondirectory (directory-file-name file))))

(defun neomoon-activity--mcp (name)
  "\"server tool\" of the MCP tool NAME, or nil when NAME is no MCP tool."
  (when (string-match "\\`mcp__\\(?:plugin_[^_]+_\\)?\\(.+?\\)__\\(.+\\)\\'" name)
    (format "%s %s" (match-string 1 name) (match-string 2 name))))

(defun neomoon-activity--brief (input)
  "The first string values of INPUT, short, for tools the feed has no rule for."
  (neomoon-activity--clip
   (mapconcat (lambda (cell) (if (stringp (cdr cell)) (cdr cell) (format "%s" (cdr cell))))
              (seq-take (seq-filter (lambda (c) (atom (cdr c))) input) 2) " · ")
   80))

(defun neomoon-activity--lines (s) (and (stringp s) (split-string s "\n")))

(defun neomoon-activity--epoch (ts)
  "The Unix time (a float) of the ISO 8601 string TS, or nil."
  (and (stringp ts)
       (string-match "\\`\\([0-9]+\\)-\\([0-9]+\\)-\\([0-9]+\\)T\\([0-9]+\\):\\([0-9]+\\):\\([0-9]+\\)\\(\\.[0-9]+\\)?" ts)
       (let ((n (lambda (i) (string-to-number (match-string i ts))))
             (fraction (if (match-string 7 ts) (string-to-number (concat "0" (match-string 7 ts))) 0.0)))
         ;; transcript timestamps are UTC ("Z")
         (+ fraction (float-time (encode-time (list (funcall n 6) (funcall n 5) (funcall n 4)
                                                    (funcall n 3) (funcall n 2) (funcall n 1)
                                                    nil -1 0)))))))

(defvar claude-transcript--tool-rows)

(defun neomoon-activity--headline (name input)
  "The headline of tool NAME with INPUT as the transcript's settled row has it
\(its glyph and text), or nil when that row has no renderer for it."
  (ignore-errors
    (require 'claude-transcript-toolrows)
    (require 'claude-transcript-tools)
    (when-let* ((entry (or (assoc name claude-transcript--tool-rows)
                           (and (string-prefix-p "mcp__" name)
                                (assoc "mcp__" claude-transcript--tool-rows))))
                (text (funcall (nth 2 entry) name input nil)))
      (concat (nth 1 entry) " " text))))

(defun neomoon-activity--use (block time &optional ts turn)
  "The entry of the tool_use BLOCK at TIME (a string), started at TS (Unix time),
in TURN, a plist (:n :label :start)."
  (let* ((name (or (alist-get 'name block) "?"))
         (in (alist-get 'input block))
         (file (or (alist-get 'file_path in) (alist-get 'notebook_path in)))
         (e (list :id (alist-get 'id block) :tool name :time time :title nil :file file
                  :line nil :end nil :diff nil :preview nil :pline nil :status "running" :hits nil
                  :ts ts :dur nil :out nil :turn (plist-get turn :n) :tlabel (plist-get turn :label)
                  :tstart (plist-get turn :start))))
    (pcase name
      ("Read" (let ((off (alist-get 'offset in)) (lim (alist-get 'limit in)))
                (setq e (plist-put e :line (or off 1)))
                (setq e (plist-put e :pline (or off 1)))
                (when lim (setq e (plist-put e :end (+ (or off 1) lim -1))))))
      ("Edit" (setq e (plist-put e :diff (vconcat (mapcar (lambda (l) (concat "-" l)) (neomoon-activity--lines (alist-get 'old_string in)))
                                                 (mapcar (lambda (l) (concat "+" l)) (neomoon-activity--lines (alist-get 'new_string in))))))
              (setq e (plist-put e :preview (alist-get 'new_string in))))
      ("Write" (let ((lines (neomoon-activity--lines (alist-get 'content in))))
                 (setq e (plist-put e :diff (vconcat (mapcar (lambda (l) (concat "+" l)) lines))))
                 (setq e (plist-put e :preview (alist-get 'content in)))
                 (setq e (plist-put e :line 1)) (setq e (plist-put e :pline 1))
                 (setq e (plist-put e :end (length lines))))))
    (if (member name '("Bash" "bash"))
        (setq e (plist-put (plist-put e :cmd (alist-get 'command in))
                           :headline (alist-get 'description in)))
      (setq e (plist-put e :headline (neomoon-activity--headline name in))))
    (plist-put e :title
               (pcase name
                 ((or "Read" "Edit" "Write" "NotebookEdit") (neomoon-activity--short file))
                 ((or "Grep" "Glob")
                  (concat (format "%S" (or (alist-get 'pattern in) ""))
                          (when-let* ((p (alist-get 'path in))) (concat " in " (neomoon-activity--short p)))))
                 ((or "Bash" "bash")
                  (let ((d (alist-get 'description in)) (c (neomoon-activity--clip (alist-get 'command in) 100)))
                    (if d (format "%s: %s" d c) c)))
                 ("WebFetch" (alist-get 'url in))
                 ("WebSearch" (format "%S" (or (alist-get 'query in) "")))
                 ((or "Agent" "Task") (alist-get 'description in))
                 (_ (neomoon-activity--brief in))))))

(defun neomoon-activity--result-text (block)
  (let ((c (alist-get 'content block)))
    (cond ((stringp c) c)
          ((listp c) (mapconcat (lambda (b) (or (and (listp b) (alist-get 'text b)) "")) c "\n")))))

(defun neomoon-activity--result (e block result &optional ts)
  "Finish entry E with the tool_result BLOCK and the record's toolUseResult RESULT.
TS is when the result was written: with the tool_use's, the duration."
  (setq e (plist-put e :status (if (eq (alist-get 'is_error block) t) "error" "done")))
  (when (and ts (plist-get e :ts))
    (setq e (plist-put e :dur (max 0.0 (- ts (plist-get e :ts))))))
  (when-let* ((text (neomoon-activity--result-text block)))
    (setq e (plist-put e :out (substring text 0 (min (length text) 100000)))))
  (let ((r (and (listp result) result)))
    (pcase (plist-get e :tool)
      ("Read"
       (when-let* ((file (alist-get 'file r)) ((listp file)))
         (let ((start (or (alist-get 'startLine file) (plist-get e :line) 1)))
           (setq e (plist-put e :line start))
           (setq e (plist-put e :pline start))
           (setq e (plist-put e :preview (alist-get 'content file)))
           (when-let* ((n (alist-get 'numLines file))) (setq e (plist-put e :end (+ start (max 0 (1- n)))))))))
      ((or "Edit" "Write")
       (when-let* ((hunks (alist-get 'structuredPatch r)) ((consp hunks)))
         (let ((h (car hunks)))
           (setq e (plist-put e :line (alist-get 'newStart h)))
           (setq e (plist-put e :end (+ (alist-get 'newStart h) (max 0 (1- (or (alist-get 'newLines h) 1))))))
           (setq e (plist-put e :diff (vconcat (seq-filter (lambda (l) (string-match-p "\\`[-+]" l))
                                                          (apply #'append (mapcar (lambda (h) (alist-get 'lines h)) hunks))))))))
       (when (and (equal (plist-get e :tool) "Edit") (plist-get e :line))
         (setq e (plist-put e :pline (plist-get e :line)))))
      ((or "Grep" "Glob")
       (setq e (plist-put e :hits
                          (or (alist-get 'numMatches r) (alist-get 'numLines r) (alist-get 'numFiles r)
                              (let ((text (string-trim (or (neomoon-activity--result-text block) ""))))
                                (if (or (string-empty-p text) (string-prefix-p "No " text)) 0
                                  (length (split-string text "\n")))))))))
    e))

(defun neomoon-activity-state ()
  "A fresh parse state: (ENTRIES . PENDING), ENTRIES newest first."
  (cons nil (make-hash-table :test #'equal)))

;; A turn is what one user prompt set going: it starts at a user record with text and holds
;; the tool calls up to the next one.  Its state is under the key `turn' of the pending table.

(defun neomoon-activity--turn (state ts)
  "The current turn of STATE, started at TS when there is none yet."
  (or (gethash 'turn (cdr state))
      (puthash 'turn (list :n 0 :label "" :start ts) (cdr state))))

(defun neomoon-activity--text (content)
  "The first words of a record's CONTENT (a string or a list of blocks), or nil."
  (let ((text (if (stringp content) content
                (mapconcat (lambda (b) (or (and (listp b) (equal (alist-get 'type b) "text")
                                                (alist-get 'text b))
                                           ""))
                           (and (listp content) content) " "))))
    (and (not (string-blank-p text)) (not (string-prefix-p "<" (string-trim text)))
         (neomoon-activity--clip text 60))))

(defun neomoon-activity--turns-step (state record content ts)
  "Start a turn at RECORD when it is the user's words; else name an unnamed turn
after the first words of the reply."
  (pcase (alist-get 'type record)
    ("user" (when-let* ((text (neomoon-activity--text content)))
              (puthash 'turn (list :n (1+ (or (plist-get (gethash 'turn (cdr state)) :n) 0))
                                   :label text :start ts)
                       (cdr state))))
    ("assistant" (let ((turn (neomoon-activity--turn state ts)))
                   (when (string-empty-p (plist-get turn :label))
                     (when-let* ((text (neomoon-activity--text content)))
                       (plist-put turn :label text)))))))

(defun neomoon-activity-step (state record)
  "Add transcript RECORD (parsed JSON alist) to STATE.  Return the entries it made
or finished, oldest first; each is a plist that stays `eq' through its update."
  (let* ((content (neomoon-activity--get record 'message 'content))
         (ts (neomoon-activity--epoch (alist-get 'timestamp record)))
         (time (if ts (format-time-string "%H:%M:%S" ts) ""))
         (touched nil))
    (neomoon-activity--turns-step state record content ts)
    (when (listp content)
      (dolist (b content)
        (when (listp b)
          (pcase (alist-get 'type b)
            ("tool_use"
             (let ((id (alist-get 'id b)))
               ;; the same tool_use seen again (a replay) keeps its one row
               (unless (and id (cl-find id (car state) :key (lambda (e) (plist-get e :id)) :test #'equal))
                 (let ((e (neomoon-activity--use b time ts (neomoon-activity--turn state ts))))
                   (push e (car state))
                   (when id (puthash id e (cdr state)))
                   (push e touched)))))
            ("tool_result"
             (when-let* ((id (alist-get 'tool_use_id b)) (e (gethash id (cdr state))))
               (remhash id (cdr state))
               (neomoon-activity--result e b (alist-get 'toolUseResult record) ts)
               (push e touched)))))))
    (when (> (length (car state)) neomoon-activity-max)
      (dolist (old (nthcdr neomoon-activity-max (car state)))
        (remhash (plist-get old :id) (cdr state)))
      (setcdr (nthcdr (1- neomoon-activity-max) (car state)) nil))
    (delete-dups (nreverse touched))))

(defun neomoon-activity-entries (records)
  "The entries of RECORDS, oldest first, at most `neomoon-activity-max'."
  (let ((state (neomoon-activity-state)))
    (dolist (r records) (neomoon-activity-step state r))
    (reverse (car state))))

(defun neomoon-activity-parse-lines (text)
  "The records of the JSONL TEXT; lines that do not parse are skipped."
  (delq nil (mapcar (lambda (line)
                      (let ((r (ignore-errors (json-parse-string line :object-type 'alist :array-type 'list
                                                                 :null-object nil :false-object :false))))
                        (and (consp r) r)))
                    (split-string text "\n" t))))

;;;; The API entry `agent activity': a background agent's entries as JSON, for the phone

(defun neomoon-activity--json-entry (e)
  (let (out)
    (cl-loop for (k v) on e by #'cddr
             do (setq out (plist-put out k (cond ((null v) :null) ((symbolp v) (symbol-name v)) (t v)))))
    out))

(defun neomoon-activity--tail-text (file bytes)
  "The complete lines of the last BYTES of FILE."
  (with-temp-buffer
    (let* ((size (file-attribute-size (file-attributes file)))
           (start (max 0 (- size bytes))))
      (insert-file-contents file nil start size)
      (goto-char (point-min))
      (when (> start 0) (forward-line 1))
      (buffer-substring (point) (point-max)))))

(defun neomoon-activity-agent-json (agent)
  "The entries of background AGENT (an id) as a JSON array."
  (require 'claude-agent-info)
  (require 'claude-links)
  (let ((file (claude-agent-info--transcript agent (claude-links-row agent))))
    (json-serialize
     (vconcat (and file (mapcar #'neomoon-activity--json-entry
                                (neomoon-activity-entries
                                 (neomoon-activity-parse-lines (neomoon-activity--tail-text file neomoon-activity-backlog)))))))))

(defun neomoon-activity--from-json (text)
  (mapcar (lambda (e) (let (out)
                        (cl-loop for (k v) on e by #'cddr do (setq out (plist-put out k (if (eq v :null) nil v))))
                        out))
          (append (json-parse-string text :object-type 'plist :array-type 'array :null-object :null) nil)))

;;;; The feed buffer

(defvar-local neomoon-activity--target nil "What the feed follows: (:name :file :agent).")
(defvar-local neomoon-activity--state nil)
(defvar-local neomoon-activity--offset 0 "Bytes of the followed file already read.")
(defvar-local neomoon-activity--watch nil)
(defvar-local neomoon-activity--sources nil
  "In the merged feed, one plist per followed transcript.
Keys: :file :offset :watch :state :tag.")
(defvar-local neomoon-activity--status "" "live, no transcript, fetched HH:MM, or the error.")
(defvar-local neomoon-activity--shown nil "The entry the preview shows.")
(defvar neomoon-activity-preview-follows t "Non-nil: the preview moves to each new entry with a file.")

(defun neomoon-activity--remote-p () (featurep 'claude-remote))

(defun neomoon-activity--main-target ()
  "The main session: its streamed file on the phone, its transcript here."
  (list :name (string-trim (format "%s %s" (or (bound-and-true-p claude-agent-emoji) "")
                                   (or (bound-and-true-p claude-agent-name) "main")))
        :file (ignore-errors (if (neomoon-activity--remote-p)
                                 (claude-remote-transcript-file)
                               (require 'claude-compose) (claude-compose--main-file)))))

(defun neomoon-activity--task-target (task)
  "The target of the board TASK, or nil when it has neither transcript nor agent
id."
  (let ((file (plist-get task :transcript))
        (agent (let ((id (plist-get task :id))) (and (stringp id) (string-match-p "\\`a?[a-f0-9]\\{8,40\\}\\'" id) id))))
    (when (or file agent)
      (if (and file (not (string-search "/subagents/" file)) (not (neomoon-activity--remote-p)))
          (list :name (or (plist-get task :desc) "session") :file file)
        (list :name (or (plist-get task :desc) agent) :agent agent
              :file (and (not (neomoon-activity--remote-p)) file))))))

(defun neomoon-activity--label (tool)
  (or (neomoon-activity--mcp tool) (pcase tool ("WebFetch" "Fetch") ("WebSearch" "Search") (_ tool))))

(defun neomoon-activity--row (e)
  "The one line of entry E: time, tool, title.  The Work box draws entries so."
  (let* ((tool (plist-get e :tool)) (line (plist-get e :line)) (end (plist-get e :end))
         (where (cond ((and line end (/= line end)) (format ":%d-%d" line end))
                      (line (format ":%d" line)) (t "")))
         (face (pcase (plist-get e :status) ("running" 'neomoon-activity-running) ("error" 'neomoon-activity-error)))
         (head (concat (propertize (or (plist-get e :time) "") 'face 'shadow) " "
                       (propertize (format "%-8s" (neomoon-activity--clip (neomoon-activity--label tool) 24))
                                   'face 'neomoon-activity-tool)
                       " " (or (plist-get e :title) "") where
                       (when-let* ((h (plist-get e :hits))) (propertize (format "  %s hit%s" h (if (eql h 1) "" "s")) 'face 'shadow))
                       (when (equal (plist-get e :status) "error") (propertize "  failed" 'face 'neomoon-activity-error)))))
    (when-let* ((file (plist-get e :file)))
      (setq head (propertize head 'help-echo file)))
    (if face (propertize head 'face (list face)) head)))

(defvar neomoon-activity-wrap-width nil
  "Columns of the feed's text; nil: the width of the window showing it, else 80.")

(defconst neomoon-activity--column 11
  "Columns of the status column: a mark, the duration, and the space after them.")

(defconst neomoon-activity--spinner ["⠋" "⠙" "⠹" "⠸" "⠼" "⠴" "⠦" "⠧" "⠇" "⠏"])

(defvar-local neomoon-activity--folds nil
  "What the user opened or closed: a hash of a turn's or an entry's key
to `open' or `closed'.")

(defun neomoon-activity--width ()
  (or neomoon-activity-wrap-width
      (when-let* ((w (get-buffer-window neomoon-activity-buffer t))) (window-body-width w))
      80))

(defun neomoon-activity--duration (seconds)
  "SECONDS as 0.4s, 14s or 1m 12s."
  (cond ((null seconds) "")
        ((< seconds 10) (format "%.1fs" seconds))
        (t (neomoon-work-duration seconds))))

(defun neomoon-activity--wrap (text width)
  "TEXT as a list of lines no wider than WIDTH: break at spaces, keep the indent
of each source line plus two for the rest of it.  Nothing is cut."
  (let (out)
    (dolist (src (split-string (string-trim-right (or text "")) "\n"))
      (let* ((indent (and (string-match "\\`[ \t]*" src) (match-string 0 src)))
             (width (max 10 width))
             (line (string-remove-prefix indent src))
             (prefix indent) (cur ""))
        (dolist (word (split-string line " " t))
          (while (> (string-width word) (- width (string-width prefix)))
            (let ((room (max 1 (- width (string-width prefix) (string-width cur) (if (string-empty-p cur) 0 1)))))
              (when (and (not (string-empty-p cur)) (< room 8))
                (push (concat prefix cur) out) (setq cur "" prefix (concat indent "  "))
                (setq room (max 1 (- width (string-width prefix)))))
              (let ((head (truncate-string-to-width word room)))
                (push (concat prefix (if (string-empty-p cur) "" (concat cur " ")) head) out)
                (setq cur "" prefix (concat indent "  ") word (substring word (length head))))))
          (cond ((string-empty-p cur) (setq cur word))
                ((<= (+ (string-width prefix) (string-width cur) 1 (string-width word)) width)
                 (setq cur (concat cur " " word)))
                (t (push (concat prefix cur) out) (setq cur word prefix (concat indent "  ")))))
        (push (concat prefix cur) out)))
    (nreverse out)))

(defun neomoon-activity--mark (e live)
  "The status mark and duration of E.
LIVE: a call without a result is running, else it was cut off."
  (let ((status (plist-get e :status)))
    (cond ((equal status "error") (cons (propertize "✗" 'face 'neomoon-activity-error)
                                        (neomoon-activity--duration (plist-get e :dur))))
          ((equal status "done") (cons (propertize "✓" 'face 'neomoon-activity-ok)
                                       (neomoon-activity--duration (plist-get e :dur))))
          (live (cons (propertize (or (neomoon-apps-first 'board-fx-glyph 'bar'neomoon-activity-running)
                                      (aref neomoon-activity--spinner (mod (floor (float-time)) 10)))
                                  'face 'neomoon-activity-running)
                      (neomoon-activity--duration (and (plist-get e :ts)
                                                     (max 0 (- (float-time) (plist-get e :ts)))))))
          (t (cons (propertize "·" 'face 'shadow) "")))))

(defun neomoon-activity--first-line (text)
  "The first non-blank line of TEXT, or nil."
  (seq-find (lambda (l) (not (string-blank-p l))) (split-string (or text "") "\n")))

(defun neomoon-activity--has-output-line-p (e)
  "Whether E shows its output's first line; Read, Edit and the like say it all."
  (or (equal (plist-get e :status) "error")
      (not (member (plist-get e :tool) '("Read" "Edit" "Write" "MultiEdit" "Grep" "Glob" "NotebookEdit")))))

(defun neomoon-activity--body (e open)
  "The lines of entry E after its status column: (TEXT . FACE) pairs.
OPEN: its whole output instead of the first line."
  (let* ((width (- (neomoon-activity--width) neomoon-activity--column))
         (head (or (plist-get e :headline)
                   (and (not (plist-get e :cmd))
                        (string-join (delq nil (list (neomoon-activity--label (plist-get e :tool))
                                                     (plist-get e :title)))
                                     " "))))
         (cmd (plist-get e :cmd)) (diff (append (plist-get e :diff) nil))
         (shown (seq-take diff neomoon-activity-diff-lines))
         (out (and (neomoon-activity--has-output-line-p e) (plist-get e :out)))
         (line (neomoon-activity--first-line out))
         lines)
    (when-let* ((h (and head (not (string-empty-p head)) head)))
      (dolist (l (neomoon-activity--wrap (concat h (when-let* ((n (plist-get e :hits))) (format "  → %s hit%s" n (if (eql n 1) "" "s"))))
                                       width))
        (push (cons l nil) lines)))
    (when (and cmd (not (string-blank-p cmd)))
      (let ((first t))
        (dolist (l (neomoon-activity--wrap cmd (- width 2)))
          (push (cons (concat (if first "$ " "  ") l) 'neomoon-activity-command) lines)
          (setq first nil))))
    (dolist (l shown)
      (push (cons (concat "  " (neomoon-activity--clip l (- width 2)))
                  (if (string-prefix-p "+" l) 'diff-added 'diff-removed))
            lines))
    (when (> (length diff) (length shown))
      (push (cons (format "  … %d more" (- (length diff) (length shown))) 'shadow) lines))
    (when (and line (not (string-blank-p (or out ""))))
      (if open
          (let ((first t))
            (dolist (l (neomoon-activity--wrap (concat "→ " (string-trim-right out)) width))
              (push (cons (if first l (concat "  " l))
                          (if (equal (plist-get e :status) "error") 'neomoon-activity-error 'neomoon-activity-output))
                    lines)
              (setq first nil)))
        (push (cons (concat "→ " (truncate-string-to-width (string-trim line) (- width 2) nil nil "…")
                            (let ((n (length (split-string (string-trim-right out) "\n"))))
                              (if (> n 1) (format " (%d lines)" n) "")))
                    (if (equal (plist-get e :status) "error") 'neomoon-activity-error 'neomoon-activity-output))
              lines)))
    (nreverse lines)))

(defun neomoon-activity--format (e &optional live open)
  "The text of entry E: its status and duration in a fixed column, then its
headline, command, diff and output.  LIVE: a call without a result is running.
OPEN: its whole output."
  (let* ((mark (neomoon-activity--mark e live))
         (lines (or (neomoon-activity--body e open) (list (cons "" nil))))
         (text (mapconcat
                (lambda (l)
                  (concat (propertize (if (eq l (car lines))
                                          (format " %s  %s " (car mark)
                                                  (string-pad (cdr mark) 6))
                                        (make-string neomoon-activity--column ?\s))
                                      'face 'default)
                          (if (cdr l) (propertize (car l) 'face (cdr l)) (car l))
                          "\n"))
                lines "")))
    (if-let* ((file (plist-get e :file))) (propertize text 'help-echo file) text)))

(defun neomoon-activity--header (n entries live)
  "The header line of turn N with ENTRIES.
It has the local start time, the first words and, at the right, the tool count
and the time taken.  LIVE: the turn is the one being followed."
  (let* ((first (car entries))
         (start (or (plist-get first :tstart) (plist-get first :ts)))
         (label (or (seq-some (lambda (e) (let ((l (plist-get e :tlabel))) (and l (not (string-empty-p l)) l)))
                              entries)
                    "turn"))
         (end (if (and live (seq-some (lambda (e) (equal (plist-get e :status) "running")) entries))
                  (float-time)
                (seq-max (cons (or start 0) (mapcar (lambda (e) (+ (or (plist-get e :ts) 0) (or (plist-get e :dur) 0)))
                                                    entries)))))
         (stats (format "%d tool%s%s" (length entries) (if (= (length entries) 1) "" "s")
                        (if (and start (> end start)) (concat " · " (neomoon-activity--duration (- end start))) "")))
         (left (format "── %s · %s " (if start (format-time-string "%H:%M" start) "--:--") label))
         (fill (max 3 (- (neomoon-activity--width) (string-width left) (string-width stats) 1))))
    (propertize (concat left (make-string fill ?─) " " stats "\n")
                'face 'neomoon-activity-header 'neomoon-activity-turn n)))

(defun neomoon-activity--open-p (key default)
  (pcase (and neomoon-activity--folds (gethash key neomoon-activity--folds))
    ('open t) ('closed nil) (_ default)))

(defun neomoon-activity--windows-at-end ()
  (seq-filter (lambda (w) (>= (window-point w) (1- (point-max)))) (get-buffer-window-list nil nil t)))

(defvar-local neomoon-activity--texts nil
  "A hash of an entry's id to (SIGNATURE . TEXT): the text last formatted for it.")

(defun neomoon-activity--cached (key signature make)
  "The text of KEY's node, kept while SIGNATURE is the same, else from MAKE.
So a once-a-second tick formats only the running entry, not every open one."
  (unless neomoon-activity--texts
    (setq neomoon-activity--texts (make-hash-table :test #'equal)))
  (let ((hit (gethash key neomoon-activity--texts)))
    (if (and hit (equal (car hit) signature))
        (cdr hit)
      (cdr (puthash key (cons signature (funcall make)) neomoon-activity--texts)))))

(defun neomoon-activity--nodes ()
  "The feed as `neomoon-view' nodes: one per entry of the state, oldest first,
keyed by its tool-use id, or the line saying there is nothing to follow."
  (if (equal neomoon-activity--status "no transcript")
      (list (list 'none t (propertize "No transcript to follow.\n" 'face 'shadow)))
    (let* ((entries (reverse (car neomoon-activity--state)))
           (all (plist-get neomoon-activity--target :all))
           (turns (let (groups)
                    (dolist (e entries)
                      (if (and groups (eql (car (car groups)) (plist-get e :turn)))
                          (push e (cdr (car groups)))
                        (push (list (plist-get e :turn) e) groups)))
                    (nreverse (mapcar (lambda (g) (cons (car g) (nreverse (cdr g)))) groups))))
           (newest (car (car (last turns)))))
      (if all
          (let ((width (neomoon-activity--width)) (tick (floor (float-time))))
            (mapcar (lambda (e)
                      (let* ((open (neomoon-activity--open-p (plist-get e :id) nil))
                             (live (equal (plist-get e :status) "running"))
                             (signature (list (copy-sequence e) open width (and live tick))))
                        (list (plist-get e :id) signature
                              (neomoon-activity--cached
                               (plist-get e :id) signature
                               (lambda () (propertize (neomoon-activity--tagged e (neomoon-activity--format e live open))
                                                      'neomoon-activity e))))))
                    entries))
      (seq-mapcat
       (lambda (turn)
         (let* ((n (car turn)) (is-new (eql n newest)) (es (cdr turn))
                (width (neomoon-activity--width))
                (tick (and is-new (floor (float-time)))))
           (cons (list (format "turn-%s" n)
                       (list (mapcar #'copy-sequence es) is-new width
                             (and tick (seq-some (lambda (e) (equal (plist-get e :status) "running")) es) tick))
                       (neomoon-activity--header n es is-new))
                 (when (neomoon-activity--open-p (list 'turn n) is-new)
                   (mapcar (lambda (e)
                             (let* ((open (neomoon-activity--open-p (plist-get e :id) nil))
                                    (signature (list (copy-sequence e) open is-new width
                                                     (and is-new (equal (plist-get e :status) "running") tick))))
                               (list (plist-get e :id) signature
                                     (neomoon-activity--cached
                                      (plist-get e :id) signature
                                      (lambda () (propertize (neomoon-activity--format e is-new open)
                                                             'neomoon-activity e))))))
                           es)))))
       turns)))))

(defun neomoon-activity--fold-key ()
  "The fold key at point: that of its entry's output, else its turn's."
  (cond ((get-text-property (point) 'neomoon-activity-turn)
         (list 'turn (get-text-property (point) 'neomoon-activity-turn)))
        ((get-text-property (point) 'neomoon-activity)
         (plist-get (get-text-property (point) 'neomoon-activity) :id))
        (t (user-error "Nothing to fold here"))))

(defun neomoon-activity-toggle ()
  "Fold or open what is at point: a turn (at its header) or an entry's output."
  (interactive)
  (let* ((key (neomoon-activity--fold-key))
         (newest (and (consp key)
                      (eql (cadr key) (plist-get (car (car neomoon-activity--state)) :turn))))
         (now (neomoon-activity--open-p key (and (consp key) newest))))
    (unless neomoon-activity--folds
      (setq neomoon-activity--folds (make-hash-table :test #'equal)))
    (puthash key (if now 'closed 'open) neomoon-activity--folds)
    (neomoon-activity--draw nil)))

(defconst neomoon-activity-output-buffer "*homun: activity output*")

(defun neomoon-activity-open-output ()
  "Show the full input and output of the entry at point in a buffer of its own."
  (interactive)
  (let* ((e (neomoon-activity--entry))
         (buffer (get-buffer-create neomoon-activity-output-buffer)))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (special-mode)
        (insert (propertize (string-join (delq nil (list (neomoon-activity--label (plist-get e :tool))
                                                         (plist-get e :headline)
                                                         (plist-get e :title)))
                                         " · ")
                            'face 'bold)
                "\n\n")
        (when-let* ((cmd (plist-get e :cmd)))
          (insert (propertize "Command\n" 'face 'neomoon-activity-header)
                  (propertize cmd 'face 'neomoon-activity-command) "\n\n"))
        (when-let* ((diff (append (plist-get e :diff) nil)))
          (insert (propertize "Input\n" 'face 'neomoon-activity-header))
          (dolist (l diff)
            (insert (propertize l 'face (if (string-prefix-p "+" l) 'diff-added 'diff-removed)) "\n"))
          (insert "\n"))
        (insert (propertize (format "Output (%s)\n" (or (plist-get e :status) "?")) 'face 'neomoon-activity-header)
                (or (plist-get e :out) "nothing yet") "\n")
        (goto-char (point-min))))
    (pop-to-buffer buffer)))

(defvar neomoon-activity-draw-hook nil
  "Run in the feed buffer after each draw, so another view can follow it.")

(defun neomoon-activity--draw (entries)
  "Show the state's entries; only a changed one is redrawn, so the others keep
their text and markers whether the feed appends or is fetched again.  Windows at
the end stay there; the preview follows the last of ENTRIES (new or finished)."
  (let ((tail (neomoon-activity--windows-at-end))
        (moved (seq-find (lambda (e) (and (plist-get e :file) (plist-get e :pline))) (reverse entries))))
    (save-excursion (neomoon-view-draw (neomoon-activity--nodes) #'insert))
    (dolist (w tail) (set-window-point w (point-max)))
    (run-hooks 'neomoon-activity-draw-hook)
    ;; The one shared timer lives in the stream row's file: load it so the seconds tick
    (require 'claude-transcript-stream nil t)
    (when (fboundp 'claude-transcript-stream--spin-ensure)
      (claude-transcript-stream--spin-ensure))
    (when (and moved neomoon-activity-preview-follows) (neomoon-activity--preview moved))))

(defvar-local neomoon-activity--ticked nil "The whole second the feed was last drawn for.")

(defun neomoon-activity-running-visible-p ()
  "Whether a visible activity feed has a running entry (its seconds are ticking)."
  (seq-some (lambda (b)
              (and (get-buffer-window b t)
                   (with-current-buffer b
                     (and (derived-mode-p 'neomoon-activity-mode)
                          (seq-some (lambda (e) (equal (plist-get e :status) "running"))
                                    (car neomoon-activity--state))))))
            (buffer-list)))

(defun neomoon-activity-tick ()
  "Draw again the visible feeds with a running entry, once a second.
Called by the shared spinner timer of the transcript's stream row."
  (dolist (b (buffer-list))
    (when (and (get-buffer-window b t)
               (with-current-buffer b (derived-mode-p 'neomoon-activity-mode)))
      (with-current-buffer b
        (let ((now (floor (float-time))))
          (when (and (not (eql now neomoon-activity--ticked))
                     (seq-some (lambda (e) (equal (plist-get e :status) "running"))
                               (car neomoon-activity--state)))
            (setq neomoon-activity--ticked now)
            (ignore-errors (neomoon-activity--draw nil))))))))

(defun neomoon-activity--add (records)
  (neomoon-activity--draw (seq-mapcat (lambda (r) (neomoon-activity-step neomoon-activity--state r)) records)))

(defun neomoon-activity--new-records (file offset)
  "(NEXT-OFFSET . RECORDS) of the whole lines FILE gained past OFFSET (0: its
backlog), or nil when it has none."
  (when-let* ((size (file-attribute-size (file-attributes file))))
    (when (< size offset) (setq offset 0)) ; replaced
    (when (> size offset)
      (let* ((start (if (zerop offset) (max 0 (- size neomoon-activity-backlog)) offset))
             (first (zerop offset))
             (next nil)
             (text (with-temp-buffer
                     (set-buffer-multibyte nil)
                     (insert-file-contents-literally file nil start size)
                     ;; A backlog read starts mid-line: skip to the first whole one
                     (goto-char (point-min))
                     (when (and (> start 0) first) (forward-line 1))
                     (let ((from (point)))
                       ;; Only whole lines: a line still being written waits for the next change
                       (goto-char (point-max))
                       (skip-chars-backward "^\n")
                       (setq next (+ start (1- (point))))
                       (decode-coding-string (buffer-substring from (point)) 'utf-8)))))
        (cons next (neomoon-activity-parse-lines text))))))

(defun neomoon-activity--read (buffer)
  "Read the bytes added to BUFFER's file since the last read and draw them."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when-let* ((file (plist-get neomoon-activity--target :file))
                  (new (neomoon-activity--new-records file neomoon-activity--offset)))
        (setq neomoon-activity--offset (car new))
        (neomoon-activity--add (cdr new))
        (setq neomoon-activity--status "live")
        (force-mode-line-update)))))

(defun neomoon-activity--fetch (buffer)
  "Ask the gateway for the entries of BUFFER's agent and draw them all."
  (when-let* (((buffer-live-p buffer))
              (agent (buffer-local-value 'neomoon-activity--target buffer)))
    (claude-remote-act
     "api" nil (list "agent" "activity" "id" (plist-get agent :agent))
     (lambda (res)
       (when (buffer-live-p buffer)
         (with-current-buffer buffer
           (if (not (plist-get res :ok))
               (setq neomoon-activity--status (format "failed: %s" (or (plist-get res :error) "no answer")))
             (let* ((entries (ignore-errors (neomoon-activity--from-json (claude-remote-home-api-body (plist-get res :reply)))))
                    (inhibit-read-only t))
               (setq neomoon-activity--state (cons (reverse entries) (make-hash-table :test #'equal)))
               (neomoon-activity--draw entries)
               (setq neomoon-activity--status (format-time-string "fetched %R"))))
           (force-mode-line-update)))))))

(defun neomoon-activity--on-record (kind _source _data)
  "On the phone, refetch a background agent's entries when a glance arrives."
  (when (equal kind "glance")
    (when-let* ((buffer (get-buffer neomoon-activity-buffer))
                ((get-buffer-window buffer t))
                ((plist-get (buffer-local-value 'neomoon-activity--target buffer) :agent))
                ((null (plist-get (buffer-local-value 'neomoon-activity--target buffer) :file))))
      (neomoon-activity--fetch buffer))))

;;;; All agents: every transcript merged into one feed

(defun neomoon-activity--all-target ()
  (list :name "All agents" :all t))

(defun neomoon-activity--default-target ()
  "What a feed opens on: all agents while the All agents row is focused, else main."
  (if neomoon-activity--focus-all (neomoon-activity--all-target) (neomoon-activity--main-target)))

(defun neomoon-activity--wanted ()
  "The transcripts the merged feed follows: ((FILE . TAG) ...).
The roles' mains come first, then the board's tasks.  TAG is a plist
:name :emoji :color."
  (let (out)
    (cl-flet ((add (file tag)
                (when (and (stringp file) (not (assoc file out)))
                  (push (cons file tag) out))))
      (when (require 'claude-board nil t)
        (dolist (m (ignore-errors (claude-board--mains)))
          (let ((style (and (fboundp 'neomoon-tools-role-style)
                            (ignore-errors (neomoon-tools-role-style (symbol-name (plist-get m :role)))))))
            (add (plist-get m :transcript)
                 (list :name (or (plist-get style :name) (symbol-name (plist-get m :role)))
                       :emoji (plist-get style :emoji)
                       :color (and (fboundp 'neomoon-tools-role-colour)
                                   (neomoon-tools-role-colour (plist-get m :role)))))))
        (dolist (task (ignore-errors (claude-board--tasks)))
          (when-let* ((file (plist-get task :transcript)))
            (let ((speaker (ignore-errors (claude-transcript-resolve-speaker file))))
              (add file (list :name (or (plist-get task :desc) (plist-get speaker :name) (file-name-base file))
                              :emoji (plist-get speaker :emoji) :color (plist-get speaker :color)))))))
      (let ((main (neomoon-activity--main-target)))
        (add (plist-get main :file) (list :name (plist-get main :name)))))
    (nreverse out)))

(defun neomoon-activity--merge (states max)
  "The entries of the parse STATES (each ENTRIES . PENDING, newest first) as one
list, newest first by start time, at most MAX.  A tool-use id seen in several
transcripts (a resumed session replays its parent's history) keeps one entry:
the feed's nodes are keyed by it."
  (let* ((seen (make-hash-table :test #'equal))
         (all (seq-filter (lambda (e) (let ((id (plist-get e :id)))
                                        (or (null id) (not (prog1 (gethash id seen) (puthash id t seen))))))
                          (sort (apply #'append (mapcar #'car states))
                                (lambda (a b) (> (or (plist-get a :ts) 0) (or (plist-get b :ts) 0)))))))
    (if (> (length all) max) (seq-take all max) all)))

(defun neomoon-activity--tag-entries (entries tag)
  "Mark ENTRIES (in place) as the agent TAG's."
  (dolist (e entries)
    (plist-put e :agent (plist-get tag :name))
    (plist-put e :emoji (plist-get tag :emoji))
    (plist-put e :color (plist-get tag :color)))
  entries)

(defun neomoon-activity--tagged (e text)
  "TEXT of entry E in the merged feed: the agent's emoji and name, in its colour,
before the first line, the others indented to stay under it."
  (let* ((label (string-pad (neomoon-activity--clip (string-trim (format "%s %s" (or (plist-get e :emoji) "")
                                                                         (or (plist-get e :agent) "?")))
                                                    14)
                            14))
         (tag (propertize (concat label " ")
                          'face (if-let* ((c (plist-get e :color))) (list :foreground c :weight 'bold) 'bold)))
         (pad (make-string (string-width tag) ?\s)))
    (concat tag (replace-regexp-in-string "\n\\(.\\)" (concat "\n" pad "\\1") text))))

(defun neomoon-activity--source-read (buffer file)
  "Read what the transcript FILE gained, into the merged feed of BUFFER."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when-let* ((src (seq-find (lambda (s) (equal (plist-get s :file) file)) neomoon-activity--sources))
                  (new (let ((neomoon-activity-backlog neomoon-activity-all-backlog))
                         (neomoon-activity--new-records file (plist-get src :offset)))))
        (plist-put src :offset (car new))
        (let ((touched (neomoon-activity--tag-entries
                        (seq-mapcat (lambda (r) (neomoon-activity-step (plist-get src :state) r)) (cdr new))
                        (plist-get src :tag))))
          (setcar neomoon-activity--state
                  (neomoon-activity--merge (mapcar (lambda (s) (plist-get s :state)) neomoon-activity--sources)
                                           neomoon-activity-all-max))
          (setq neomoon-activity--status "live")
          (neomoon-activity--draw touched)
          (force-mode-line-update))))))

(defun neomoon-activity--sync-sources ()
  "Follow the transcripts that are wanted now; one that is gone stops being watched
but keeps its entries."
  (let ((buffer (current-buffer)) (wanted (neomoon-activity--wanted)))
    (dolist (src neomoon-activity--sources)
      (unless (assoc (plist-get src :file) wanted)
        (when (plist-get src :watch) (ignore-errors (file-notify-rm-watch (plist-get src :watch))))
        (plist-put src :watch nil)))
    (dolist (w wanted)
      (let* ((file (car w))
             (src (or (seq-find (lambda (s) (equal (plist-get s :file) file)) neomoon-activity--sources)
                      (car (push (list :file file :offset 0 :watch nil :state (neomoon-activity-state) :tag (cdr w))
                                 neomoon-activity--sources)))))
        (when (and (not (plist-get src :watch)) (file-readable-p file))
          (plist-put src :tag (cdr w))
          (plist-put src :watch
                     (ignore-errors
                       (file-notify-add-watch file '(change)
                                              (lambda (_) (neomoon-activity--source-read buffer file)))))
          (neomoon-activity--source-read buffer file))))
    (unless neomoon-activity--sources (setq neomoon-activity--status "no transcript"))))

(defun neomoon-activity--on-tasks-changed ()
  "A task started or ended: the merged feed, when it exists, follows the new set."
  (when-let* ((buffer (get-buffer neomoon-activity-buffer))
              ((plist-get (buffer-local-value 'neomoon-activity--target buffer) :all)))
    (with-current-buffer buffer (neomoon-activity--sync-sources))))

(defvar claude-tasks-changed-hook)
(add-hook 'claude-tasks-changed-hook #'neomoon-activity--on-tasks-changed)

(defun neomoon-activity--unwatch ()
  (when neomoon-activity--watch (ignore-errors (file-notify-rm-watch neomoon-activity--watch)))
  (dolist (src neomoon-activity--sources)
    (when (plist-get src :watch) (ignore-errors (file-notify-rm-watch (plist-get src :watch)))))
  (setq neomoon-activity--watch nil neomoon-activity--sources nil))

(defun neomoon-activity--follow (target)
  "Follow TARGET in the current buffer, reading it from its start."
  (neomoon-activity--unwatch)
  (setq neomoon-activity--target target neomoon-activity--state (neomoon-activity-state)
        neomoon-activity--offset 0 neomoon-activity--status "" neomoon-activity--folds nil)
  (let ((file (plist-get target :file)) (buffer (current-buffer)))
    (cond ((plist-get target :all) (neomoon-activity--sync-sources))
          ((and file (file-readable-p file))
           (setq neomoon-activity--watch
                 (ignore-errors (file-notify-add-watch file '(change) (lambda (_) (neomoon-activity--read buffer)))))
           (neomoon-activity--read buffer)
           (unless neomoon-activity--watch (setq neomoon-activity--status "not watched: g to reread")))
          ((and (plist-get target :agent) (neomoon-activity--remote-p))
           (setq neomoon-activity--status "fetching")
           (add-hook 'claude-remote-record-functions #'neomoon-activity--on-record)
           (neomoon-activity--fetch buffer))
          (t (setq neomoon-activity--status "no transcript"))))
  ;; What the last target left goes here, when nothing was read or fetched yet
  (neomoon-activity--draw nil)
  (goto-char (point-max)))

(defvar neomoon-label-state)
(defvar claude-transcript-phone)
(declare-function neomoon-key-hint "claude")

(defun neomoon-activity--set-label (state)
  "Give this buffer STATE (a mode-line construct) as its label state, after the
buffer name on the mode line.  The phone has no label line: there it is the
header line."
  (if (bound-and-true-p claude-transcript-phone)
      (setq header-line-format (list " " state))
    (setq-local neomoon-label-state (list " · " state))))

(defvar neomoon-activity--switch-map
  (let ((map (make-sparse-keymap)))
    (define-key map [mode-line mouse-1] #'neomoon-activity-switch)
    (define-key map [header-line mouse-1] #'neomoon-activity-switch)
    map)
  "A click on the agent's name follows another agent.")

(defun neomoon-activity--state ()
  "The agent followed (a click switches) and the status of the feed."
  (list (propertize (or (plist-get neomoon-activity--target :name) "?") 'face 'bold 'mouse-face 'highlight
                    'help-echo "Follow another agent" 'keymap neomoon-activity--switch-map)
        (propertize (format " · %s" neomoon-activity--status)
                    'face (if (string-prefix-p "failed" neomoon-activity--status) 'error 'shadow))
        (propertize (if (fboundp 'neomoon-key-hint) (neomoon-key-hint " · s switch · p preview · q back") "")
                    'face 'shadow)))

(defvar neomoon-activity-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'neomoon-activity-open-output)
    (define-key map (kbd "TAB") #'neomoon-activity-toggle)
    (define-key map "f" #'neomoon-activity-visit)
    (define-key map "s" #'neomoon-activity-switch)
    (define-key map "p" #'neomoon-activity-preview)
    (define-key map "n" #'neomoon-activity-next)
    (define-key map "N" #'neomoon-activity-previous)
    (require 'widgetry-click)
    (widgetry-click-bind map)))

(define-derived-mode neomoon-activity-mode special-mode "Activity"
  "The tool calls of one agent, newest at the end.
\\<neomoon-activity-mode-map>Turns are grouped under a header; older ones are folded and the newest is open.
\\[neomoon-activity-toggle] folds or opens the turn at its header, or the whole output of an entry.
\\[neomoon-activity-open-output] opens the full output (and input) of the entry at point in a buffer,
\\[neomoon-activity-visit] its file at its line,
\\[neomoon-activity-preview] shows its region in the preview, \\[neomoon-activity-switch] follows another
agent, \\[neomoon-activity-next] and \\[neomoon-activity-previous] move between entries, g reads again,
q goes back.

\\{neomoon-activity-mode-map}"
  (setq-local truncate-lines t)
  (neomoon-activity--set-label '(:eval (neomoon-activity--state)))
  (setq-local revert-buffer-function (lambda (&rest _) (neomoon-activity--follow neomoon-activity--target)))
  (add-hook 'kill-buffer-hook #'neomoon-activity--unwatch nil t)
  (setq-local imenu-generic-expression '(("Turns" "^── \\(.*?\\) ─" 1))))

(with-eval-after-load 'evil
  (when (fboundp 'evil-define-key*)
    (evil-define-key* '(normal motion) neomoon-activity-mode-map
      (kbd "RET") #'neomoon-activity-open-output (kbd "TAB") #'neomoon-activity-toggle
      (kbd "f") #'neomoon-activity-visit (kbd "s") #'neomoon-activity-switch
      (kbd "p") #'neomoon-activity-preview (kbd "q") #'neomoon-activity-back)))

(defun neomoon-activity-back ()
  "Leave the feed: back to the layout it replaced."
  (interactive)
  (if (fboundp 'neomoon-layout-detail-back) (neomoon-layout-detail-back) (quit-window)))

(when (require 'claude nil t)
  (neomoon-bind-common neomoon-activity-mode-map #'revert-buffer))
(define-key neomoon-activity-mode-map "q" #'neomoon-activity-back)

(defun neomoon-activity--entry ()
  (or (get-text-property (point) 'neomoon-activity)
      (and (not (bobp)) (get-text-property (1- (point)) 'neomoon-activity))
      (user-error "No entry here")))

(defun neomoon-activity-next () "Next entry." (interactive)
       (when-let* ((m (text-property-search-forward 'neomoon-activity nil (lambda (_ v) v) t)))
         (goto-char (prop-match-beginning m))))

(defun neomoon-activity-previous () "Previous entry." (interactive)
       (when-let* ((m (text-property-search-backward 'neomoon-activity nil (lambda (_ v) v) t)))
         (goto-char (prop-match-beginning m))))

(defun neomoon-activity--visit (e)
  (let ((file (plist-get e :file)))
    (unless (and file (file-readable-p file)) (user-error "No file to open here"))
    (find-file-other-window file)
    (when-let* ((line (or (plist-get e :line) (plist-get e :pline))))
      (goto-char (point-min)) (forward-line (1- line)))))

(defun neomoon-activity-visit ()
  "Open the file of the entry at point at its line; in the preview, the file shown."
  (interactive)
  (neomoon-activity--visit (if (derived-mode-p 'neomoon-activity-mode) (neomoon-activity--entry) neomoon-activity--shown)))

;;;; Preview: the region of the file the agent is on

(defvar neomoon-activity-preview-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'neomoon-activity-visit)
    (define-key map "q" #'neomoon-activity-preview-back)
    (define-key map "p" #'neomoon-activity-preview-back)
    map))

(define-minor-mode neomoon-activity-preview-mode
  "The preview of the file an agent is on.  RET opens it at that line."
  :keymap neomoon-activity-preview-mode-map)

(defun neomoon-activity--source (e)
  "(TEXT . FIRST-LINE) for the preview of E: the visiting buffer, the file, else
the text the transcript carries."
  (let* ((file (plist-get e :file))
         (line (or (plist-get e :line) (plist-get e :pline) 1))
         (end (max line (or (plist-get e :end) line)))
         (from (max 1 (- line neomoon-activity-context)))
         (to (+ (min end (+ line 40)) neomoon-activity-context))
         (cut (lambda ()
                (goto-char (point-min)) (forward-line (1- from))
                (let ((b (point))) (forward-line (1+ (- to from)))
                     (cons (buffer-substring b (point)) from)))))
    (cond ((and file (get-file-buffer file))
           (with-current-buffer (get-file-buffer file) (save-excursion (save-restriction (widen) (funcall cut)))))
          ((and file (file-readable-p file) (not (file-directory-p file)))
           (with-temp-buffer (insert-file-contents file) (funcall cut)))
          ((plist-get e :preview) (cons (plist-get e :preview) (or (plist-get e :pline) 1))))))

(defun neomoon-activity--preview (e)
  "Show entry E's region in the preview buffer, when that buffer is on screen or
the frame is wide enough to put it beside the feed."
  (let ((buffer (get-buffer-create neomoon-activity-preview-buffer)))
    (with-current-buffer buffer
      (let ((inhibit-read-only t) (src (neomoon-activity--source e))
            (line (or (plist-get e :line) (plist-get e :pline) 1)))
        (erase-buffer)
        (if (not src) (insert (propertize "Nothing to show for this file.\n" 'face 'shadow))
          (let ((buffer-file-name (plist-get e :file)))
            (unless (string-match-p "\\.jsonl?\\'" (or buffer-file-name "")) ; huge lines
              (delay-mode-hooks (ignore-errors (set-auto-mode t)))))
          (insert (car src))
          (ignore-errors (font-lock-ensure))
          (goto-char (point-min)) (forward-line (- line (cdr src)))
          (let ((b (point)))
            (forward-line (1+ (- (max line (or (plist-get e :end) line)) line)))
            (let ((ov (make-overlay b (point)))) (overlay-put ov 'face 'neomoon-activity-focus))
            (goto-char b)))
        (setq neomoon-activity--shown e)
        (setq buffer-read-only t)
        (neomoon-activity-preview-mode 1)
        (neomoon-activity--set-label
         (list (propertize (or (neomoon-activity--short (plist-get e :file)) "?") 'face 'bold)
               (propertize (format " · line %d · %s%s" line
                                   (if (and (plist-get e :file) (get-file-buffer (plist-get e :file))) "buffer"
                                     (if (and (plist-get e :file) (file-readable-p (plist-get e :file))) "file" "transcript"))
                                   (if (fboundp 'neomoon-key-hint) (neomoon-key-hint " · RET open") ""))
                           'face 'shadow)))))
    (dolist (w (get-buffer-window-list buffer nil t))
      (set-window-point w (with-current-buffer buffer (point)))
      (with-selected-window w (recenter (/ (window-height) 3))))
    buffer))

(defun neomoon-activity--narrow-p ()
  (or (bound-and-true-p claude-transcript-phone)
      (and (fboundp 'neomoon-layout-width-class) (eq (neomoon-layout-width-class) 'compact))))

(defun neomoon-activity-preview ()
  "Show the entry at point in the preview: beside the feed, or in its place on a
narrow screen (p or q goes back)."
  (interactive)
  (let ((buffer (neomoon-activity--preview (neomoon-activity--entry))))
    (if (neomoon-activity--narrow-p)
        (switch-to-buffer buffer nil t)
      (neomoon-layout-beside buffer))))

(defun neomoon-activity-preview-back ()
  "From a full-window preview back to the feed."
  (interactive)
  (if (get-buffer-window neomoon-activity-buffer)
      (quit-window)
    (switch-to-buffer neomoon-activity-buffer nil t)))

;;;; Opening

(defun neomoon-activity--candidates ()
  (let ((main (neomoon-activity--main-target)))
    (cons (cons (plist-get main :name) main)
          (delq nil (mapcar (lambda (task) (when-let* ((tg (neomoon-activity--task-target task)))
                                             (cons (format "%s" (plist-get tg :name)) tg)))
                            (ignore-errors (require 'claude-board) (claude-board--tasks)))))))

(defun neomoon-activity-switch ()
  "Follow another agent: the main session or a task of the board."
  (interactive)
  (let* ((cands (neomoon-activity--candidates))
         (pick (completing-read "Follow: " cands nil t)))
    (neomoon-activity-open (cdr (assoc pick cands)))))

(defvar claude-board-select-functions)

(defun neomoon-activity--on-select (task)
  "Follow the board's newly selected TASK, when the feed exists and the task has
something to follow.  The same target is not followed again; the buffer is not
redisplayed until it is drawn."
  (when-let* ((buffer (get-buffer neomoon-activity-buffer))
              ((not neomoon-activity--focus-all))
              (target (neomoon-activity--task-target task)))
    (let ((inhibit-redisplay t))
      (neomoon-activity-buffer-get target))))

(add-hook 'claude-board-select-functions #'neomoon-activity--on-select)

(defun neomoon-activity-buffer-get (&optional target)
  "The feed buffer, made and following TARGET (:name :file :agent) when it has
none yet or TARGET differs; the main session by default.  Shows nothing."
  (let ((buffer (get-buffer-create neomoon-activity-buffer)))
    (with-current-buffer buffer
      (unless (derived-mode-p 'neomoon-activity-mode) (neomoon-activity-mode))
      (when-let* ((target (or target (and (null neomoon-activity--target) (neomoon-activity--default-target))))
                  ((not (equal target neomoon-activity--target))))
        (neomoon-activity--follow target)))
    buffer))

(defvar claude-agent-view-focus-functions)

(defun neomoon-activity--on-focus (file)
  "Move an open feed to the focused subagent FILE, back to the main session, or
to all agents merged when FILE is the symbol `all'."
  (when-let* ((window (and (get-buffer neomoon-activity-buffer)
                           (get-buffer-window neomoon-activity-buffer t))))
    (when (window-parameter window 'neomoon-pinned) (setq file 'pinned)))
  (unless (eq file 'pinned) (setq neomoon-activity--focus-all (eq file 'all)))
  (when-let* (((get-buffer neomoon-activity-buffer))
              ((not (eq file 'pinned)))
              (target (if (eq file 'all)
                          (neomoon-activity--all-target)
                        (if file
                          (or (when (require 'claude-board nil t)
                                (when-let* ((task (seq-find (lambda (task) (equal (plist-get task :transcript) file))
                                                            (ignore-errors (claude-board--tasks)))))
                                  (neomoon-activity--task-target task)))
                              (list :name (file-name-base file) :file file))
                        (neomoon-activity--main-target)))))
    (neomoon-activity-buffer-get target)))

(add-hook 'claude-agent-view-focus-functions #'neomoon-activity--on-focus)

;;;###autoload
(defun neomoon-activity-open (&optional target)
  "Open the activity feed of TARGET (:name :file :agent), the main session by
default."
  (interactive)
  (require 'neomoon-layout)
  (let ((buffer (neomoon-activity-buffer-get (or target (neomoon-activity--default-target)))))
    (unless (eq (window-buffer) buffer)
      (if (get-buffer-window buffer) (select-window (get-buffer-window buffer))
        (neomoon-layout-detail-open buffer)))
    (when (and (not (neomoon-activity--narrow-p)) (get-buffer neomoon-activity-preview-buffer))
      (neomoon-layout-beside (get-buffer neomoon-activity-preview-buffer)))
    buffer))

;;;###autoload
(defun neomoon-activity ()
  "The live activity of the main session."
  (interactive)
  (neomoon-activity-open))

;;;###autoload
(defun neomoon-activity-board ()
  "The live activity of the board's task at point."
  (interactive)
  (require 'claude-board)
  (neomoon-activity-open (or (neomoon-activity--task-target (claude-board--task))
                           (user-error "This task has no transcript"))))

(provide 'neomoon-activity)
;;; neomoon-activity.el ends here
