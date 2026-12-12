;;; claude-transcript-toolrows.el --- Settled one-line rows of the generic tools -*- coding: utf-8; lexical-binding: t -*-

;; SPDX-License-Identifier: Unlicense

;;; Commentary:

;; A settled tool call is one line: a glyph, the tool's key field (the field the
;; live stream row shows, see `claude-transcript-stream--key-fields', so the row
;; does not jump when the tool settles), what else matters, and on the right a
;; status, "✓ N lines" or "✗ error".  The input and result stay in the fold.
;;
;; `claude-transcript--tool-row' returns the row of a tool that has a renderer
;; here, else nil and the caller draws the generic row.  A renderer is a function
;; of the tool NAME, its INPUT and the tool use ID (nil while it streams, when INPUT
;; holds only the key field) returning the text after the glyph, or nil to decline.

;;; Code:

(require 'claude-transcript-faces)
(require 'neomoon-apps)
(require 'claude-transcript-read)
(require 'cl-lib)
(require 'seq)
(require 'subr-x)

(defvar claude-transcript-phone)
(defvar claude-transcript--results)
(defvar claude-transcript--tools)
(declare-function claude-links-row "claude-links")
(declare-function claude-transcript-model-agents "claude-transcript-model")
(declare-function claude-transcript--fmt-chip "claude-transcript-tools")
(declare-function claude-transcript--tool-label "claude-transcript-tools")
(declare-function claude-transcript--git-card "claude-transcript-tools")

(defun claude-transcript--tool-text (id)
  "The result text of tool use ID, or nil while it has none."
  (when-let* ((result (and id (gethash id claude-transcript--results))))
    (claude-transcript--text-of (alist-get 'content result))))

(defun claude-transcript--tool-width ()
  "Columns the text of a tool row gets."
  (if claude-transcript-phone 40 100))

(defun claude-transcript--tool-status (id)
  "The status of tool use ID: \"✓ N lines\", \"✗ error\", or nil while it runs."
  (when-let* ((result (and id (gethash id claude-transcript--results))))
    (if (alist-get 'is_error result)
        (propertize "✗ error" 'face 'claude-transcript-error)
      (let ((n (or (claude-transcript--result-stat result :nonblank)
                   (length (split-string (string-trim-right
                                          (or (claude-transcript--tool-text id) ""))
                                         "\n" t)))))
        (propertize (format "✓ %d line%s" n (if (= n 1) "" "s")) 'face 'claude-transcript-time)))))

(defconst claude-transcript--glyph-height 0.9
  "Height of a row's glyph, relative to the row.
The emoji come from a colour font with a taller line than the text, which would
make the row taller than a plain line; the `display' height keeps it level.")

(defun claude-transcript--tool-line(glyph text status)
  "A tool row: GLYPH, TEXT, and STATUS, a string or nil, in the right column."
  (concat (propertize glyph 'face 'claude-transcript-tool
                      'display `(height ,claude-transcript--glyph-height))
          (propertize " " 'face 'claude-transcript-tool)
          (propertize (claude-transcript--fmt-line text (claude-transcript--tool-width))
                      'face 'claude-transcript-tool)
          (and status
               (concat (propertize " " 'display
                                   `(space :align-to (- right ,(1+ (string-width status)))))
                       status))))

(defun claude-transcript--tool-string (input key)
  "The non-empty string at KEY in INPUT, or nil."
  (let ((value (alist-get key input)))
    (and (stringp value) (not (string-empty-p value)) value)))

(defun claude-transcript--tool-join (&rest parts)
  "PARTS that are non-nil, joined by two spaces."
  (string-join (delq nil parts) "  "))

(defun claude-transcript--row-edit (name input _id)
  "Row text of an Edit or Write: the file and +N −M."
  (and (claude-transcript--tool-string input 'file_path)
       (neomoon-apps-first 'tool-summary name input)))

(defun claude-transcript--row-agent (_name input _id)
  "Row text of an Agent call: its description and subagent type."
  (when-let* ((description (claude-transcript--tool-string input 'description)))
    (claude-transcript--tool-join
     (concat description
             (and-let* ((type (claude-transcript--tool-string input 'subagent_type)))
               (concat " · " type))))))

(defun claude-transcript--status-agent (id)
  "The state chip of the Agent call ID when it has one, else its plain status."
  (let ((chip (and id (string-trim (claude-transcript--fmt-chip id)))))
    (if (and chip (not (string-empty-p chip))) chip (claude-transcript--tool-status id))))

(defun claude-transcript--row-mcp (name input id)
  "Row text of an MCP tool: server · tool, two scalar arguments, → a result.
Nil for the git cards, which draw their own commit."
  (unless (and id (claude-transcript--git-card id))
    (let* ((label (claude-transcript--tool-label name))
           (words (split-string label " "))
           (args (seq-take
                  (delq nil
                        (mapcar (lambda (pair)
                                  (let ((value (cdr pair)))
                                    (and (or (stringp value) (numberp value))
                                         (format "%s=%s" (car pair)
                                                 (claude-transcript--fmt-line
                                                  (format "%s" value) 30)))))
                                input))
                  2))
           (result (and-let* ((text (claude-transcript--tool-text id))
                              ((not (string-blank-p text))))
                     (concat "→ " (claude-transcript--fmt-line text 30)))))
      (claude-transcript--tool-join
       (concat (car words) (and (cdr words) (concat " · " (string-join (cdr words) " "))))
       (and args (string-join args " "))
       result))))

(defun claude-transcript--row-read (_name input id)
  "Row text of a Read: the file and the lines A–B it read."
  (when-let* ((file (claude-transcript--tool-string input 'file_path)))
    (let* ((offset (alist-get 'offset input))
           (limit (alist-get 'limit input))
           (first (if (numberp offset) offset 1))
           (shown (and id (claude-transcript--tool-text id)))
           (last (cond ((numberp limit) (+ first limit -1))
                       ((and shown (not (numberp offset)))
                        (length (split-string (string-trim-right shown) "\n" t))))))
      (claude-transcript--tool-join
       (or (neomoon-apps-first 'tool-file file) file)
       (and (or last (numberp offset))
            (format "lines %d–%s" first (or last "")))))))

(defun claude-transcript--row-search (_name input id)
  "Row text of a Grep or Glob: the pattern, in its path, → the files it found."
  (when-let* ((pattern (claude-transcript--tool-string input 'pattern)))
    (let* ((text (and id (not (alist-get 'is_error (gethash id claude-transcript--results)))
                      (claude-transcript--tool-text id)))
           (lines (and text (not (claude-transcript--result-stat
                                  (gethash id claude-transcript--results) :nonblank))
                       (split-string (string-trim text) "\n" t)))
           (unit (if (equal (alist-get 'output_mode input) "content") "line" "file")))
      (claude-transcript--tool-join
       pattern
       (and-let* ((path (claude-transcript--tool-string input 'path)))
         (concat "in " path))
       (and text
            (let ((n (if (string-match-p "\\`No \\(?:files\\|matches\\)" text) 0 (or (claude-transcript--result-stat
                                                                   (gethash id claude-transcript--results) :nonblank)
                                                                  (length lines)))))
              (format "→ %d %s%s" n unit (if (= n 1) "" "s"))))))))

(defun claude-transcript--row-web (name input id)
  "Row text of a WebFetch (domain · prompt) or WebSearch (query → N results)."
  (if (equal name "WebFetch")
      (when-let* ((url (claude-transcript--tool-string input 'url)))
        (claude-transcript--tool-join
         (concat (if (string-match "\\`[a-z]+://\\([^/?#]+\\)" url) (match-string 1 url) url)
                 (and-let* ((prompt (claude-transcript--tool-string input 'prompt)))
                   (concat " · " (claude-transcript--fmt-line prompt 50))))))
    (when-let* ((query (claude-transcript--tool-string input 'query)))
      (claude-transcript--tool-join
       query
       (and-let* ((text (and id (not (alist-get 'is_error (gethash id claude-transcript--results)))
                             (claude-transcript--tool-text id)))
                  (n (or (claude-transcript--result-stat
                          (gethash id claude-transcript--results) :titles)
                         (let ((count 0) (start 0))
                           (while (string-match "\"title\"" text start)
                             (setq count (1+ count) start (match-end 0)))
                           count))))
         (format "→ %d result%s" n (if (= n 1) "" "s")))))))

(defun claude-transcript--todos (input)
  "The todo items of a TodoWrite INPUT, as a list of alists."
  (let ((todos (alist-get 'todos input)))
    (and (vectorp todos) (mapcar #'identity todos))))

(defun claude-transcript--row-todo (_name input _id)
  "Row text of a TodoWrite: done/total and the item in progress."
  (when-let* ((todos (claude-transcript--todos input)))
    (let ((done (seq-count (lambda (todo) (equal (alist-get 'status todo) "completed")) todos))
          (current (seq-find (lambda (todo) (equal (alist-get 'status todo) "in_progress")) todos)))
      (claude-transcript--tool-join
       (format "%d/%d todos" done (length todos))
       (and current (concat "· " (or (alist-get 'activeForm current)
                                     (alist-get 'content current))))))))

(defun claude-transcript--agent-description (to)
  "The description of the agent TO, an agent id, or nil.
Read from the Agent call whose result named TO, else from the task links."
  (or (and (boundp 'claude-transcript-view--model)
           (symbol-value 'claude-transcript-view--model)
           claude-transcript--tools
           (when-let* ((call (gethash to (claude-transcript-model-agents
                                          (symbol-value 'claude-transcript-view--model)))))
             (claude-transcript--tool-string (cdr (gethash call claude-transcript--tools))
                                             'description)))
      (let (found)
        (when (and claude-transcript--tools claude-transcript--results)
          (maphash
           (lambda (id tool)
             (when-let* (((not found))
                         ((equal (car tool) "Agent"))
                         (result (gethash id claude-transcript--results))
                         (agent (or (claude-transcript--result-stat result :agent-id)
                                    (let ((text (claude-transcript--text-of
                                                 (alist-get 'content result))))
                                      (and (string-match "agentId: \\([[:alnum:]]+\\)" text)
                                           (match-string 1 text)))))
                         ((equal agent to)))
               (setq found (claude-transcript--tool-string (cdr tool) 'description))))
           claude-transcript--tools))
        found)
      (and (fboundp 'claude-links-row)
           (ignore-errors (alist-get 'desc (claude-links-row to))))))

(defun claude-transcript--row-message (_name input _id)
  "Row text of a SendMessage: the agent it goes to and the summary."
  (when-let* ((to (claude-transcript--tool-string input 'to)))
    (concat (or (claude-transcript--agent-description to) to)
            (and-let* ((summary (claude-transcript--tool-string input 'summary)))
              (concat " · " summary)))))

(defun claude-transcript--status-message (id)
  "The status of the SendMessage ID: ✓ delivered, ✗ error, or queued."
  (let ((result (and id (gethash id claude-transcript--results))))
    (cond ((null result) (propertize "queued" 'face 'claude-transcript-time))
          ((alist-get 'is_error result) (propertize "✗ error" 'face 'claude-transcript-error))
          (t (propertize "✓ delivered" 'face 'claude-transcript-time)))))

(defun claude-transcript--tool-body (name input)
  "The input of tool NAME as its fold shows it, when it has a renderer, else nil.
A TodoWrite is its list, ☑ done and ☐ not; a SendMessage is its message."
  (cond
   ((equal name "SendMessage")
    (and-let* ((message (claude-transcript--tool-string input 'message)))
      (propertize (concat message "\n") 'face 'claude-transcript-tool)))
   ((and (equal name "TodoWrite") (claude-transcript--todos input))
    (mapconcat (lambda (todo)
                 (let ((done (equal (alist-get 'status todo) "completed")))
                   (propertize (format "%s %s\n" (if done "☑" "☐") (alist-get 'content todo))
                               'face (if done 'claude-transcript-time 'claude-transcript-tool))))
               (claude-transcript--todos input) ""))))

(defconst claude-transcript--tool-rows
  '(("Edit" "✎" claude-transcript--row-edit)
    ("MultiEdit" "✎" claude-transcript--row-edit)
    ("Write" "✎" claude-transcript--row-edit)
    ("Agent" "▶" claude-transcript--row-agent claude-transcript--status-agent)
    ("Grep" "🔍" claude-transcript--row-search)
    ("Glob" "🔍" claude-transcript--row-search)
    ("WebFetch" "🌐" claude-transcript--row-web)
    ("WebSearch" "🌐" claude-transcript--row-web)
    ("TodoWrite" "☑" claude-transcript--row-todo)
    ("Read" "📄" claude-transcript--row-read)
    ("SendMessage" "✉" claude-transcript--row-message claude-transcript--status-message)
    ("mcp__" "🧩" claude-transcript--row-mcp))
  "Alist of a tool name to (GLYPH RENDERER [STATUS-FN]); see the commentary.")

(defun claude-transcript--tool-row (name input id)
  "The settled row of tool NAME with INPUT and ID, or nil without a renderer."
  (when-let* ((entry (or (assoc name claude-transcript--tool-rows)
                         (and (string-prefix-p "mcp__" name)
                              (assoc "mcp__" claude-transcript--tool-rows))))
              (text (funcall (nth 2 entry) name input id)))
    (claude-transcript--tool-line (nth 1 entry) text
                                  (funcall (or (nth 3 entry) #'claude-transcript--tool-status) id))))

(defun claude-transcript--tool-row-bare (name)
  "The row of tool NAME before any of its input is known: glyph and name, or nil
without a renderer."
  (when-let* ((entry (or (assoc name claude-transcript--tool-rows)
                         (and (string-prefix-p "mcp__" name)
                              (assoc "mcp__" claude-transcript--tool-rows)))))
    (claude-transcript--tool-line (nth 1 entry) (claude-transcript--tool-label name) nil)))

(provide 'claude-transcript-toolrows)
;;; claude-transcript-toolrows.el ends here
