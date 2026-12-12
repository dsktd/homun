;;; nm-tools.el --- Tool rows and results as display strings -*- lexical-binding: t -*-

;; A settled tool call is one line: a glyph, the tool's key field, what else
;; matters, and on the right a status, "✓ N lines" or "✗ error".  The input
;; and the result stay in the fold (`nm-tools-body').  Both functions take
;; the tool_use block and its tool_result block of the session document
;; (alists with symbol keys, P1: nothing here reads a file) and return a
;; string.  The turn's state tells a call that never answered from one that
;; is running.  A tool with no renderer gets the generic row.  Statuses are
;; text; their motion is an effect (P8).

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'nm-theme)
(require 'nm-state)

(defun nm-tools--str (input key)
  "The non-empty string at KEY in INPUT, or nil."
  (let ((v (alist-get key input))) (and (stringp v) (not (string-empty-p v)) v)))

(defun nm-tools-first-line (text &optional width)
  "The first non-blank line of TEXT, cut to WIDTH (default 100) columns."
  (truncate-string-to-width
   (or (seq-find (lambda (l) (not (string-blank-p l))) (split-string (or text "") "\n")) "")
   (or width 100) nil nil "…"))

(defun nm-tools--count (text)
  "The number of non-blank lines of TEXT."
  (length (split-string (string-trim-right (or text "")) "\n" t)))

(defun nm-tools--lines (s)
  "The number of lines of the string S, 0 when empty."
  (if (or (null s) (string-empty-p s)) 0 (length (split-string (string-trim-right s "\n+") "\n"))))

(defun nm-tools--join (&rest parts)
  "The non-nil PARTS joined by two spaces."
  (string-join (delq nil parts) "  "))

(defun nm-tools-label (name)
  "Tool NAME as shown: mcp__<server>__<tool> becomes \"<server> <tool>\"."
  (if (string-match "\\`mcp__\\(?:.*_\\)?\\([^_]+\\)__\\(.+\\)\\'" name)
      (concat (match-string 1 name) " " (match-string 2 name))
    name))

(defun nm-role-name (role)
  "The display name of ROLE (a key) in the roles document, else the key with
a capital."
  (let ((name (nm-get "roles" (intern role))))
    (if (and (stringp name) (not (string-empty-p name))) name (capitalize role))))

(defun nm-role-colour (role)
  "The colour of ROLE (a key): the palette's for the manager, else the
registry's (the document role-colours) fitted to the dark ground as
15% text, else the dim grey."
  (or (and (equal role "manager") (nm-theme-color 'manager))
      (when-let* ((hex (nm-get "role-colours" 'colours (intern role)))
                  (rgb (color-name-to-rgb hex)))
        (apply #'color-rgb-to-hex
               (append (color-blend rgb (color-name-to-rgb (nm-theme-color 'text)) 0.85) '(2))))
      (nm-theme-color 'dim)))

(defun nm-tools--plural (n unit)
  "N UNITs with an s unless N is one."
  (format "%d %s%s" n unit (if (= n 1) "" "s")))

;;; Renderers: (NAME INPUT RESULT-TEXT CTX) to the text after the glyph, or nil.

(defun nm-tools--edit (name input _text _ctx)
  "File and +N −M of an Edit, MultiEdit or Write."
  (when-let* ((file (nm-tools--str input 'file_path)))
    (let ((edits (if (equal name "MultiEdit") (alist-get 'edits input) (list input))))
      (format "%s  +%d −%d" (file-name-nondirectory file)
              (cl-loop for e in edits sum (nm-tools--lines (or (alist-get 'new_string e)
                                                               (alist-get 'content e))))
              (cl-loop for e in edits sum (nm-tools--lines (alist-get 'old_string e)))))))

(defun nm-tools--agent (_name input _text _ctx)
  "Description and type of an Agent call."
  (when-let* ((d (nm-tools--str input 'description)))
    (concat d (and-let* ((type (nm-tools--str input 'subagent_type))) (concat " · " type)))))

(defun nm-tools--mcp (name input text _ctx)
  "server · tool, two scalar arguments and → the result's first line."
  (let* ((words (split-string (nm-tools-label name) " "))
         (args (seq-take (delq nil (mapcar (lambda (p) (and (or (stringp (cdr p)) (numberp (cdr p)))
                                                           (format "%s=%s" (car p)
                                                                   (nm-tools-first-line (format "%s" (cdr p)) 30))))
                                           input))
                         2)))
    (nm-tools--join (concat (car words) (and (cdr words) (concat " · " (string-join (cdr words) " "))))
                    (and args (string-join args " "))
                    (and text (not (string-blank-p text)) (concat "→ " (nm-tools-first-line text 30))))))

(defun nm-tools--read (_name input text _ctx)
  "The file and the lines A–B a Read covered."
  (when-let* ((file (nm-tools--str input 'file_path)))
    (let* ((offset (alist-get 'offset input)) (limit (alist-get 'limit input))
           (first (if (numberp offset) offset 1))
           (last (cond ((numberp limit) (+ first limit -1))
                       ((and text (not (numberp offset))) (nm-tools--count text)))))
      (nm-tools--join (file-name-nondirectory file)
                      (and (or last (numberp offset)) (format "lines %d–%s" first (or last "")))))))

(defun nm-tools--search (_name input text _ctx)
  "A Grep or Glob: pattern, in its path, → what it found."
  (when-let* ((pattern (nm-tools--str input 'pattern)))
    (nm-tools--join pattern
                    (and-let* ((path (nm-tools--str input 'path))) (concat "in " path))
                    (and text (concat "→ " (nm-tools--plural
                                            (if (string-match-p "\\`No \\(?:files\\|matches\\)" text)
                                                0 (nm-tools--count text))
                                            (if (equal (alist-get 'output_mode input) "content")
                                                "line" "file")))))))

(defun nm-tools--web (name input text _ctx)
  "A WebFetch (domain · prompt) or WebSearch (query → N results)."
  (if (equal name "WebFetch")
      (when-let* ((url (nm-tools--str input 'url)))
        (concat (if (string-match "\\`[a-z]+://\\([^/?#]+\\)" url) (match-string 1 url) url)
                (and-let* ((p (nm-tools--str input 'prompt))) (concat " · " (nm-tools-first-line p 50)))))
    (when-let* ((query (nm-tools--str input 'query)))
      (nm-tools--join query (and text (concat "→ " (nm-tools--plural
                                                    (1- (length (split-string text "\"title\""))) "result")))))))

(defun nm-tools--todo (_name input _text _ctx)
  "done/total of a TodoWrite and the item in progress."
  (when-let* ((todos (alist-get 'todos input)))
    (let ((cur (seq-find (lambda (x) (equal (alist-get 'status x) "in_progress")) todos)))
      (nm-tools--join (format "%d/%d todos"
                              (seq-count (lambda (x) (equal (alist-get 'status x) "completed")) todos)
                              (length todos))
                      (and cur (concat "· " (or (alist-get 'activeForm cur) (alist-get 'content cur))))))))

(defun nm-tools--message (_name input _text ctx)
  "A SendMessage: who it goes to, by description when known, and the summary."
  (when-let* ((to (nm-tools--str input 'to)))
    (concat (or (and (plist-get ctx :describe) (funcall (plist-get ctx :describe) to)) to)
            (and-let* ((s (nm-tools--str input 'summary))) (concat " · " s)))))

(defconst nm-tools--rows
  '(("Edit" "✎" nm-tools--edit) ("MultiEdit" "✎" nm-tools--edit) ("Write" "✎" nm-tools--edit)
    ("Agent" "▶" nm-tools--agent) ("Grep" "🔍" nm-tools--search) ("Glob" "🔍" nm-tools--search)
    ("WebFetch" "🌐" nm-tools--web) ("WebSearch" "🌐" nm-tools--web)
    ("TodoWrite" "☑" nm-tools--todo) ("Read" "📄" nm-tools--read)
    ("SendMessage" "✉" nm-tools--message) ("mcp__" "🧩" nm-tools--mcp))
  "Tool name (or the prefix mcp__) to (GLYPH RENDERER).")

;;; Status and the line

(defun nm-tools--status (name result turn text)
  "The status of the call NAME: RESULT is its tool_result, TURN its turn's state."
  (let* ((failed (and result (eq (alist-get 'ok result) :false)))
         (said
     (cond (failed "✗ error")
           ((and (equal name "SendMessage") (not result)) "queued")
           ((equal name "SendMessage") "✓ delivered")
           ((and result (equal name "Agent") (string-prefix-p "Async agent launched" text)) "⋯ running")
           (result (format "✓ %s" (nm-tools--plural (nm-tools--count text) "line")))
           ((equal turn "interrupted") "⏹ interrupted")
           ((equal name "Agent") "⋯ running"))))
    (and said (propertize said 'face (if failed 'nm-error 'nm-time)))))

(defun nm-tools--line (glyph text status)
  "A row: GLYPH, TEXT and STATUS, a string or nil, in the right column."
  (concat (propertize glyph 'face 'nm-tool) " " (propertize (nm-tools-first-line text) 'face 'nm-tool)
          (nm-tools-right status)))

(defun nm-tools-right (status)
  "STATUS, a string or nil, aligned to the right edge."
  (and (not (string-empty-p (or status "")))
       (concat (propertize " " 'display `(space :align-to (- right ,(1+ (string-width status)))))
               status)))

(defun nm-tools-row (tool result &optional ctx)
  "The settled row of the tool_use block TOOL.
RESULT is its tool_result block or nil; CTX a plist with :turn (the turn's
state) and :describe (a function from an agent id to its description)."
  (let* ((name (or (alist-get 'tool tool) "")) (input (alist-get 'input tool))
         (text (and result (not (eq (alist-get 'ok result) :false)) (alist-get 'text result)))
         (entry (or (assoc name nm-tools--rows)
                    (and (string-prefix-p "mcp__" name) (assoc "mcp__" nm-tools--rows))))
         (status (nm-tools--status name result (plist-get ctx :turn) text))
         (said (and entry (funcall (nth 2 entry) name input text ctx))))
    (cond
     ((and (equal name "Bash") (stringp (alist-get 'command input)))
      (concat (propertize " $ " 'face 'nm-code) (nm-tools-first-line (alist-get 'command input)) " "
              (and-let* ((d (nm-tools--str input 'description)))
                (propertize (concat "  # " (nm-tools-first-line d 60)) 'face 'nm-note))
              (nm-tools-right status)))
     (said (nm-tools--line (nth 1 entry) said status))
     (t (concat (propertize "⚙ " 'face 'nm-tool) (propertize (nm-tools-label name) 'face 'nm-bold)
                (propertize (concat "  " (nm-tools-first-line
                                          (or (seq-some (lambda (k) (nm-tools--str input k))
                                                        '(description command file_path path pattern query url))
                                              (cdr (seq-find (lambda (p) (stringp (cdr p))) input)))))
                            'face 'nm-tool)
                (nm-tools-right status))))))

(defvar nm-tools-input-functions nil
  "A point: functions of a tool_use block, tried in order by `nm-tools-body'.
The first string returned is drawn in the fold in place of the input.")

(defun nm-tools-body (tool result &optional lines)
  "What a row's fold shows: the input of TOOL, then RESULT cut to LINES.
LINES defaults to 20."
  (let ((input (alist-get 'input tool)) (name (alist-get 'tool tool)) (n (or lines 20)))
    (concat
     (cond ((run-hook-with-args-until-success 'nm-tools-input-functions tool))
           ((and (equal name "SendMessage") (nm-tools--str input 'message))
            (concat (nm-tools--str input 'message) "\n"))
           ((and (equal name "TodoWrite") (alist-get 'todos input))
            (mapconcat (lambda (x) (format "%s %s\n" (if (equal (alist-get 'status x) "completed") "☑" "☐")
                                           (alist-get 'content x)))
                       (alist-get 'todos input) ""))
           (t (mapconcat (lambda (p) (let ((v (cdr p)))
                                       (format "%s: %s\n" (car p) (if (stringp v) v (format "%S" v)))))
                         input "")))
     (if (not result) (propertize "(no result yet)\n" 'face 'nm-time)
       (let* ((all (split-string (or (alist-get 'text result) "") "\n")))
         (concat (propertize "Result:\n" 'face (if (eq (alist-get 'ok result) :false) 'nm-error 'nm-tool))
                 (string-join (seq-take all n) "\n") "\n"
                 (and (> (length all) n) (format "… %d more lines\n" (- (length all) n)))))))))

(provide 'nm-tools)
;;; nm-tools.el ends here
