;;; claude-transcript-tools.el --- Display strings of tool calls, agent chips and tool results -*- coding: utf-8; lexical-binding: t -*-

;; SPDX-License-Identifier: Unlicense

;;; Commentary:

;; Tool input and command, agent chips and state, the git card and results.
;; Split from claude-transcript.el.

;;; Code:

(require 'claude-transcript-faces)
(require 'neomoon-apps)
(require 'neomoon-clock)
(require 'claude-transcript-read)
(require 'claude-transcript-md)
(require 'claude-transcript-toolrows)
(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)

(defvar claude-transcript-phone)
(defvar claude-transcript--agent-of)
(defvar claude-transcript--meta)
(defvar claude-transcript--file)
(defvar claude-transcript--finishes)
(defvar claude-transcript--results)
(defvar claude-transcript--tools)
(defvar claude-transcript--full)
(declare-function claude-transcript--button-show-all "claude-transcript")
(declare-function claude-transcript--format-shell "claude-transcript")

(defun claude-transcript--fmt-json (text)
  "Return TEXT fontified as JSON when it looks like JSON."
  (if (string-match-p "\\`[ \n]*[[{]" text)
      (claude-transcript--fontify text (and (fboundp 'js-json-mode) 'js-json-mode))
    text))

(defun claude-transcript--fmt-value (value)
  "Return VALUE of a tool input as text."
  (cond ((stringp value) value)
        ((null value) "false")
        (t (json-serialize value))))

(defun claude-transcript--fmt-field (name input key)
  "Return the value of KEY in INPUT of tool NAME, highlighted by its kind."
  (let ((value (claude-transcript--fmt-value (alist-get key input))))
    (cond
     ((and (equal name "Bash") (eq key 'command))
      (claude-transcript--fontify value (claude-transcript--shell-mode)))
     ((and (equal name "Write") (eq key 'content))
      (claude-transcript--fontify
       value (claude-transcript--mode-of-file (or (alist-get 'file_path input) ""))))
     ((and (equal name "Edit") (memq key '(old_string new_string)))
      (let ((face (if (eq key 'old_string) 'diff-removed 'diff-added)))
        (claude-transcript--face 0 (length value) face value)
        value))
     (t value))))

(defvar claude-transcript--shell-mode nil "The answer of `claude-transcript--shell-mode'.")

(defun claude-transcript--shell-mode ()
  "The major mode that highlights a shell command, looked up once."
  (or claude-transcript--shell-mode
      (setq claude-transcript--shell-mode
            (if (claude-transcript--mode-usable-p 'bash-ts-mode) 'bash-ts-mode 'sh-mode))))

(defvar claude-transcript--shell-formatted (make-hash-table :test #'equal)
  "Shell commands as `claude-transcript--format-shell' returned them, by command.")

(defun claude-transcript--fmt-command (input)
  "Return the body of a shell call INPUT: its description as a comment, the
command formatted and highlighted on its own, then the other keys on one dim
line."
  (let* ((command (alist-get 'command input))
         (description (alist-get 'description input))
         (rest (seq-remove (lambda (pair) (memq (car pair) '(command description))) input))
         (code (claude-transcript--fontify
                (concat (string-trim-right
                         (or (gethash command claude-transcript--shell-formatted)
                             (puthash command (claude-transcript--format-shell command)
                                      claude-transcript--shell-formatted)))
                        "\n")
                (claude-transcript--shell-mode))))
    (add-face-text-property 0 (length code) 'claude-transcript-code t code)
    (concat (and (stringp description)
                 (propertize (concat "# " (string-trim description) "\n")
                             'face 'claude-transcript-command-comment))
            code
            (and rest
                 (propertize (concat (mapconcat (lambda (pair)
                                                  (format "%s: %s" (car pair)
                                                          (claude-transcript--fmt-value (cdr pair))))
                                                rest "  ")
                                     "\n")
                             'face 'claude-transcript-time)))))

(defun claude-transcript--fmt-input (name input)
  "Return the INPUT of tool NAME as one line per key; a shell call as its command."
  (if (stringp (alist-get 'command input))
      (claude-transcript--fmt-command input)
    (mapconcat (lambda (pair)
                 (let ((value (claude-transcript--fmt-field name input (car pair))))
                   (if (string-search "\n" value)
                       (format "%s:\n%s\n" (car pair)
                               (replace-regexp-in-string "^" "  " value))
                     (format "%s: %s\n" (car pair) value))))
               input)))

(defun claude-transcript--fmt-tool (name input &optional id)
  "Return the heading of a call to tool NAME with INPUT, tool use ID.

A shell call shows its command after a $ prompt, its description after it."
  (if-let* (((equal name "Bash"))
            (command (alist-get 'command input))
            ((stringp command)))
      (let ((description (alist-get 'description input)))
        (when claude-transcript-phone ; one short line: the description, else the command
          (setq command (if (and (stringp description) (not (string-empty-p description)))
                            description command)
                description nil))
        (claude-transcript--row
         (concat (propertize " $ " 'face 'claude-transcript-command-prompt)
                 (claude-transcript--fontify
                  (concat (claude-transcript--fmt-line command (if claude-transcript-phone 48 100)) " ")
                  (claude-transcript--shell-mode))
                 (and (stringp description)
                      (propertize (concat "  # " (claude-transcript--fmt-line description 60))
                                  'face 'claude-transcript-command-comment))
                 (and-let* ((status (claude-transcript--tool-status id)))
                   (concat (propertize " " 'display
                                       `(space :align-to (- right ,(1+ (string-width status)))))
                           status)))
         'claude-transcript-command 'claude-transcript-command-bar))
    (claude-transcript--fmt-tool-other name input id)))

(defconst claude-transcript--chips
  '((done "✓" "finished" claude-transcript-agent-done)
    (failed "✗" "failed" claude-transcript-agent-failed)
    (stopped "■" "stopped" claude-transcript-agent-stopped)
    (waiting "◌" "waiting" claude-transcript-agent-waiting)
    (running "⋯" "running" claude-transcript-agent-running))
  "Alist of an agent state to (GLYPH WORD FACE).")

(defun claude-transcript--agent-meta (id)
  "Return `finished', `unfinished' or `none' for the Agent call ID.
It comes from <session>/subagents/agent-<agent id>.meta.json, read once."
  (when-let* ((agent (gethash id claude-transcript--agent-of)))
    (or (gethash agent claude-transcript--meta)
        (puthash agent
                 (let ((file (expand-file-name
                              (format "subagents/agent-%s.meta.json" agent)
                              (file-name-sans-extension claude-transcript--file))))
                   (condition-case nil
                       (if (and (file-readable-p file)
                                (with-temp-buffer
                                  (insert-file-contents file)
                                  (alist-get 'finished
                                             (json-parse-buffer :object-type 'alist
                                                                :false-object nil))))
                           'finished
                         (if (file-readable-p file) 'unfinished 'none))
                     (error 'none)))
                 claude-transcript--meta))))

(defun claude-transcript--agent-state (id)
  "Return the state of the Agent call ID: a key of `-chips', or nil for none."
  (let ((finish (gethash id claude-transcript--finishes))
        (result (gethash id claude-transcript--results)))
    (cond
     (finish
      (let ((status (or (plist-get finish :status) "")))
        (cond ((string-match-p "waiting on its own" (or (plist-get finish :summary) "")) 'waiting)
              ((equal status "completed") 'done)
              ((string-match-p "fail\\|error" status) 'failed)
              (t 'stopped))))
     ((not result) 'running)
     ((string-prefix-p "Async agent launched"
                       (claude-transcript--text-of (alist-get 'content result)))
      (if (eq (claude-transcript--agent-meta id) 'finished) 'done 'running)))))

(defun claude-transcript--fmt-chip (id)
  "Return the state chip, glyph, word and figures, of the Agent call ID, or \"\"."
  (if-let* ((state (claude-transcript--agent-state id))
            (chip (alist-get state claude-transcript--chips)))
      (let* ((finish (gethash id claude-transcript--finishes))
             (tokens (plist-get finish :tokens))
             (duration (plist-get finish :duration))
             (figures (delq nil
                            (list (and duration (neomoon-work-duration (/ duration 1000.0)))
                                  (and tokens
                                       (if (>= tokens 1000)
                                           (format "%dk tok" (round (/ tokens 1000.0)))
                                         (format "%d tok" tokens)))))))
        (concat "  "
                (propertize (format "%s %s" (nth 0 chip) (nth 1 chip)) 'face (nth 2 chip))
                (and figures
                     (propertize (concat " " (string-join figures " · "))
                                 'face 'claude-transcript-tool))))
    ""))

(defun claude-transcript--tool-label (name)
  "Tool NAME as shown: an MCP tool mcp__<server>__<tool> as \"<server's last word>
<tool>\"."
  (if (string-match "\\`mcp__\\(?:.*_\\)?\\([^_]+\\)__\\(.+\\)\\'" name)
      (concat (match-string 1 name) " " (match-string 2 name))
    name))

(defun claude-transcript--git-card-p (name)
  "Whether tool NAME is a git_commit or homun_land of the Neomoon git server."
  (and (stringp name) (string-match-p "\\`mcp__plugin_\\(?:homun\\|neomoon\\)_git__\\(?:git_commit\\|homun_land\\)\\'" name)))

(defun claude-transcript--git-card (id)
  "\"<hash> <subject>  <diffstat>\" of the git card tool call ID once it succeeded,
else nil."
  (when-let* (((claude-transcript--git-card-p (car (gethash id claude-transcript--tools))))
              (result (gethash id claude-transcript--results))
              ((not (alist-get 'is_error result)))
              (text (claude-transcript--text-of (alist-get 'content result)))
              (card (ignore-errors (json-parse-string text :object-type 'alist)))
              ((alist-get 'hash card)))
    (format "%s %s  %s" (alist-get 'hash card) (or (alist-get 'subject card) "")
            (or (alist-get 'stat card) ""))))

(defun claude-transcript--fmt-tool-other (name input &optional id)
  "Return the heading of a call to tool NAME, other than Bash, with INPUT.
For an Agent call with tool use ID it ends with the state chip."
  (or
   (claude-transcript--tool-row name input id)
   (let ((summary (or (and id (claude-transcript--git-card id))
                     (neomoon-apps-first 'tool-summary name input)
                     (seq-some (lambda (key)
                                 (let ((value (alist-get key input)))
                                   (and (stringp value) value)))
                               '(description command file_path path pattern query url))
                     (seq-some (lambda (pair) (and (stringp (cdr pair)) (cdr pair))) input))))
    (concat (propertize "⚙ " 'face 'claude-transcript-tool)
            (propertize (claude-transcript--tool-label name) 'face 'claude-transcript-tool-name)
            (propertize (concat "  " (claude-transcript--fmt-line summary 100))
                        'face 'claude-transcript-tool)
            (if (and id (equal name "Agent")) (claude-transcript--fmt-chip id) "")))))

(defun claude-transcript--fmt-note (text)
  "Return the heading of a note whose body is TEXT."
  (cond
   ((string-match "<agent-message from=\"\\([^\"]*\\)\"" text)
    (concat "Hand-off: from " (match-string 1 text)))
   ((string-match "<task-notification>" text) "Hand-off: task notification")
   ((claude-transcript--channel-of text)
    (concat "Channel: " (claude-transcript--channel-of text)))
   (t (concat "Note: " (claude-transcript--fmt-line
                        (replace-regexp-in-string "</?system-reminder>" "" text)
                        100)))))

(defun claude-transcript--fmt-result (id)
  "Return the input and result of tool use ID."
  (let* ((tool (gethash id claude-transcript--tools))
         (result (gethash id claude-transcript--results))
         (stub (and result (alist-get 'stub result)))
         (n claude-transcript-result-lines)
         ;; A stub holds a head that serves the default cut; the whole text is read again
         ;; for "Show all" or a longer cut
         (text (and result
                    (if (and stub (or (member id claude-transcript--full)
                                      (> n claude-transcript--stub-head-lines)
                                      (> (* 200 n) claude-transcript--stub-head-chars)))
                        (claude-transcript--result-full result)
                      (claude-transcript--text-of (alist-get 'content result)))))
         (lines (and text (split-string text "\n")))
         (total (and lines (if stub (plist-get stub :lines-raw) (length lines))))
         (cut (and lines
                   (not (and (member id claude-transcript--full)
                             (or (not stub) (= (length text) (plist-get stub :chars)))))
                   (or (> total n)
                       (> (if stub (plist-get stub :chars) (length text)) (* 200 n))))))
    (concat
     (or (neomoon-apps-first 'tool-body id (car tool) (cdr tool))
         (claude-transcript--tool-body (car tool) (cdr tool))
         (claude-transcript--fmt-input (car tool) (cdr tool)))
     (when-let* ((report (plist-get (gethash id claude-transcript--finishes) :report)))
       (concat (propertize "Report:\n" 'face 'claude-transcript-tool)
               (claude-transcript--fmt-markdown report) "\n"))
     (cond
      ((not result) (propertize "(no result yet)\n" 'face 'claude-transcript-time))
      (t (concat (propertize "Result:\n" 'face (if (alist-get 'is_error result)
                                                   'claude-transcript-error
                                                 'claude-transcript-tool))
                 (if cut
                     (truncate-string-to-width
                      (string-join (seq-take lines claude-transcript-result-lines) "\n")
                      (* 200 claude-transcript-result-lines))
                   (claude-transcript--fmt-json text))
                 "\n"
                 (when cut
                   (concat (neomoon-button (format "Show all %d lines" total) 'secondary
                                         (lambda () (claude-transcript--button-show-all id)))
                           "\n"))))))))

(provide 'claude-transcript-tools)
;;; claude-transcript-tools.el ends here
