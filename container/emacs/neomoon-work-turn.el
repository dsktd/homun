;;; neomoon-work-turn.el --- The manager's live turn, for the Work page -*- lexical-binding: t -*-

;; The turn the manager session is working through now, read from its transcript
;; JSONL (the file the board and the transcript follow): from the last user prompt
;; on, its tool calls, the newest tool and its target, the Agent spawns with their
;; descriptions, and the bars of a fenced progress block in its latest text.
;; Deterministic: the records only, no model.
;;
;; The file is read incrementally: the first read takes its tail, later reads only
;; the bytes appended since (a stat per call when nothing changed).  The Work page
;; calls `neomoon-work-turn-update' from its tick and draws `neomoon-work-turn-print'.

;;; Code:

(require 'homun-obsolete)

(require 'cl-lib)
(require 'subr-x)
(require 'neomoon-data)
(require 'claude-transcript-blocks)

(declare-function neomoon-work--age "neomoon-work")
(declare-function neomoon-work-duration "neomoon-clock")

(defvar neomoon-work-turn-tail (* 2 1024 1024)
  "Bytes read from the end of the transcript at the first read.")

(defvar neomoon-work-turn--file nil)
(defvar neomoon-work-turn--offset 0 "Bytes of `neomoon-work-turn--file' consumed.")
(defvar neomoon-work-turn--state nil
  "The turn: plist (:start TIME :running BOOL :tools N :last (NAME . TARGET)
:agents (DESC...) :progress ROWS :end TIME), or nil before any prompt.")

(defun neomoon-work-turn--time (record)
  (neomoon-data-iso-time (gethash "timestamp" record)))

(defun neomoon-work-turn--prompt-p (content)
  "Whether a user record's CONTENT starts a turn (a prompt, not a tool result)."
  (or (stringp content)
      (and (vectorp content)
           (not (cl-some (lambda (b) (equal (gethash "type" b) "tool_result")) content)))))

(defun neomoon-work-turn--target (name input)
  "A one-line target for the tool NAME called with INPUT."
  (let ((v (or (cl-some (lambda (k) (let ((v (gethash k input))) (and (stringp v) v)))
                        (pcase name
                          ("Bash" '("description" "command"))
                          ("Agent" '("description"))
                          (_ '("file_path" "path" "pattern" "url" "query" "description" "command" "skill"))))
               (catch 'found (maphash (lambda (_ v) (when (stringp v) (throw 'found v))) input) nil)
               "")))
    (car (split-string v "\n"))))

(defun neomoon-work-turn--progress (text)
  "The rows of the last fenced progress block in TEXT, or nil."
  (let (rows (start 0))
    (while (string-match "```progress[ \t]*\n\\(\\(?:.\\|\n\\)*?\\)```" text start)
      (setq rows (claude-transcript-blocks--progress-parse (match-string 1 text))
            start (match-end 0)))
    rows))

(defun neomoon-work-turn--record (record state)
  "STATE after the transcript RECORD."
  (let* ((type (gethash "type" record))
         (msg (gethash "message" record))
         (content (and (hash-table-p msg) (gethash "content" msg)))
         (time (neomoon-work-turn--time record)))
    (cond
     ((eq (gethash "isSidechain" record) t) state)
     ;; a prompt starts a turn; a meta one (an agent's message, a reminder) only
     ;; when no turn runs, since reminders are also injected inside a turn
     ((and (equal type "user") (neomoon-work-turn--prompt-p content)
           (or (not (eq (gethash "isMeta" record) t)) (not (plist-get state :running))))
      (list :start time :running t :tools 0 :agents nil))
     ((not state) state)
     ((equal type "user")
      (if (neomoon-work-turn--prompt-p content) state (plist-put (plist-put state :running t) :end nil)))
     ((equal type "assistant")
      (when (vectorp content)
        (seq-doseq (b content)
          (pcase (gethash "type" b)
            ("tool_use"
             (let ((name (gethash "name" b)) (input (gethash "input" b)))
               (setq state (plist-put state :tools (1+ (plist-get state :tools))))
               (setq state (plist-put state :last
                                      (cons name (if (hash-table-p input) (neomoon-work-turn--target name input) ""))))
               (when (equal name "Agent")
                 (setq state (plist-put state :agents
                                        (append (plist-get state :agents)
                                                (list (or (and (hash-table-p input) (gethash "description" input))
                                                          "agent"))))))))
            ("text"
             (when-let* ((rows (neomoon-work-turn--progress (gethash "text" b))))
               (setq state (plist-put state :progress rows)))))))
      (let ((ended (equal (gethash "stop_reason" msg) "end_turn")))
        (setq state (plist-put state :running (not ended)))
        (plist-put state :end (and ended time))))
     (t state))))

(defun neomoon-work-turn--lines (text)
  "Parse the complete JSONL lines of TEXT into the state; return the bytes used."
  (let ((pos 0))
    (while-let ((nl (string-search "\n" text pos)))
      ;; only top-level user and assistant records matter; most lines are neither
      (when (or (string-search "\"type\":\"user\"" text pos)
                (string-search "\"type\":\"assistant\"" text pos))
        (let ((line (substring text pos nl)))
          (when (or (string-search "\"type\":\"user\"" line)
                    (string-search "\"type\":\"assistant\"" line))
            (when-let* ((r (ignore-errors (json-parse-string line :null-object nil :false-object nil))))
              (setq neomoon-work-turn--state (neomoon-work-turn--record r neomoon-work-turn--state))))))
      (setq pos (1+ nl)))
    (string-bytes (substring text 0 pos))))

(defun neomoon-work-turn-update (file)
  "Read what FILE gained since the last call.  Non-nil when the state changed."
  (let* ((size (file-attribute-size (file-attributes file)))
         (old (copy-sequence neomoon-work-turn--state)))
    (unless (equal file neomoon-work-turn--file)
      (setq neomoon-work-turn--file file neomoon-work-turn--state nil
            neomoon-work-turn--offset (and size (max 0 (- size neomoon-work-turn-tail)))))
    (when (and size (< size neomoon-work-turn--offset))
      (setq neomoon-work-turn--offset 0 neomoon-work-turn--state nil))
    (when (and size (> size neomoon-work-turn--offset))
      (let ((text (with-temp-buffer
                    (set-buffer-multibyte nil)
                    (insert-file-contents-literally file nil neomoon-work-turn--offset size)
                    ;; a tail read starts mid-line: drop up to the first newline
                    (when (and (> neomoon-work-turn--offset 0) (null neomoon-work-turn--state))
                      (goto-char (point-min))
                      (when (search-forward "\n" nil t)
                        (setq neomoon-work-turn--offset (+ neomoon-work-turn--offset (1- (point))))
                        (delete-region (point-min) (point))))
                    (decode-coding-region (point-min) (point-max) 'utf-8)
                    (buffer-string))))
        (setq neomoon-work-turn--offset (+ neomoon-work-turn--offset (neomoon-work-turn--lines text)))))
    (not (equal old neomoon-work-turn--state))))

(defun neomoon-work-turn-state () neomoon-work-turn--state)

(defun neomoon-work-turn--elapsed (s now)
  (let* ((start (plist-get s :start))
         (secs (if start (max 0 (floor (- (or (plist-get s :end) now) start))) 0)))
    ;; A finished turn's time is fixed: precise.  A running one grows: coarse.
    (if (plist-get s :end) (neomoon-work-duration secs) (neomoon-work--age secs))))

(defun neomoon-work-turn-signature (s now)
  "What the card shows of S at NOW: equal signatures draw the same."
  (and s (list (plist-get s :running) (neomoon-work-turn--elapsed s now) (plist-get s :tools)
               (plist-get s :last) (plist-get s :agents) (plist-get s :progress))))

(defun neomoon-work-turn--bar (done total &optional cells)
  "A CELLS (default 12) wide ▰▱ bar of DONE of TOTAL."
  (let* ((cells (or cells 12)) (f (if (> total 0) (/ (float done) total) 0.0))
         (n (round (* cells f))))
    (concat (propertize (make-string n ?▰) 'face 'success)
            (propertize (make-string (- cells n) ?▱) 'face 'shadow))))

(defun neomoon-work-turn-summary (s now)
  (string-join (delq nil (list (if (plist-get s :running) "working" "idle")
                               (neomoon-work-turn--elapsed s now)
                               (format "%d tools" (plist-get s :tools))
                               (and (plist-get s :agents) (format "%d agents" (length (plist-get s :agents))))))
               " · "))

(defun neomoon-work-turn-print (s open line)
  "Insert the card of the turn S.  LINE inserts a row like
`neomoon-work--line' (FACE MARK TEXT &optional RIGHT ROW-FACE WIDTH).  Closed,
only the heading is drawn by the caller; OPEN adds the body."
  (when open
    (when-let* ((last (plist-get s :last)))
      (funcall line (if (plist-get s :running) 'warning 'shadow) "▸"
               (concat (propertize (car last) 'face 'bold) "  " (cdr last)) nil nil 70))
    (dolist (row (plist-get s :progress))
      (pcase-let ((`(,label ,done ,total ,_) row))
        (funcall line 'shadow " " (format "%s %s" (neomoon-work-turn--bar done total) label)
                 (format "%d/%d" done total))))
    (dolist (d (plist-get s :agents))
      (funcall line 'shadow "↳" d nil 'shadow 70))))

(provide 'neomoon-work-turn)
;;; neomoon-work-turn.el ends here
